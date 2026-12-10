//! Watches the synced folders for changes while the app runs (Windows' ReadDirectoryChangesW, through `notify`).
//!
//! Nothing here polls: the thread sleeps until Windows reports a change, or until a folder's quiet period ends.
//! - At the first change in a folder it asks the engine to mark the folder (`watch.changed`, phase `mark`), so
//!   Home shows "Changes waiting" at once, and tells the window to refresh.
//! - Once the folder has been quiet for [`QUIET`] it asks the engine to sync it (phase `sync`), at most once per
//!   [`MIN_GAP`] per folder, so a file that changes all the time does not sync over and over.
//! - While a sync runs the engine answers `busy` and marks nothing, so what a sync writes itself is not a change.
//!   The folder stays pending and is asked about again after the next quiet period.
//! - The folder list comes from the engine (`watch.roots`) and is reloaded when the config file changes.
//! - Removable, USB and network drives are not watched (an open watch would block "Safely remove"); the
//!   scheduled watch task still covers them every 5 minutes.
//!
//! Folder paths are never written to the log.

use crate::bridge;
use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, RecvTimeoutError, Sender};
use std::sync::OnceLock;
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter};

/// How long a folder must be quiet before it syncs: an Office save or a large copy finishes first.
pub const QUIET: Duration = Duration::from_secs(30);
/// The shortest time between two syncs the watcher starts for the same folder.
pub const MIN_GAP: Duration = Duration::from_secs(120);
/// Config writes come in a few steps (backup copy, write): reload once they settle.
const CONFIG_SETTLE: Duration = Duration::from_secs(2);
/// The event the window listens for to refresh Home at once.
pub const CHANGED_EVENT: &str = "folder-changed";

/// What the engine answered for one `watch.changed` call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Marked, or the sync started.
    Done,
    /// A sync holds the lock: nothing was changed, ask again later.
    Busy,
    /// Anything else (paused, limit reached, not synced, an error): drop it; the engine keeps what it queued.
    Dropped,
}

impl Outcome {
    pub fn from_envelope(envelope: &Value) -> Outcome {
        if envelope["ok"] != Value::Bool(true) {
            return Outcome::Dropped;
        }
        let data = &envelope["data"];
        if data["done"] == Value::Bool(true) {
            Outcome::Done
        } else if data["reason"].as_str() == Some("busy") {
            Outcome::Busy
        } else {
            Outcome::Dropped
        }
    }
}

#[derive(Debug, Default, Clone)]
struct RootState {
    /// The last change seen; `Some` while the folder waits for its sync.
    last_change: Option<Instant>,
    /// The engine marked this burst of changes already.
    marked: bool,
    last_sync: Option<Instant>,
}

/// The timing rules, kept apart from Windows and the engine so they can be tested.
#[derive(Debug, Default)]
pub struct Tracker {
    roots: Vec<PathBuf>,
    states: HashMap<PathBuf, RootState>,
}

impl Tracker {
    /// Replaces the folder list; folders that stay keep their pending changes and last sync.
    pub fn set_roots(&mut self, roots: Vec<PathBuf>) {
        self.states.retain(|root, _| roots.contains(root));
        for root in &roots {
            self.states.entry(root.clone()).or_default();
        }
        self.roots = roots;
    }

    /// The watched folder a changed path belongs to: the deepest one that contains it (case-insensitive).
    pub fn root_for(&self, path: &Path) -> Option<PathBuf> {
        let key = lower(path);
        self.roots
            .iter()
            .filter(|root| {
                let r = lower(root);
                let r = r.trim_end_matches('\\');
                key == r || key.starts_with(&format!("{r}\\"))
            })
            .max_by_key(|root| root.as_os_str().len())
            .cloned()
    }

    /// A change under `root`. Returns `true` when the engine should mark the folder now (first change of a burst).
    pub fn changed(&mut self, root: &Path, now: Instant) -> bool {
        let Some(state) = self.states.get_mut(root) else { return false };
        state.last_change = Some(now);
        !state.marked
    }

    /// The engine's answer to a mark.
    pub fn marked(&mut self, root: &Path, outcome: Outcome) {
        if let Some(state) = self.states.get_mut(root) {
            // Busy or dropped: the next change asks again (the sync phase queues the change anyway).
            state.marked = outcome == Outcome::Done;
        }
    }

