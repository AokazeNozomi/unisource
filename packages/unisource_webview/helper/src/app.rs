//! WebView session lifecycle, command dispatch, and IPC handling.

use std::{
  cell::RefCell,
  collections::{HashMap, HashSet},
  path::PathBuf,
  rc::Rc,
  time::Duration,
};

use serde::Deserialize;
use serde_json::{json, Value};
use tao::{
  event_loop::{EventLoopProxy, EventLoopWindowTarget},
  window::{Window, WindowBuilder, WindowId},
};
use wry::{NewWindowResponse, WebContext, WebView, WebViewBuilder};

use crate::{
  platform, policy, scripts, storage,
  wire::{Command, CookieSpec, Event as HelperEvent, InteractionEndReason},
  Options, Out, Shared, UserEvent,
};

struct PendingLoad {
  req: u64,
  rejected: Option<String>,
  /// The session's initial `about:blank` navigation: `open` replies once it
  /// settles, so no later load can race it.
  open: bool,
}

struct Session {
  window: Window,
  webview: WebView,
  shared: Rc<RefCell<Shared>>,
  _native: platform::Native,
  installed_channels: HashSet<String>,
  pending_load: Option<PendingLoad>,
  pending_evals: HashMap<u64, u64>,
  eval_seq: u64,
  showing: bool,
}

pub(crate) struct App {
  pub(crate) out: Out,
  pub(crate) proxy: EventLoopProxy<UserEvent>,
  pub(crate) opts: Options,
  pub(crate) data_dir: Option<PathBuf>,
  pub(crate) web_context: Option<WebContext>,
  sessions: HashMap<String, Session>,
  windows: HashMap<WindowId, String>,
  shutting_down: bool,
  /// The client's wipe retry budget (`wipe.retryMs`, KTD25), reused when the
  /// helper removes its own data directory at exit.
  pub(crate) wipe_retry: Option<Duration>,
}

fn str_field<'a>(v: &'a Value, k: &str) -> Option<&'a str> {
  v.get(k).and_then(Value::as_str)
}

impl App {
  pub(crate) fn new(
    out: Out,
    proxy: EventLoopProxy<UserEvent>,
    opts: Options,
    data_dir: Option<PathBuf>,
    web_context: Option<WebContext>,
  ) -> Self {
    Self {
      out,
      proxy,
      opts,
      data_dir,
      web_context,
      sessions: HashMap::new(),
      windows: HashMap::new(),
      shutting_down: false,
      wipe_retry: None,
    }
  }

  pub(crate) fn handle_command(&mut self, frame: Value, target: &EventLoopWindowTarget<UserEvent>) -> bool {
    let Some(id) = frame.get("id").and_then(Value::as_u64) else {
      eprintln!("[helper] command without id ignored");
      return true;
    };
    let command = match Command::deserialize(&frame) {
      Ok(c) => c,
      Err(e) => {
        self.refuse_malformed(id, &frame, &e.to_string());
        return true;
      }
    };
    match command {
      Command::Open { session, user_agent, title } => {
        self.open(id, session, user_agent.as_deref(), title.as_deref(), target)
      }
      Command::Shutdown => {
        self.out.ok(id, json!({}));
        return false;
      }
      Command::Wipe { retry_ms } => {
        let retry = retry_ms.map(Duration::from_millis);
        self.wipe_retry = retry;
        let Some(root) = self.opts.data_root.clone() else {
          self.out.ok(id, json!({"removed": 0}));
          return true;
        };
        // Off the event loop: retrying must not stall other sessions.
        let (own, out) = (self.data_dir.clone(), self.out.clone());
        std::thread::spawn(move || {
          let w = storage::wipe_stale(&root, own.as_deref(), retry);
          if w.failures.is_empty() {
            out.ok(id, json!({"removed": w.removed}));
          } else {
            let message = format!(
              "{} stale browser data directories could not be removed ({})",
              w.failures.len(),
              w.failures.join("; ")
            );
            out.err(id, "capability-unavailable", message, Some(("operation", json!("wipeAllSourceData"))));
          }
        });
      }
      Command::DebugRequestClose { .. } if !self.opts.test_hooks => {
        self.out.err(id, "invalid", "unknown operation debugRequestClose", None);
      }
      command => {
        let sid = command.session().expect("every other command addresses a session").to_string();
        if !self.sessions.contains_key(&sid) {
          self.out.err(id, "session-closed", format!("unknown session {sid}"), None);
          return true;
        }
        self.session_command(id, &sid, command);
      }
    }
    true
  }

