//! Stale helper data-directory cleanup and random session nonce generation.

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Outcome of a wipe: directories removed, and each one that could not be
/// removed with the reason.
pub(crate) struct Wiped {
  pub(crate) removed: u32,
  pub(crate) failures: Vec<String>,
}

/// Set when the helper shuts down: a retrying `wipe` stops at its next pass,
/// so it never keeps the helper alive past `shutdown` or stdin closing.
static WIPE_STOP: AtomicBool = AtomicBool::new(false);

pub(crate) fn stop_wiping() {
  WIPE_STOP.store(true, Ordering::Relaxed);
}

fn retry_until(retry: Option<Duration>, mut step: impl FnMut() -> bool) {
  let deadline = retry.map(|r| Instant::now() + r);
  let mut backoff = Duration::from_millis(50);
  while !step() {
    let now = Instant::now();
    match deadline {
      Some(d) if now < d && !WIPE_STOP.load(Ordering::Relaxed) => {
        std::thread::sleep(backoff.min(d - now));
        backoff = (backoff * 2).min(Duration::from_millis(500));
      }
      _ => return,
    }
  }
}

/// `wipe_pass` repeated with backoff until nothing fails, `retry` has passed,
/// or the helper shuts down: a dead helper's browser process may still be
/// releasing files. The budget comes from the client (KTD25); `None` makes
/// one pass.
pub(crate) fn wipe_stale(root: &Path, own: Option<&Path>, retry: Option<Duration>) -> Wiped {
  let mut removed = 0;
  let mut failures = Vec::new();
  retry_until(retry, || {
    let pass = wipe_pass(root, own);
    removed += pass.removed;
    failures = pass.failures;
    failures.is_empty()
  });
  Wiped { removed, failures }
}

/// Removes this helper's own data directory at exit, retrying with backoff for
/// up to `retry` (the client's `wipe.retryMs`); one attempt when `None`.
pub(crate) fn remove_own_data_dir(dir: &Path, retry: Option<Duration>) {
  retry_until(retry, || std::fs::remove_dir_all(dir).is_ok() || !dir.exists());
  if dir.exists() {
    eprintln!("[helper] own data directory left for the next start-up wipe: {}", dir.display());
  }
}

/// Startup wipe (KTD20): removes every helper data directory under `root`
/// that a previous (crashed or killed) helper left behind. Directories that
/// cannot be removed are still in use by a running helper's browser process.
fn wipe_pass(root: &Path, own: Option<&Path>) -> Wiped {
  let mut w = Wiped { removed: 0, failures: Vec::new() };
  let Ok(entries) = std::fs::read_dir(root) else { return w };
  for e in entries.flatten() {
    let p = e.path();
    let name = e.file_name().to_string_lossy().into_owned();
    if own.and_then(Path::file_name).is_some_and(|o| o == e.file_name()) || !name.starts_with("h-") {
      continue;
    }
    // POSIX lets a directory in use be renamed and removed, so a directory
    // whose helper (`h-<pid>`) is still running is left alone and reported.
    #[cfg(unix)]
    if helper_alive(&name) {
      w.failures.push(format!("{name}: its helper process is still running"));
      continue;
    }
    // Rename first: a live helper's browser process holds files open, so
    // its directory cannot be renamed (Windows) and is left untouched
    // instead of being partly deleted. Only renamed directories are removed.
    let doomed = if name.ends_with(".wipe") {
      p
    } else {
      let doomed = root.join(format!("{name}.wipe"));
      if let Err(err) = std::fs::rename(&p, &doomed) {
        w.failures.push(format!("{name}: {err}"));
        continue;
      }
      doomed
    };
    match std::fs::remove_dir_all(&doomed) {
      Ok(()) => w.removed += 1,
      Err(err) => w.failures.push(format!("{name}: {err}")),
    }
  }
  w
}

/// Whether the process named by a data directory `h-<pid>[.wipe]` is alive
/// (a live process with that ID, possibly one that reused it after the
/// helper died: then the directory is only kept until the next wipe).
#[cfg(unix)]
fn helper_alive(name: &str) -> bool {
  extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
  }
  let pid = name.strip_prefix("h-").and_then(|r| r.split('.').next()).and_then(|p| p.parse::<i32>().ok());
  let Some(pid) = pid.filter(|p| *p > 0 && *p as u32 != std::process::id()) else { return false };
  // Signal 0 checks existence; EPERM means it exists under another user.
  let r = unsafe { kill(pid, 0) };
  r == 0 || std::io::Error::last_os_error().raw_os_error() == Some(1)
}

pub(crate) fn nonce() -> String {
  use std::hash::{BuildHasher, Hasher};
  let mut s = String::new();
  for i in 0..2u64 {
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u64(i);
    h.write_u128(SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0));
    s.push_str(&format!("{:016x}", h.finish()));
  }
  s
}