    /// Folders whose quiet period and gap have both passed: sync them now.
    pub fn due(&self, now: Instant) -> Vec<PathBuf> {
        self.roots
            .iter()
            .filter(|root| self.states.get(*root).is_some_and(|s| ready_at(s).is_some_and(|at| at <= now)))
            .cloned()
            .collect()
    }

    /// The engine's answer to a sync request.
    pub fn synced(&mut self, root: &Path, outcome: Outcome, now: Instant) {
        let Some(state) = self.states.get_mut(root) else { return };
        match outcome {
            Outcome::Done => {
                state.last_change = None;
                state.marked = false;
                state.last_sync = Some(now);
            }
            // A sync is running: wait for another quiet period, then ask again.
            Outcome::Busy => state.last_change = Some(now),
            Outcome::Dropped => {
                state.last_change = None;
                state.marked = false;
            }
        }
    }

    /// Every folder changed (Windows lost track after a burst): treat each as changed now.
    pub fn changed_all(&mut self, now: Instant) -> Vec<PathBuf> {
        let roots = self.roots.clone();
        roots.into_iter().filter(|root| self.changed(root, now)).collect()
    }

    /// How long the thread may sleep before a folder becomes due; `None` = until the next change.
    pub fn next_wake(&self, now: Instant) -> Option<Duration> {
        self.states
            .values()
            .filter_map(ready_at)
            .min()
            .map(|at| at.saturating_duration_since(now))
    }
}

fn ready_at(state: &RootState) -> Option<Instant> {
    let quiet_end = state.last_change? + QUIET;
    Some(match state.last_sync {
        Some(last) => quiet_end.max(last + MIN_GAP),
        None => quiet_end,
    })
}

fn lower(path: &Path) -> String {
    path.to_string_lossy().replace('/', "\\").to_lowercase()
}

/// Names the engine never syncs (config\filters.txt): their changes are not worth a sync.
pub fn is_ignored(path: &Path) -> bool {
    let Some(name) = path.file_name().map(|n| n.to_string_lossy().to_lowercase()) else { return false };
    name == "thumbs.db"
        || name == "desktop.ini"
        || name.starts_with("~$")
        || name.ends_with(".tmp")
        || name.ends_with(".partial")
        || lower(path).contains("\\$recycle.bin\\")
}

enum Msg {
    Fs(notify::Result<Event>),
    Reload,
}

static SENDER: OnceLock<Sender<Msg>> = OnceLock::new();

/// Starts the watcher thread once. It loads the folder list itself.
pub fn start(app: AppHandle, repo_root: Option<PathBuf>) {
    let (tx, rx) = channel::<Msg>();
    if SENDER.set(tx.clone()).is_err() {
        return;
    }
    std::thread::spawn(move || {
        let mut tracker = Tracker::default();
        // Kept alive for as long as the watch should run; replaced on reload.
        let mut _watcher: Option<RecommendedWatcher> = None;
        let mut config: Option<PathBuf> = None;
        let mut reload_at: Option<Instant> = Some(Instant::now());
        loop {
            let now = Instant::now();
            if reload_at.is_some_and(|at| at <= now) {
                reload_at = None;
                let (roots, cfg) = load_roots(repo_root.as_deref());
                _watcher = arm(&tx, &roots, cfg.as_deref());
                config = cfg;
                tracker.set_roots(roots);
            }
            for root in tracker.due(now) {
                let outcome = call(repo_root.as_deref(), &root, "sync");
                tracker.synced(&root, outcome, Instant::now());
                if outcome == Outcome::Done {
                    let _ = app.emit(CHANGED_EVENT, ());
                }
            }
            let wake = [tracker.next_wake(Instant::now()), reload_at.map(|at| at.saturating_duration_since(Instant::now()))]
                .into_iter()
                .flatten()
                .min();
            let msg = match wake {
                Some(wait) => match rx.recv_timeout(wait) {
                    Ok(msg) => msg,
                    Err(RecvTimeoutError::Timeout) => continue,
                    Err(RecvTimeoutError::Disconnected) => return,
                },
                None => match rx.recv() {
                    Ok(msg) => msg,
                    Err(_) => return,
                },
            };
            let now = Instant::now();
            let mut to_mark = Vec::new();
            match msg {
                Msg::Reload => reload_at = Some(now),
                Msg::Fs(Err(_)) => {
                    bridge::log("watcher: Windows reported a watch error; every folder is treated as changed");
                    to_mark = tracker.changed_all(now);
                }
                Msg::Fs(Ok(event)) => {
                    if event.need_rescan() {
                        bridge::log("watcher: too many changes at once; every folder is treated as changed");
                        to_mark = tracker.changed_all(now);
                    } else if !matches!(event.kind, EventKind::Access(_)) {
                        for path in &event.paths {
                            if config.as_deref().is_some_and(|c| lower(c) == lower(path)) {
                                reload_at = Some(now + CONFIG_SETTLE);
                                continue;
                            }
                            if is_ignored(path) {
                                continue;
                            }
                            if let Some(root) = tracker.root_for(path) {
                                if tracker.changed(&root, now) && !to_mark.contains(&root) {
                                    to_mark.push(root);
                                }
                            }
                        }
                    }
                }
            }
            for root in to_mark {
                let outcome = call(repo_root.as_deref(), &root, "mark");
                tracker.marked(&root, outcome);
                if outcome == Outcome::Done {
                    let _ = app.emit(CHANGED_EVENT, ());
                }
            }
        }
    });
}