  /// Answers a request that does not decode as a [Command].
  fn refuse_malformed(&mut self, id: u64, frame: &Value, reason: &str) {
    let op = str_field(frame, "op").unwrap_or("");
    if let Some(sid) = str_field(frame, "session").filter(|_| op != "open") {
      if !self.sessions.contains_key(sid) {
        return self.out.err(id, "session-closed", format!("unknown session {sid}"), None);
      }
    }
    self.out.err(id, "invalid", format!("malformed {op:?} request: {reason}"), None);
  }

  fn open(
    &mut self,
    id: u64,
    sid: String,
    user_agent: Option<&str>,
    title: Option<&str>,
    target: &EventLoopWindowTarget<UserEvent>,
  ) {
    let unavailable = |out: &Out, message: String| {
      out.err(id, "capability-unavailable", message, Some(("operation", json!("openSession"))))
    };
    if self.sessions.contains_key(&sid) {
      return self.out.err(id, "invalid", format!("session {sid} already open"), None);
    }
    let shared = Rc::new(RefCell::new(Shared {
      id: sid.clone(),
      key: storage::nonce(),
      bridge: format!("dwv:{}", &storage::nonce()[..16]),
      channels: HashSet::new(),
      offline: self.opts.offline,
      load_data: None,
      load_chain: Vec::new(),
      awaiting_start: false,
      nav_id: None,
    }));
    let window = match WindowBuilder::new().with_title(title.unwrap_or("Source browser")).with_visible(false).build(target) {
      Ok(w) => w,
      Err(e) => return self.out.err(id, "interaction-required", format!("cannot create a window: {e}"), None),
    };

    let proxy = self.proxy.clone();
    // No wry IPC handler: it would define a frozen `window.ipc`. Page
    // messages use the engine's own channel (`platform::install`).
    let mut builder = match self.web_context.as_mut() {
      Some(ctx) => WebViewBuilder::new_with_web_context(ctx),
      None => WebViewBuilder::new(),
    }
    .with_incognito(true)
    .with_devtools(false)
    .with_new_window_req_handler(|_, _| NewWindowResponse::Deny);
    if let Some(ua) = user_agent {
      builder = builder.with_user_agent(ua);
    }
    builder = platform::configure_builder(builder, &sid, proxy.clone(), self.opts.offline);
    let webview = match platform::build(builder, &window) {
      Ok(w) => w,
      Err(e) => return unavailable(&self.out, format!("cannot create the WebView: {e}")),
    };
    let native = match platform::install(&webview, shared.clone(), proxy) {
      Ok(n) => n,
      Err(e) => return unavailable(&self.out, format!("cannot hook the WebView: {e}")),
    };
    // The engine bridge comes first, before any channel or page-start
    // script, in every later document.
    let bootstrap = scripts::bootstrap_script(&shared.borrow().bridge, platform::POST_EXPR);
    if let Err(e) = platform::add_start_script(&webview, &bootstrap) {
      return unavailable(&self.out, format!("cannot install the page bridge: {e}"));
    }
    // Start the initial document only now that the hooks are installed, and
    // reply to `open` when it settles.
    shared.borrow_mut().awaiting_start = true;
    if let Err(e) = webview.load_url("about:blank") {
      return unavailable(&self.out, format!("cannot start the WebView: {e}"));
    }
    self.windows.insert(window.id(), sid.clone());
    self.sessions.insert(
      sid,
      Session {
        window,
        webview,
        shared,
        _native: native,
        installed_channels: HashSet::new(),
        pending_load: Some(PendingLoad { req: id, rejected: None, open: true }),
        pending_evals: HashMap::new(),
        eval_seq: 0,
        showing: false,
      },
    );
  }

