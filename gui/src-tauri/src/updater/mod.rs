//! App updates: check GitHub, download on a click, swap the exe when nothing is syncing, restart.
//!
//! In the app's folder only `X.exe`, `X.old.exe` and `X.download` are ever written, renamed or deleted
//! (see `swap::Names`). Settings and synced folders are never opened.

pub mod download;
pub mod release;
pub mod swap;

#[cfg(test)]
mod tests;
#[cfg(test)]
mod tests_real;

use download::{Http, Web};
use release::{Release, Version};
use serde::Serialize;
use serde_json::{json, Value};
use std::cell::Cell;
use std::ffi::OsString;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tauri::async_runtime::{spawn_blocking, Mutex as AsyncMutex};
use tauri::{AppHandle, Emitter, Manager, State};

const FEED_MAX_BYTES: u64 = 5 * 1024 * 1024;
const PROGRESS_STEP: u64 = 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Busy {
    App,
    Sync,
    Conversion,
    Purge,
    Unknown,
}

/// What the downloaded file must be.
#[derive(Clone, Debug)]
pub struct Expected {
    pub version: Version,
    pub size: u64,
    pub sha256: String,
}

#[derive(Debug)]
pub enum Outcome {
    Busy(Busy),
    /// The new exe is in place; the sync lock is still held.
    Swapped { lock: Option<File>, lock_path: Option<PathBuf> },
}

/// Reads the `status` answer: the state folder when nothing runs, `None` when there are no settings yet.
pub fn idle_from_status(status: &Result<Value, String>) -> Result<Option<PathBuf>, Busy> {
    let Ok(envelope) = status else { return Err(Busy::Unknown) };
    if envelope["ok"] != true {
        return match envelope["error"]["code"].as_str() {
            Some("config-missing") => Ok(None),
            _ => Err(Busy::Unknown),
        };
    }
    let data = &envelope["data"];
    for (field, busy) in [("SyncRunning", Busy::Sync), ("ConversionActive", Busy::Conversion), ("PurgeActive", Busy::Purge)] {
        match data[field].as_bool() {
            Some(false) => {}
            Some(true) => return Err(busy),
            None => return Err(Busy::Unknown),
        }
    }
    match data["StateDir"].as_str() {
        Some(dir) if !dir.is_empty() => Ok(Some(PathBuf::from(dir))),
        _ => Err(Busy::Unknown),
    }
}

/// Everything from the first status read to the swap. The caller holds the app's write lock.
pub fn install_core(
    names: &swap::Names,
    expected: &Expected,
    status: &dyn Fn() -> Result<Value, String>,
) -> Result<Outcome, String> {
    let state_dir = match idle_from_status(&status()) {
        Ok(dir) => dir,
        Err(busy) => return Ok(Outcome::Busy(busy)),
    };
    let lock_path = state_dir.map(|dir| dir.join("sync.lock"));
    let lock = match &lock_path {
        Some(path) => {
            // As the engine does before it takes the lock.
            let _ = path.parent().map(fs::create_dir_all);
            match swap::lock_file(path) {
                Ok(lock) => Some(lock),
                // 32 is a sharing violation: somebody holds it.
                Err(e) => return Ok(Outcome::Busy(if e.raw_os_error() == Some(32) { Busy::Sync } else { Busy::Unknown })),
            }
        }
        None => None,
    };
    // A sync that was still loading now shows up.
    if let Err(busy) = idle_from_status(&status()) {
        return Ok(Outcome::Busy(busy));
    }
    if !download::matches(&names.download, expected.size, &expected.sha256) {
        let _ = fs::remove_file(&names.download);
        return Err(download::MISMATCH.into());
    }
    swap::swap_in(names).map_err(|e| e.message(names))?;
    Ok(Outcome::Swapped { lock, lock_path })
}

// ---- start-up, before Tauri ---------------------------------------------------------------------------------

/// An old copy that takes its name back starts again under it, so that nothing keeps the old path.
/// If that start fails, this process carries on as the old copy.
pub fn restore_name_if_old() {
    if let Some(path) = std::env::current_exe().ok().and_then(|exe| swap::restore_name(&exe)) {
        let args: Vec<OsString> = std::env::args_os().skip(1).collect();
        if swap::start(&path, &args).is_ok() {
            std::process::exit(0);
        }
    }
}

/// Started by the previous version (`--updated-from <pid>`): waits for it to exit, then takes over the sync lock.
pub fn handover_from_args() -> Option<File> {
    let args: Vec<OsString> = std::env::args_os().collect();
    let value = |flag: &str| args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1));
    let pid = value("--updated-from")?.to_str()?.parse().ok()?;
    swap::wait_exit(pid, Duration::from_secs(30));
    // Trusted only a little: an existing file of exactly this name.
    let path = Path::new(value("--sync-lock")?);
    if path.file_name()? != "sync.lock" || !path.is_file() {
        return None;
    }
    swap::open_lock(path, 5)
}

// ---- state --------------------------------------------------------------------------------------------------

struct Feed {
    checked_at: String,
    releases: Vec<Release>,
}