/// Loads the folder list again (after setup, or when the window asks).
pub fn reload() {
    if let Some(tx) = SENDER.get() {
        let _ = tx.send(Msg::Reload);
    }
}

fn call(repo_root: Option<&Path>, root: &Path, phase: &str) -> Outcome {
    let args = json!({ "path": root.to_string_lossy(), "phase": phase });
    match bridge::run(repo_root, "watch.changed", &args, false) {
        Ok(envelope) => Outcome::from_envelope(&envelope),
        Err(_) => Outcome::Dropped,
    }
}

/// The folders to watch (local fixed drives only) and the config file, from the engine.
fn load_roots(repo_root: Option<&Path>) -> (Vec<PathBuf>, Option<PathBuf>) {
    let Ok(envelope) = bridge::run(repo_root, "watch.roots", &json!({}), false) else { return (Vec::new(), None) };
    if envelope["ok"] != Value::Bool(true) {
        return (Vec::new(), None);
    }
    let data = &envelope["data"];
    let config = data["config"].as_str().filter(|s| !s.is_empty()).map(PathBuf::from);
    let mut roots = Vec::new();
    let mut skipped = 0;
    if data["enabled"] == Value::Bool(true) {
        for root in data["roots"].as_array().into_iter().flatten().filter_map(Value::as_str) {
            let root = PathBuf::from(root);
            if drive::watchable(&root) {
                roots.push(root);
            } else {
                skipped += 1;
            }
        }
    }
    bridge::log(&format!(
        "watcher: watching {} folder(s) for changes; {skipped} on removable, USB or network drives left to the scheduled check",
        roots.len()
    ));
    (roots, config)
}

/// A new watch on every folder (recursive) and on the config file's folder (not recursive).
fn arm(tx: &Sender<Msg>, roots: &[PathBuf], config: Option<&Path>) -> Option<RecommendedWatcher> {
    let sender = tx.clone();
    let mut watcher = notify::recommended_watcher(move |res| {
        let _ = sender.send(Msg::Fs(res));
    })
    .ok()?;
    let mut failed = 0;
    for root in roots {
        if watcher.watch(root, RecursiveMode::Recursive).is_err() {
            failed += 1;
        }
    }
    if let Some(dir) = config.and_then(Path::parent) {
        if watcher.watch(dir, RecursiveMode::NonRecursive).is_err() {
            failed += 1;
        }
    }
    if failed > 0 {
        bridge::log(&format!("watcher: {failed} watch(es) could not start; those folders keep the scheduled check"));
    }
    Some(watcher)
}

mod drive {
    use std::path::Path;