  fn session_command(&mut self, id: u64, sid: &str, command: Command) {
    let out = self.out.clone();
    let operation = command.operation();
    let unavailable =
      |message: String| out.err(id, "capability-unavailable", message, Some(("operation", json!(operation))));
    let s = self.sessions.get_mut(sid).expect("checked");
    match command {
      Command::Load { url, headers, .. } => {
        if !policy::is_navigable(&url) {
          return unavailable(format!("scheme of {url} is not allowed (only http, https, about:blank)"));
        }
        supersede_load(&out, s);
        {
          let mut sh = s.shared.borrow_mut();
          sh.load_data = None;
          sh.load_chain = vec![url.clone()];
          sh.awaiting_start = true;
        }
        s.pending_load = Some(PendingLoad { req: id, rejected: None, open: false });
        let result = match headers {
          Some(h) if !h.is_empty() => {
            let mut map = wry::http::HeaderMap::new();
            for (k, v) in &h {
              if let (Ok(name), Ok(value)) = (
                wry::http::header::HeaderName::from_bytes(k.as_bytes()),
                wry::http::header::HeaderValue::from_str(v),
              ) {
                map.insert(name, value);
              }
            }
            s.webview.load_url_with_headers(&url, map)
          }
          _ => s.webview.load_url(&url),
        };
        if let Err(e) = result {
          s.pending_load = None;
          out.err(id, "navigation-failed", format!("load failed: {e}"), Some(("url", json!(url))));
        }
      }
      Command::LoadData { html, base_url: base, .. } => {
        if !policy::is_allowed_base(&base) {
          return unavailable(format!("base URL scheme of {base} is not allowed (only http, https)"));
        }
        supersede_load(&out, s);
        {
          let mut sh = s.shared.borrow_mut();
          sh.load_chain = vec![base.clone()];
          sh.awaiting_start = true;
        }
        s.pending_load = Some(PendingLoad { req: id, rejected: None, open: false });
        if let Err(e) = platform::load_data(&s.webview, &s.shared, &html, &base) {
          s.pending_load = None;
          out.err(id, "navigation-failed", format!("loadData failed: {e}"), Some(("url", json!(base))));
        }
      }
      Command::Stop { .. } => {
        if let Some(p) = s.pending_load.take() {
          out.err(p.req, "cancelled", "stopped", None);
        }
        s.shared.borrow_mut().load_chain.clear();
        platform::stop(&s.webview);
        out.ok(id, json!({}));
      }
      Command::Eval { script, .. } => {
        s.eval_seq += 1;
        let seq = s.eval_seq;
        let (key, bridge) = {
          let sh = s.shared.borrow();
          (sh.key.clone(), sh.bridge.clone())
        };
        let wrapped = scripts::eval_wrapper(&bridge, &key, seq, &script);
        s.pending_evals.insert(seq, id);
        let proxy = self.proxy.clone();
        let session = sid.to_string();
        let r = s.webview.evaluate_script_with_callback(&wrapped, move |res| {
          let _ = proxy.send_event(UserEvent::EvalDispatched { session: session.clone(), seq, ok: res.trim() == "1" });
        });
        if let Err(e) = r {
          s.pending_evals.remove(&seq);
          out.err(id, "no-script-bridge", format!("evaluate failed: {e}"), None);
        }
      }
      Command::Channel { name, enabled, .. } => {
        if !policy::is_js_identifier(&name) {
          return unavailable(format!("channel name {name:?} is not a JavaScript identifier"));
        }
        if let Some((_, reason)) = platform::RESERVED_CHANNELS.iter().find(|(n, _)| *n == name) {
          return unavailable(format!("channel name {name:?} is reserved: {reason}"));
        }
        let js = {
          let sh = s.shared.borrow();
          scripts::channel_script(&sh.bridge, &sh.key, &name)
        };
        if enabled {
          s.shared.borrow_mut().channels.insert(name.clone());
          if s.installed_channels.insert(name.clone()) {
            // Document start of every later document, in every frame.
            if let Err(e) = platform::add_start_script(&s.webview, &js) {
              return unavailable(format!("cannot install channel: {e}"));
            }
          }
          // And the current document, at once.
          let _ = s.webview.evaluate_script(&js);
        } else {
          s.shared.borrow_mut().channels.remove(&name);
          let _ = s.webview.evaluate_script(&scripts::remove_channel_script(&name));
        }
        out.ok(id, json!({}));
      }
      Command::Cookies { url, .. } => {
        if !policy::is_allowed_base(&url) {
          return unavailable(format!("cookies need an http(s) URL, got {url}"));
        }
        match platform::cookies_for_url(&s.webview, &url) {
          Ok(list) => out.ok(id, json!({"cookies": list.iter().map(cookie_spec).collect::<Vec<_>>()})),
          Err(e) => unavailable(format!("cannot read cookies: {e}")),
        }
      }
      Command::SetCookie { url, cookie, .. } => {
        if !policy::is_allowed_base(&url) {
          return unavailable(format!("cookies need an http(s) URL, got {url}"));
        }
        match build_cookie(&url, cookie) {
          Ok(cookie) => match s.webview.set_cookie(&cookie) {
            Ok(()) => out.ok(id, json!({})),
            Err(e) => unavailable(format!("cannot set cookie: {e}")),
          },
          Err(e) => out.err(id, "invalid", e, None),
        }
      }
      Command::UserAgent { user_agent, .. } => match platform::set_user_agent(&s.webview, &user_agent) {
        Ok(()) => out.ok(id, json!({})),
        Err(e) => unavailable(format!("cannot set user agent: {e}")),
      },
      Command::Show { .. } => {
        s.window.set_visible(true);
        s.window.set_focus();
        s.showing = true;
        out.ok(id, json!({}));
      }
      Command::Hide { .. } => {
        s.window.set_visible(false);
        s.showing = false;
        out.ok(id, json!({}));
      }
      Command::DebugRequestClose { .. } => {
        out.ok(id, json!({}));
        // Through the OS where the engine allows it, so the close arrives as
        // a user's would (WindowEvent::CloseRequested).
        if platform::request_window_close(&s.window).is_err() {
          let wid = s.window.id();
          self.window_close_requested(wid);
        }
      }
      Command::Close { .. } => match self.close_session(sid) {
        Ok(()) => out.ok(id, json!({})),
        Err(e) => unavailable(format!("storage deletion not confirmed: {e}")),
      },
      Command::Open { .. } | Command::Wipe { .. } | Command::Shutdown => {
        unreachable!("handled before session lookup")
      }
    }
  }