pub struct Updater {
    names: swap::Names,
    /// Why download, install and save are refused: "dev", "preview" or "old-copy".
    off: Option<&'static str>,
    current: Version,
    handover: Arc<Mutex<Option<File>>>,
    feed: Mutex<Option<Feed>>,
    downloaded: Mutex<Option<Expected>>,
    cancel: Arc<AtomicBool>,
    /// Held by the one download, save or install that runs.
    job: AsyncMutex<()>,
}

impl Updater {
    pub fn new(handover: Option<File>, release_build: bool, preview: bool) -> Updater {
        let exe = std::env::current_exe().unwrap_or_default();
        let names = swap::Names::for_exe(&exe);
        let off = if names.running_as_old {
            Some("old-copy")
        } else if preview {
            Some("preview")
        } else {
            (!release_build).then_some("dev")
        };
        let held = handover.is_some();
        let handover = Arc::new(Mutex::new(handover));
        if held {
            let lock = Arc::clone(&handover);
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_secs(120));
                lock.lock().unwrap().take();
            });
        }
        Updater {
            names,
            off,
            current: Version::parse(env!("CARGO_PKG_VERSION")).expect("the crate version is X.Y.Z"),
            handover,
            feed: Mutex::new(None),
            downloaded: Mutex::new(None),
            cancel: Arc::new(AtomicBool::new(false)),
            job: AsyncMutex::new(()),
        }
    }

    fn allowed(&self) -> Result<(), String> {
        match self.off {
            None => Ok(()),
            Some("preview") => Err("Updates are off in preview mode.".into()),
            Some("old-copy") => Err("This is the previous version, kept by an update. It can't update itself.".into()),
            Some(_) => Err("Updates are off in development builds.".into()),
        }
    }

    fn feed_json(&self) -> Option<Value> {
        let feed = self.feed.lock().unwrap();
        let feed = feed.as_ref()?;
        let releases: Vec<Value> = feed
            .releases
            .iter()
            .map(|r| {
                json!({
                    "version": r.version.to_string(),
                    "date": r.date,
                    "notesUrl": r.notes_url,
                    "prerelease": r.prerelease,
                    "relation": release::relation(&r.version, &self.current),
                    "installable": r.asset.is_some(),
                })
            })
            .collect();
        let latest = release::latest_upgrade(&feed.releases, &self.current).map(|r| r.version.to_string());
        Some(json!({ "checkedAt": feed.checked_at, "latest": latest, "releases": releases }))
    }

    /// Downloads `version` to `X.download` and verifies it.
    async fn fetch(&self, app: &AppHandle, version: &str) -> Result<Expected, String> {
        let (version, asset) = {
            let feed = self.feed.lock().unwrap();
            let releases = feed.as_ref().map(|f| f.releases.as_slice()).unwrap_or_default();
            releases
                .iter()
                .find(|r| r.version.to_string() == version)
                .and_then(|r| Some((r.version, r.asset.clone()?)))
                .ok_or("That version can't be downloaded. Check for updates again.")?
        };
        self.cancel.store(false, Ordering::SeqCst);
        *self.downloaded.lock().unwrap() = None;
        let path = self.names.download.clone();
        let _ = fs::remove_file(&path);
        let expected = Expected { version, size: asset.size, sha256: asset.sha256.clone() };
        let (app, cancel) = (app.clone(), Arc::clone(&self.cancel));
        spawn_blocking(move || {
            let shown = Cell::new(0);
            download::fetch_verified(&Web::new(cancel)?, &asset, &path, &|done| {
                if done >= shown.get() + PROGRESS_STEP || done == asset.size {
                    shown.set(done);
                    let _ = app.emit("update-progress", json!({ "version": version.to_string(), "done": done, "total": asset.size }));
                }
            })
        })
        .await
        .map_err(|e| e.to_string())??;
        if self.cancel.load(Ordering::SeqCst) {
            let _ = fs::remove_file(&self.names.download);
            return Err(download::CANCELLED.into());
        }
        Ok(expected)
    }
}

// ---- commands -----------------------------------------------------------------------------------------------

const WORKING: &str = "PikPak Sync is already working on a download. Try again in a moment.";

#[tauri::command]
pub fn update_state(up: State<'_, Updater>) -> Value {
    json!({
        "current": up.current.to_string(),
        "off": up.off,
        "exeName": swap::file_name(&up.names.exe),
        "oldName": swap::file_name(&up.names.old),
        "feed": up.feed_json(),
    })
}

#[tauri::command]
pub async fn update_check(up: State<'_, Updater>) -> Result<Value, String> {
    let cancel = Arc::new(AtomicBool::new(false));
    let releases = spawn_blocking(move || {
        let text = Web::new(cancel)?.get_text(release::RELEASES_URL, FEED_MAX_BYTES)?;
        release::parse_releases(&text).map_err(|e| {
            crate::bridge::log(&format!("update check: {e}"));
            download::OFFLINE.to_string()
        })
    })
    .await
    .map_err(|e| e.to_string())??;
    let checked_at = chrono::Local::now().to_rfc3339();
    *up.feed.lock().unwrap() = Some(Feed { checked_at, releases });
    Ok(up.feed_json().unwrap_or_default())
}