    /// Only folders on fixed, non-USB local drives: a watch holds a handle on the drive, and on a removable or
    /// USB drive that handle would block "Safely remove".
    #[cfg(windows)]
    pub fn watchable(path: &Path) -> bool {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::Storage::FileSystem::{
            BusTypeUsb, CreateFileW, GetDriveTypeW, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
        };
        use windows_sys::Win32::System::Ioctl::{
            PropertyStandardQuery, StorageDeviceProperty, IOCTL_STORAGE_QUERY_PROPERTY,
            STORAGE_DEVICE_DESCRIPTOR, STORAGE_PROPERTY_QUERY,
        };
        use windows_sys::Win32::System::IO::DeviceIoControl;
        const DRIVE_FIXED: u32 = 3;

        let text = path.to_string_lossy();
        let mut chars = text.chars();
        let (Some(letter), Some(':')) = (chars.next(), chars.next()) else { return false };
        if !letter.is_ascii_alphabetic() {
            return false;
        }
        let wide = |s: String| std::ffi::OsStr::new(&s).encode_wide().chain(Some(0)).collect::<Vec<u16>>();
        // SAFETY: the strings are NUL-terminated and live through each call; the handle is closed below.
        unsafe {
            if GetDriveTypeW(wide(format!("{letter}:\\")).as_ptr()) != DRIVE_FIXED {
                return false;
            }
            let device = CreateFileW(
                wide(format!("\\\\.\\{letter}:")).as_ptr(),
                0,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                0,
                std::ptr::null_mut(),
            );
            if device == INVALID_HANDLE_VALUE {
                // Unknown bus: a fixed drive is watched.
                return true;
            }
            let query = STORAGE_PROPERTY_QUERY {
                PropertyId: StorageDeviceProperty,
                QueryType: PropertyStandardQuery,
                AdditionalParameters: [0],
            };
            let mut descriptor: STORAGE_DEVICE_DESCRIPTOR = std::mem::zeroed();
            let mut returned = 0u32;
            let ok = DeviceIoControl(
                device,
                IOCTL_STORAGE_QUERY_PROPERTY,
                &query as *const _ as *const _,
                std::mem::size_of::<STORAGE_PROPERTY_QUERY>() as u32,
                &mut descriptor as *mut _ as *mut _,
                std::mem::size_of::<STORAGE_DEVICE_DESCRIPTOR>() as u32,
                &mut returned,
                std::ptr::null_mut(),
            );
            CloseHandle(device);
            ok == 0 || descriptor.BusType != BusTypeUsb
        }
    }