  /// Deletes the session's browser data, then destroys its WebView and window.
  fn close_session(&mut self, sid: &str) -> Result<(), String> {
    let Some(s) = self.sessions.remove(sid) else { return Ok(()) };
    self.windows.remove(&s.window.id());
    let result = platform::clear_data(&s.webview);
    for (_, req) in s.pending_evals.iter() {
      self.out.err(*req, "session-closed", "session closed", None);
    }
    if let Some(p) = &s.pending_load {
      self.out.err(p.req, "session-closed", "session closed", None);
    }
    if s.showing {
      self.out.event(HelperEvent::InteractionEnded {
        session: sid.to_string(),
        reason: InteractionEndReason::SessionClosed,
      });
    }
    drop(s);
    result
  }

  pub(crate) fn window_close_requested(&mut self, wid: WindowId) {
    let Some(sid) = self.windows.get(&wid).cloned() else { return };
    if let Some(s) = self.sessions.get_mut(&sid) {
      s.window.set_visible(false);
      if s.showing {
        s.showing = false;
        self.out.event(HelperEvent::InteractionEnded { session: sid, reason: InteractionEndReason::Closed });
      }
    }
  }

  pub(crate) fn handle_event(&mut self, ev: UserEvent) {
    match ev {
      UserEvent::Ipc { session, uri, body } => self.on_ipc(&session, &uri, &body),
      UserEvent::EvalDispatched { session, seq, ok } => {
        if ok {
          return;
        }
        if let Some(s) = self.sessions.get_mut(&session) {
          if let Some(req) = s.pending_evals.remove(&seq) {
            self.out.err(req, "no-script-bridge", "the page has no script bridge (no document loaded?)", None);
          }
        }
      }
      UserEvent::NavStarting { session, uri, rejected } => {
        let Some(s) = self.sessions.get_mut(&session) else { return };
        // A new document discards pending evaluations of the old one.
        if !platform::DRAIN_EVALS_ON_COMMIT {
          drain_evals(&self.out, s);
        }
        if rejected {
          if let Some(p) = s.pending_load.as_mut() {
            p.rejected.get_or_insert(uri);
          }
        } else {
          s.shared.borrow_mut().load_chain.push(uri);
        }
      }
      UserEvent::Committed { session } => {
        if let Some(s) = self.sessions.get_mut(&session) {
          drain_evals(&self.out, s);
        }
      }
      UserEvent::RedirectRejected { session, location } => {
        if let Some(p) = self.sessions.get_mut(&session).and_then(|s| s.pending_load.as_mut()) {
          p.rejected.get_or_insert(location);
        }
      }
      UserEvent::NavFinished { session, url, ok, status, error } => {
        let Some(s) = self.sessions.get_mut(&session) else { return };
        s.shared.borrow_mut().load_chain.clear();
        let Some(p) = s.pending_load.take() else { return };
        if p.open {
          // The initial about:blank document settled; the session is ready.
          self.out.ok(p.req, json!({}));
        } else if let Some(rejected) = p.rejected {
          self.out.err(
            p.req,
            "capability-unavailable",
            format!("navigation to {rejected} refused (only http, https, about:blank)"),
            Some(("operation", json!("navigation"))),
          );
        } else if ok {
          self.out.ok(p.req, json!({"finalUrl": url, "status": status}));
        } else {
          self.out.err(p.req, "navigation-failed", error.unwrap_or_else(|| "navigation failed".into()), Some(("url", json!(url))));
        }
      }
      UserEvent::Command(_) | UserEvent::StdinClosed | UserEvent::FrameError(_) => unreachable!(),
    }
  }

