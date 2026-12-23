//! `desktop_webview_helper`: a standalone process that drives the platform
//! WebView (WebView2 on Windows, WKWebView on macOS, WebKitGTK on Linux) for
//! the desktop `BrowserPort` (KTD20).
//!
//! It is its own program because macOS needs the AppKit event loop on the
//! process main thread. The Dart client (`package:unisource_webview`) talks to
//! it over a bounded JSON-lines protocol on stdin/stdout (see
//! `doc/helper-protocol.md`); stderr carries logs only. The helper exits when
//! stdin closes, so a crashed or killed parent never leaves windows behind.

mod app;
mod platform;
mod policy;
mod scripts;
mod storage;
mod wire;

use std::{
  collections::HashSet,
  io::{BufRead, Read, Write},
  path::PathBuf,
  sync::mpsc,
};

use app::App;
use serde_json::{json, Map, Value};
use tao::{
  event::{Event, WindowEvent},
  event_loop::{ControlFlow, EventLoopBuilder, EventLoopProxy},
};
use wire::{Event as HelperEvent, WipeSummary};

/// Helper protocol version, reported in the `ready` event.
pub const PROTOCOL_VERSION: u64 = 1;

/// Maximum encoded frame size in either direction (KTD4).
pub const MAX_FRAME_BYTES: usize = 16 * 1024 * 1024;

/// Upper bound on removing the helper's own data directory during
/// `LoopDestroyed`, so exit cleanup never stalls shutdown for long wipe budgets.
const MAX_EXIT_CLEANUP_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

/// Session state shared with platform callbacks. Callbacks borrow it briefly
/// and never call back into the WebView while holding the borrow.
pub struct Shared {
  pub id: String,
  pub key: String,
  /// Non-identifier `window` property holding the engine's captured post
  /// function (see `scripts::bootstrap_script`).
  pub bridge: String,
  pub channels: HashSet<String>,
  pub offline: bool,
  /// `loadData` substitution: the next main-document request for this URL
  /// is answered with this HTML (WebView2 has no `loadDataWithBaseURL`).
  pub load_data: Option<(String, String)>,
  /// URLs of the current navigation (target plus redirect hops).
  pub load_chain: Vec<String>,
  /// Set when a load is issued and cleared by its first navigation start:
  /// completions arriving in between belong to an older navigation.
  pub awaiting_start: bool,
  /// Engine navigation ID of the current load, where the engine has one.
  pub nav_id: Option<u64>,
}

/// Events delivered to the main loop from the stdin thread and from
/// platform callbacks.
#[derive(Debug)]
pub enum UserEvent {
  Command(Value),
  StdinClosed,
  FrameError(String),
  /// `uri` is what the engine reports for the posting document (see
  /// `platform::IPC_URI_IS_POSTING_FRAME`).
  Ipc { session: String, uri: String, body: String },
  EvalDispatched { session: String, seq: u64, ok: bool },
  NavStarting { session: String, uri: String, rejected: bool },
  /// A new main-frame document committed (engines with
  /// `platform::DRAIN_EVALS_ON_COMMIT`): the old document's evaluations end.
  #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
  Committed { session: String },
  NavFinished { session: String, url: String, ok: bool, status: Option<i64>, error: Option<String> },
  RedirectRejected { session: String, location: String },
}

pub(crate) struct Options {
  pub(crate) data_root: Option<PathBuf>,
  pub(crate) offline: bool,
  pub(crate) test_hooks: bool,
  pub(crate) simulate_fatal: Option<String>,
}

fn parse_args() -> Result<Options, String> {
  let mut opts = Options { data_root: None, offline: false, test_hooks: false, simulate_fatal: None };
  let mut args = std::env::args().skip(1);
  while let Some(a) = args.next() {
    match a.as_str() {
      "--data-root" => opts.data_root = Some(PathBuf::from(args.next().ok_or("--data-root needs a value")?)),
      "--offline" => opts.offline = true,
      "--test-hooks" => opts.test_hooks = true,
      // Test hook: report this fatal code at start-up (typed-failure tests
      // for hosts that do have a display and a WebView runtime).
      "--simulate-fatal" => opts.simulate_fatal = Some(args.next().ok_or("--simulate-fatal needs a value")?),
      "--version" => {
        println!("desktop_webview_helper {} protocol {}", env!("CARGO_PKG_VERSION"), PROTOCOL_VERSION);
        std::process::exit(0);
      }
      other => return Err(format!("unknown argument {other}")),
    }
  }
  Ok(opts)
}