    #[cfg(not(windows))]
    pub fn watchable(_path: &Path) -> bool {
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tracker(roots: &[&str]) -> Tracker {
        let mut t = Tracker::default();
        t.set_roots(roots.iter().map(PathBuf::from).collect());
        t
    }

    #[test]
    fn root_for_picks_the_deepest_containing_folder_ignoring_case() {
        let t = tracker(&[r"D:\Docs", r"D:\Docs\Work", r"D:\Docs2"]);
        assert_eq!(t.root_for(Path::new(r"d:\docs\a.txt")), Some(PathBuf::from(r"D:\Docs")));
        assert_eq!(t.root_for(Path::new(r"D:\Docs\Work\b\c.txt")), Some(PathBuf::from(r"D:\Docs\Work")));
        assert_eq!(t.root_for(Path::new(r"D:\Docs2\x")), Some(PathBuf::from(r"D:\Docs2")));
        assert_eq!(t.root_for(Path::new(r"D:\Docs")), Some(PathBuf::from(r"D:\Docs")));
        assert_eq!(t.root_for(Path::new(r"D:\Other\x")), None);
    }

    #[test]
    fn the_first_change_of_a_burst_is_marked_once() {
        let mut t = tracker(&[r"D:\Docs"]);
        let root = PathBuf::from(r"D:\Docs");
        let now = Instant::now();
        assert!(t.changed(&root, now));
        t.marked(&root, Outcome::Done);
        assert!(!t.changed(&root, now + Duration::from_secs(1)));
        // A busy mark is asked again at the next change.
        let mut t = tracker(&[r"D:\Docs"]);
        assert!(t.changed(&root, now));
        t.marked(&root, Outcome::Busy);
        assert!(t.changed(&root, now + Duration::from_secs(1)));
    }

    #[test]
    fn a_folder_syncs_after_it_is_quiet_and_each_change_restarts_the_wait() {
        let mut t = tracker(&[r"D:\Docs"]);
        let root = PathBuf::from(r"D:\Docs");
        let start = Instant::now();
        t.changed(&root, start);
        assert!(t.due(start + QUIET - Duration::from_secs(1)).is_empty());
        t.changed(&root, start + Duration::from_secs(20));
        assert!(t.due(start + QUIET).is_empty());
        assert_eq!(t.due(start + Duration::from_secs(20) + QUIET), vec![root.clone()]);
        assert_eq!(t.next_wake(start + Duration::from_secs(20)), Some(QUIET));
    }

    #[test]
    fn a_done_sync_clears_the_folder_and_the_next_one_waits_for_the_gap() {
        let mut t = tracker(&[r"D:\Docs"]);
        let root = PathBuf::from(r"D:\Docs");
        let start = Instant::now();
        t.changed(&root, start);
        let synced_at = start + QUIET;
        t.synced(&root, Outcome::Done, synced_at);
        assert!(t.due(synced_at + MIN_GAP).is_empty());
        assert_eq!(t.next_wake(synced_at), None);
        // A new change right after the sync is marked again but waits for MIN_GAP, not just QUIET.
        assert!(t.changed(&root, synced_at + Duration::from_secs(1)));
        assert!(t.due(synced_at + Duration::from_secs(1) + QUIET).is_empty());
        assert_eq!(t.due(synced_at + MIN_GAP), vec![root]);
    }

    #[test]
    fn a_busy_sync_waits_another_quiet_period_and_a_dropped_one_is_forgotten() {
        let mut t = tracker(&[r"D:\Docs"]);
        let root = PathBuf::from(r"D:\Docs");
        let start = Instant::now();
        t.changed(&root, start);
        t.synced(&root, Outcome::Busy, start + QUIET);
        assert!(t.due(start + QUIET + Duration::from_secs(29)).is_empty());
        assert_eq!(t.due(start + QUIET + QUIET), vec![root.clone()]);
        t.synced(&root, Outcome::Dropped, start + QUIET + QUIET);
        assert!(t.due(start + Duration::from_secs(3600)).is_empty());
        assert!(t.changed(&root, start + Duration::from_secs(3600)));
    }

    #[test]
    fn set_roots_keeps_pending_changes_of_folders_that_stay() {
        let mut t = tracker(&[r"D:\Docs", r"D:\Old"]);
        let start = Instant::now();
        t.changed(Path::new(r"D:\Docs"), start);
        t.changed(Path::new(r"D:\Old"), start);
        t.set_roots(vec![PathBuf::from(r"D:\Docs"), PathBuf::from(r"D:\New")]);
        assert_eq!(t.due(start + QUIET), vec![PathBuf::from(r"D:\Docs")]);
        assert!(!t.changed(Path::new(r"D:\Old"), start));
    }

    #[test]
    fn changed_all_marks_every_folder_not_yet_marked() {
        let mut t = tracker(&[r"D:\A", r"D:\B"]);
        let now = Instant::now();
        t.changed(Path::new(r"D:\A"), now);
        t.marked(Path::new(r"D:\A"), Outcome::Done);
        assert_eq!(t.changed_all(now), vec![PathBuf::from(r"D:\B")]);
        assert_eq!(t.due(now + QUIET).len(), 2);
    }

    #[test]
    fn ignored_names_follow_the_engine_filters() {
        for p in [r"D:\Docs\~$report.docx", r"D:\Docs\Thumbs.db", r"D:\Docs\desktop.ini", r"D:\Docs\x.TMP", r"D:\Docs\a.partial"] {
            assert!(is_ignored(Path::new(p)), "{p}");
        }
        for p in [r"D:\Docs\report.docx", r"D:\Docs\photo.jpg"] {
            assert!(!is_ignored(Path::new(p)), "{p}");
        }
    }

    #[test]
    fn outcome_reads_the_engine_envelope() {
        assert_eq!(Outcome::from_envelope(&json!({"ok": true, "data": {"done": true}})), Outcome::Done);
        assert_eq!(Outcome::from_envelope(&json!({"ok": true, "data": {"done": false, "reason": "busy"}})), Outcome::Busy);
        assert_eq!(Outcome::from_envelope(&json!({"ok": true, "data": {"done": false, "reason": "limit"}})), Outcome::Dropped);
        assert_eq!(Outcome::from_envelope(&json!({"ok": false, "error": {"code": "internal"}})), Outcome::Dropped);
    }
}