  fn on_ipc(&mut self, session: &str, uri: &str, body: &str) {
    let Some(s) = self.sessions.get_mut(session) else { return };
    let Ok(msg) = serde_json::from_str::<IpcMessage>(body) else { return };
    if msg.k != s.shared.borrow().key {
      return;
    }
    match msg.payload {
      IpcPayload::Eval { id, ok, err } => {
        let Some(req) = s.pending_evals.remove(&id) else { return };
        if let Some(result) = ok {
          self.out.ok(req, json!({"result": result}));
        } else {
          self.out.err(req, "script-error", err.unwrap_or_else(|| "script failed".into()), None);
        }
      }
      IpcPayload::Msg { c, o, to, m } => {
        if !s.shared.borrow().channels.contains(&c) {
          return;
        }
        // Origin rule: the posting frame must share the origin of the current
        // top-level http(s) document (and agree with the engine URL where known).
        let frame_origin = o.as_deref().and_then(policy::origin_of);
        let top_origin = to.as_deref().and_then(policy::origin_of);
        let engine_ok = !platform::IPC_URI_IS_POSTING_FRAME || policy::origin_of(uri) == frame_origin;
        if frame_origin.is_none() || frame_origin != top_origin || !engine_ok {
          return;
        }
        self.out.event(HelperEvent::Message { session: session.to_string(), name: c, message: m });
      }
    }
  }

  pub(crate) fn shutdown(&mut self) {
    if self.shutting_down {
      return;
    }
    self.shutting_down = true;
    storage::stop_wiping();
    let ids: Vec<String> = self.sessions.keys().cloned().collect();
    for sid in ids {
      if let Err(e) = self.close_session(&sid) {
        eprintln!("[helper] closing {sid} on shutdown: {e}");
      }
    }
    self.web_context = None;
  }
}

#[derive(Deserialize)]
struct IpcMessage {
  k: String,
  #[serde(flatten)]
  payload: IpcPayload,
}

#[derive(Deserialize)]
#[serde(tag = "t", rename_all = "lowercase")]
enum IpcPayload {
  Eval { #[serde(default)] id: u64, ok: Option<String>, err: Option<String> },
  Msg { c: String, o: Option<String>, to: Option<String>, m: String },
}

fn drain_evals(out: &Out, s: &mut Session) {
  for (_, req) in s.pending_evals.drain() {
    out.err(req, "navigated", "the page navigated away before the script completed", None);
  }
}

fn supersede_load(out: &Out, s: &mut Session) {
  if let Some(p) = s.pending_load.take() {
    out.err(p.req, "cancelled", "superseded by a newer load", None);
  }
}

fn cookie_spec(c: &wry::cookie::Cookie<'static>) -> CookieSpec {
  CookieSpec {
    name: c.name().to_string(),
    value: c.value().to_string(),
    domain: c.domain().map(str::to_string),
    path: c.path().map(str::to_string),
    expires_unix: c.expires_datetime().map(|t| t.unix_timestamp()),
    secure: c.secure().unwrap_or(false),
    http_only: c.http_only().unwrap_or(false),
  }
}

fn build_cookie(url: &str, c: CookieSpec) -> Result<wry::cookie::Cookie<'static>, String> {
  let host = policy::host_of(url).ok_or_else(|| format!("cannot derive a cookie domain from {url}"))?;
  let mut b = wry::cookie::Cookie::build((c.name, c.value))
    .domain(c.domain.unwrap_or(host))
    .path(c.path.unwrap_or_else(|| "/".into()));
  // Set only when true: wry's WKWebView cookie conversion writes the
  // `Secure`/`HttpOnly` property whenever it is present, and Foundation
  // treats a present `HttpOnly` as set even with the value "FALSE" (measured:
  // the cookie then never reached `document.cookie`).
  if c.secure {
    b = b.secure(true);
  }
  if c.http_only {
    b = b.http_only(true);
  }
  if let Some(secs) = c.expires_unix {
    let t = wry::cookie::time::OffsetDateTime::from_unix_timestamp(secs).map_err(|e| e.to_string())?;
    b = b.expires(t);
  }
  Ok(b.build())
}