#[tauri::command]
pub async fn update_download(app: AppHandle, up: State<'_, Updater>, version: String) -> Result<(), String> {
    up.allowed()?;
    let _job = up.job.try_lock().map_err(|_| WORKING)?;
    let expected = up.fetch(&app, &version).await?;
    *up.downloaded.lock().unwrap() = Some(expected);
    Ok(())
}

#[tauri::command]
pub async fn update_save_copy(app: AppHandle, up: State<'_, Updater>, version: String, dest: String) -> Result<(), String> {
    up.allowed()?;
    let _job = up.job.try_lock().map_err(|_| WORKING)?;
    if up.downloaded.lock().unwrap().is_some() {
        return Err("An update is waiting. Cancel it before saving a copy.".into());
    }
    let dest = PathBuf::from(dest);
    if swap::is_reserved(&up.names, &dest) {
        return Err("PikPak Sync uses that file name itself. Choose another name or folder.".into());
    }
    up.fetch(&app, &version).await?;
    let download = up.names.download.clone();
    spawn_blocking(move || {
        let copied = fs::copy(&download, &dest);
        let _ = fs::remove_file(&download);
        copied.map(drop).map_err(|e| {
            crate::bridge::log(&format!("update: saving a copy failed: {e}"));
            format!("Saving to {} didn't finish. Check or delete that file, then save again.", dest.display())
        })
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
pub async fn update_install(
    app: AppHandle,
    up: State<'_, Updater>,
    state: State<'_, crate::AppState>,
    version: String,
    minimized: bool,
) -> Result<Value, String> {
    up.allowed()?;
    let busy = |b: Busy| Ok(json!({ "busy": b }));
    let Ok(job) = up.job.try_lock() else { return busy(Busy::App) };
    let expected = up.downloaded.lock().unwrap().clone().filter(|e| e.version.to_string() == version);
    let expected = expected.ok_or("Download the update first.")?;
    let Some(write) = crate::bridge::try_write_lock() else { return busy(Busy::App) };

    let (names, root) = (up.names.clone(), state.repo_root.clone());
    let outcome = spawn_blocking(move || {
        install_core(&names, &expected, &|| crate::bridge::run(root.as_deref(), "status", &Value::Null, false))
    })
    .await
    .map_err(|e| e.to_string())?;

    let (lock, lock_path) = match outcome {
        Ok(Outcome::Swapped { lock, lock_path }) => (lock, lock_path),
        Ok(Outcome::Busy(b)) => {
            // Cancelled while this ran.
            if up.downloaded.lock().unwrap().is_none() {
                let _ = fs::remove_file(&up.names.download);
            }
            return busy(b);
        }
        Err(e) => return Err(forget(&up, e)),
    };

    let mut args: Vec<OsString> = vec!["--updated-from".into(), std::process::id().to_string().into()];
    if let Some(path) = lock_path {
        args.extend(["--sync-lock".into(), path.into()]);
    }
    let hidden = app.get_webview_window(crate::tray::MAIN_WINDOW).is_some_and(|w| !w.is_visible().unwrap_or(true));
    if minimized || hidden {
        args.push("--minimized".into());
    }
    if let Err(e) = swap::start(&up.names.exe, &args) {
        crate::bridge::log(&format!("update: the new version didn't start: {e}"));
        let undone = swap::swap_back(&up.names).err().unwrap_or(swap::SwapError::Unchanged);
        return Err(forget(&up, undone.message(&up.names)));
    }

    // Nothing may start from here on; Windows frees the sync lock when this process ends.
    std::mem::forget((lock, write, job));
    app.exit(0);
    std::thread::spawn(|| {
        std::thread::sleep(Duration::from_secs(5));
        std::process::exit(0);
    });
    Ok(json!({ "busy": null }))
}

/// After a failed install: the download goes, and the user starts again.
fn forget(up: &Updater, message: String) -> String {
    *up.downloaded.lock().unwrap() = None;
    let _ = fs::remove_file(&up.names.download);
    message
}

#[tauri::command]
pub fn update_cancel(up: State<'_, Updater>) {
    up.cancel.store(true, Ordering::SeqCst);
    *up.downloaded.lock().unwrap() = None;
    // A running download sees the flag and deletes its own file.
    if let Ok(_job) = up.job.try_lock() {
        if !up.names.running_as_old {
            let _ = fs::remove_file(&up.names.download);
        }
    }
}

/// The new version works: let syncs run again and remove a leftover download. The old copy stays.
#[tauri::command]
pub fn update_started(up: State<'_, Updater>) {
    up.handover.lock().unwrap().take();
    let Ok(_job) = up.job.try_lock() else { return };
    if up.downloaded.lock().unwrap().is_some() {
        return;
    }
    for left in swap::cleanup(&up.names) {
        crate::bridge::log(&format!("update: couldn't delete {}; trying again at the next start", left.display()));
    }
}