/// Writes frames to stdout from one thread, so callbacks never block on I/O.
#[derive(Clone)]
pub(crate) struct Out(mpsc::Sender<String>);

impl Out {
  fn start() -> (Out, std::thread::JoinHandle<()>) {
    let (tx, rx) = mpsc::channel::<String>();
    let handle = std::thread::spawn(move || {
      let stdout = std::io::stdout();
      let mut lock = stdout.lock();
      for line in rx {
        if line.len() > MAX_FRAME_BYTES {
          eprintln!("[helper] dropping oversized outgoing frame ({} bytes)", line.len());
          continue;
        }
        if lock.write_all(line.as_bytes()).and_then(|_| lock.write_all(b"\n")).and_then(|_| lock.flush()).is_err() {
          break;
        }
      }
    });
    (Out(tx), handle)
  }

  pub(crate) fn event(&self, ev: HelperEvent) {
    match serde_json::to_string(&ev) {
      Ok(line) => {
        let _ = self.0.send(line);
      }
      Err(e) => eprintln!("[helper] cannot encode event: {e}"),
    }
  }

  pub(crate) fn ok(&self, id: u64, v: Value) {
    let line = json!({"id": id, "ok": v}).to_string();
    if line.len() > MAX_FRAME_BYTES {
      self.err(id, "oversized", format!("reply of {} bytes exceeds {MAX_FRAME_BYTES} bytes", line.len()), None);
      return;
    }
    let _ = self.0.send(line);
  }

  pub(crate) fn err(&self, id: u64, code: &str, message: impl Into<String>, extra: Option<(&str, Value)>) {
    let mut e = Map::new();
    e.insert("code".into(), json!(code));
    e.insert("message".into(), json!(message.into()));
    if let Some((k, v)) = extra {
      e.insert(k.into(), v);
    }
    let line = json!({"id": id, "err": Value::Object(e)}).to_string();
    if line.len() > MAX_FRAME_BYTES {
      let fallback = json!({
        "id": id,
        "err": {"code": "oversized", "message": format!("error reply of {} bytes exceeds {MAX_FRAME_BYTES} bytes", line.len())},
      })
      .to_string();
      let _ = self.0.send(fallback);
      return;
    }
    let _ = self.0.send(line);
  }
}

fn fatal(out: &Out, code: &str, message: &str) -> ! {
  out.event(HelperEvent::Fatal { code: code.into(), message: message.into() });
  // Give the writer thread a moment to flush the frame.
  std::thread::sleep(std::time::Duration::from_millis(100));
  std::process::exit(3);
}

/// Reads bounded JSON lines from stdin and forwards them to the main loop.
fn spawn_stdin(proxy: EventLoopProxy<UserEvent>) {
  std::thread::spawn(move || {
    let stdin = std::io::stdin();
    let mut reader = stdin.lock();
    loop {
      let mut line = Vec::new();
      let n = match (&mut reader).take(MAX_FRAME_BYTES as u64 + 1).read_until(b'\n', &mut line) {
        Ok(n) => n,
        Err(e) => {
          let _ = proxy.send_event(UserEvent::FrameError(format!("stdin read failed: {e}")));
          return;
        }
      };
      if n == 0 {
        let _ = proxy.send_event(UserEvent::StdinClosed);
        return;
      }
      if line.last() != Some(&b'\n') && line.len() > MAX_FRAME_BYTES {
        let _ = proxy.send_event(UserEvent::FrameError(format!("frame exceeds {MAX_FRAME_BYTES} bytes")));
        return;
      }
      while matches!(line.last(), Some(b'\n' | b'\r')) {
        line.pop();
      }
      if line.is_empty() {
        continue;
      }
      match serde_json::from_slice::<Value>(&line) {
        Ok(v) => {
          if proxy.send_event(UserEvent::Command(v)).is_err() {
            return;
          }
        }
        Err(e) => {
          let _ = proxy.send_event(UserEvent::FrameError(format!("malformed frame: {e}")));
          return;
        }
      }
    }
  });
}

fn main() {
  let (out, writer) = Out::start();
  let opts = match parse_args() {
    Ok(o) => o,
    Err(e) => fatal(&out, "invalid-arguments", &e),
  };

  if let Some(code) = &opts.simulate_fatal {
    fatal(&out, code, "simulated by --simulate-fatal");
  }
  if opts.offline && !platform::CAPS.offline_enforced {
    // Fail closed: replay must never fall through to the network.
    fatal(
      &out,
      "offline-unsupported",
      &format!("{} cannot block network requests yet; offline replay is unavailable", platform::ENGINE),
    );
  }
  if let Some(reason) = platform::display_missing() {
    fatal(&out, "no-display", &reason);
  }
  if let Err(e) = platform::contain_child_processes() {
    eprintln!("[helper] browser processes may outlive the helper: {e}");
  }
  let engine_version = match wry::webview_version() {
    Ok(v) => v,
    Err(e) => fatal(&out, "runtime-missing", &format!("{} runtime is not available: {e}", platform::ENGINE)),
  };

  // Startup wipe before any session exists, then a fresh per-process
  // directory (only engines with a data directory use it: WebView2).
  let mut wipe = storage::Wiped { removed: 0, failures: Vec::new() };
  let mut data_dir = None;
  if let Some(root) = &opts.data_root {
    if let Err(e) = std::fs::create_dir_all(root) {
      fatal(&out, "init-failed", &format!("cannot create data root: {e}"));
    }
    // One pass: start-up must not wait on another helper's processes.
    wipe = storage::wipe_stale(root, None, None);
    let dir = root.join(format!("h-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    if let Err(e) = std::fs::create_dir_all(&dir) {
      fatal(&out, "init-failed", &format!("cannot create data directory: {e}"));
    }
    data_dir = Some(dir);
  }
  // WKWebView: compile the offline content rules before any session exists
  // (fail closed).
  #[cfg(target_os = "macos")]
  if opts.offline {
    if let Err(e) = platform::prepare_offline(data_dir.as_deref()) {
      fatal(&out, "offline-unsupported", &e);
    }
  }

  let event_loop = EventLoopBuilder::<UserEvent>::with_user_event().build();
  let proxy = event_loop.create_proxy();
  let web_context = platform::web_context(data_dir.as_deref());

  out.event(HelperEvent::Ready {
    protocol: PROTOCOL_VERSION,
    helper_version: env!("CARGO_PKG_VERSION").into(),
    engine: platform::ENGINE.into(),
    engine_version,
    pid: std::process::id(),
    max_frame_bytes: MAX_FRAME_BYTES,
    capabilities: platform::CAPS.to_json(),
    wipe: WipeSummary { removed: wipe.removed, failed: wipe.failures.len() },
  });
  spawn_stdin(proxy.clone());

  let mut app = App::new(out, proxy, opts, data_dir, web_context);
  let mut writer = Some(writer);

  event_loop.run(move |event, target, control_flow| {
    *control_flow = ControlFlow::Wait;
    match event {
      Event::UserEvent(UserEvent::Command(cmd)) => {
        if !app.handle_command(cmd, target) {
          app.shutdown();
          *control_flow = ControlFlow::Exit;
        }
      }
      Event::UserEvent(UserEvent::StdinClosed) => {
        app.shutdown();
        *control_flow = ControlFlow::Exit;
      }
      Event::UserEvent(UserEvent::FrameError(e)) => {
        app.out.event(HelperEvent::ProtocolError { message: e });
        app.shutdown();
        *control_flow = ControlFlow::Exit;
      }
      Event::UserEvent(ev) => app.handle_event(ev),
      Event::WindowEvent { window_id, event: WindowEvent::CloseRequested, .. } => app.window_close_requested(window_id),
      Event::LoopDestroyed => {
        app.shutdown();
        if let Some(dir) = app.data_dir.take() {
          // The browser process may hold files briefly after the last
          // WebView closes: retry within a capped exit bound so shutdown never
          // stalls behind a long wipe budget; the next start-up wipe removes
          // whatever is left.
          storage::remove_own_data_dir(&dir, app.wipe_retry.map(|d| d.min(MAX_EXIT_CLEANUP_WAIT)));
        }
        #[cfg(target_os = "macos")]
        platform::cleanup();
        let (tx, _) = mpsc::channel();
        app.out = Out(tx);
        if let Some(w) = writer.take() {
          let _ = w.join();
        }
      }
      _ => {}
    }
  });
}

#[cfg(test)]
mod tests {
  use super::*;

  #[test]
  fn oversized_outgoing_reply_becomes_oversized_error() {
    let (tx, rx) = mpsc::channel();
    let out = Out(tx);
    let huge = "x".repeat(MAX_FRAME_BYTES + 16);
    out.ok(7, json!({"result": huge}));
    let line = rx.recv().expect("error reply sent");
    let frame: Value = serde_json::from_str(&line).expect("valid json");
    assert_eq!(frame["id"], json!(7));
    assert_eq!(frame["err"]["code"], json!("oversized"));
  }
}
