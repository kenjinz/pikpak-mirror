//! Acceptance criteria of the simple updater. Temp folders only; no network, no engine, no real log.

use super::download::{self, Http};
use super::release::{self, Asset, Version};
use super::swap::{self, Names, SwapError};
use super::{idle_from_status, install_core, Busy, Expected, Outcome};
use serde_json::{json, Value};
use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::{Duration, Instant};

const OLD: &[u8] = b"the old app";
const NEW: &[u8] = b"abc";
/// SHA-256 of "abc" (FIPS 180-2), so the hashing is checked against something that is not itself.
const NEW_SHA: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

pub(super) struct Temp(pub PathBuf);

impl Temp {
    pub fn new() -> Temp {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!("pikpak-updater-test-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        Temp(dir)
    }
}

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

pub(super) fn put(path: &Path, bytes: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, bytes).unwrap();
}

/// Every file below `dir` with its bytes.
pub(super) fn snapshot(dir: &Path) -> BTreeMap<PathBuf, Vec<u8>> {
    let mut out = BTreeMap::new();
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            out.extend(snapshot(&path));
        } else {
            out.insert(path.clone(), fs::read(&path).unwrap());
        }
    }
    out
}

/// An app folder with a download ready, beside the user's settings, state and synced folder.
struct Rig {
    _root: Temp,
    app: PathBuf,
    user: PathBuf,
    state: PathBuf,
    names: Names,
    before: BTreeMap<PathBuf, Vec<u8>>,
}

impl Rig {
    fn new() -> Rig {
        let root = Temp::new();
        let (app, user) = (root.0.join("app"), root.0.join("user"));
        let state = user.join("state");
        put(&user.join("config").join("mirror.config.psd1"), b"settings");
        put(&state.join("state.json"), b"state");
        put(&state.join("sync.lock"), b"lock bytes");
        put(&user.join("synced").join(".pikpak-mirror-id"), b"marker");
        let names = Names::for_exe(&app.join("X.exe"));
        put(&names.exe, OLD);
        put(&names.download, NEW);
        let before = snapshot(&user);
        Rig { _root: root, app, user, state, names, before }
    }

    fn idle(&self) -> Result<Value, String> {
        Ok(json!({ "ok": true, "data": { "Situation": "ok", "SyncRunning": false, "ConversionActive": false,
            "PurgeActive": false, "StateDir": self.state.to_str().unwrap() } }))
    }

    fn with(&self, field: &str, value: Value) -> Result<Value, String> {
        let mut status = self.idle().unwrap();
        status["data"][field] = value;
        Ok(status)
    }

    fn install(&self, status: &dyn Fn() -> Result<Value, String>) -> Result<Outcome, String> {
        let expected = Expected { version: Version(0, 5, 0), size: 3, sha256: NEW_SHA.into() };
        install_core(&self.names, &expected, status)
    }

    /// The app folder's file names and bytes.
    fn files(&self) -> Vec<(String, Vec<u8>)> {
        snapshot(&self.app).into_iter().map(|(p, b)| (swap::file_name(&p), b)).collect()
    }

    fn assert_user_data_untouched(&self) {
        assert!(snapshot(&self.user) == self.before, "the user's files changed");
    }
}

fn files(list: &[(&str, &[u8])]) -> Vec<(String, Vec<u8>)> {
    list.iter().map(|(n, b)| (n.to_string(), b.to_vec())).collect()
}

fn hold(path: &Path, share: u32) -> File {
    OpenOptions::new().read(true).share_mode(share).open(path).unwrap()
}

#[test]
fn versions_are_three_numbers_compared_as_numbers() {
    assert_eq!(Version::parse("0.10.0"), Some(Version(0, 10, 0)));
    assert!(Version(0, 10, 0) > Version(0, 9, 9));
    for bad in ["", "1.2", "1.2.3.4", "v1.2.3", "1.2.3-rc.1", "1.2.x", "+1.2.3", "1..3"] {
        assert_eq!(Version::parse(bad), None, "{bad}");
    }
}

#[test]
fn the_feed_lists_plain_versions_and_offers_only_what_can_be_verified() {
    let list = release::parse_releases(include_str!("../../tests/fixtures/updater/releases.json")).unwrap();
    let tags: Vec<&str> = list.iter().map(|r| r.tag.as_str()).collect();
    assert_eq!(tags, ["v1.0.0", "v0.10.0", "v0.9.0", "v0.8.0", "v0.7.0", "v0.6.0", "v0.5.0", "v0.4.0", "v0.3.0"]);
    let installable: Vec<&str> = list.iter().filter(|r| r.asset.is_some()).map(|r| r.tag.as_str()).collect();
    assert_eq!(installable, ["v1.0.0", "v0.10.0", "v0.9.0", "v0.4.0", "v0.3.0"]);
    let current = Version(0, 4, 0);
    assert_eq!(release::latest_upgrade(&list, &current).unwrap().tag, "v0.10.0", "not the prerelease");
    assert!(release::latest_upgrade(&list, &Version(0, 10, 0)).is_none());
    assert!(release::parse_releases(r#"{"message":"API rate limit exceeded"}"#).is_err());
}

/// Fails as `download::Web` does: never more than `max` bytes, part of the body may be written first.
struct FakeHttp {
    body: &'static [u8],
    then: Result<(), &'static str>,
}

impl Http for FakeHttp {
    fn get_text(&self, _: &str, _: u64) -> Result<String, String> {
        unreachable!()
    }

    fn download(&self, _: &str, out: &mut dyn Write, max: u64, progress: &dyn Fn(u64)) -> Result<u64, String> {
        let n = self.body.len().min(max as usize);
        out.write_all(&self.body[..n]).map_err(|e| e.to_string())?;
        progress(n as u64);
        self.then.map(|()| n as u64).map_err(str::to_string)
    }
}

#[test]
fn a_download_is_kept_only_when_complete_and_genuine() {
    let dir = Temp::new();
    let path = dir.0.join("X.download");
    let asset = Asset { name: "a".into(), url: "https://example.invalid/a".into(), size: 3, sha256: NEW_SHA.into() };
    let fetch = |body, then| download::fetch_verified(&FakeHttp { body, then }, &asset, &path, &|_| ());
    fetch(NEW, Ok(())).unwrap();
    assert_eq!(fs::read(&path).unwrap(), NEW);
    for (body, then) in [
        (&b"ab"[..], Ok(())),
        (b"abcd", Ok(())),
        (b"abd", Ok(())),
        (b"a", Err(download::OFFLINE)),
        (b"ab", Err(download::CANCELLED)),
    ] {
        assert!(fetch(body, then).is_err(), "{body:?}");
        assert!(!path.exists(), "{body:?} left a file");
    }
}

/// The real read loop behind `Web::download`, cancelled after the first piece arrives.
#[test]
fn cancel_stops_a_download_between_pieces() {
    let cancel = AtomicBool::new(false);
    let mut out = Vec::new();
    let mut body = std::io::Read::chain(&b"first"[..], &b"second"[..]);
    let result = download::pump(&mut body, &mut out, &cancel, &|_| cancel.store(true, Ordering::SeqCst));
    assert_eq!(result, Err(download::CANCELLED.to_string()));
    assert_eq!(out, b"first");
    cancel.store(false, Ordering::SeqCst);
    assert_eq!(download::pump(&mut &NEW[..], &mut out, &cancel, &|_| ()), Ok(3));
}

#[test]
fn only_a_complete_idle_status_is_idle() {
    let rig = Rig::new();
    assert_eq!(idle_from_status(&rig.idle()), Ok(Some(rig.state.clone())));
    let envelope = |code: &str| Ok(json!({ "ok": false, "error": { "code": code, "message": "m" } }));
    assert_eq!(idle_from_status(&envelope("config-missing")), Ok(None));
    for (field, busy) in [("SyncRunning", Busy::Sync), ("ConversionActive", Busy::Conversion), ("PurgeActive", Busy::Purge)] {
        assert_eq!(idle_from_status(&rig.with(field, json!(true))), Err(busy));
        assert_eq!(idle_from_status(&rig.with(field, Value::Null)), Err(Busy::Unknown), "{field}");
    }
    for unknown in [
        envelope("config-invalid"),
        envelope("internal"),
        Err("internal: the PikPak Sync helper gave no answer".into()),
        rig.with("StateDir", Value::Null),
        rig.with("StateDir", json!("")),
        Ok(json!({ "ok": true })),
    ] {
        assert_eq!(idle_from_status(&unknown), Err(Busy::Unknown), "{unknown:?}");
    }
    // The page reads these words.
    let words = json!([Busy::App, Busy::Sync, Busy::Conversion, Busy::Purge, Busy::Unknown]);
    assert_eq!(words, json!(["app", "sync", "conversion", "purge", "unknown"]));
}

fn expect_busy(rig: &Rig, busy: Busy, status: &dyn Fn() -> Result<Value, String>) {
    let before = rig.files();
    match rig.install(status) {
        Ok(Outcome::Busy(b)) => assert_eq!(b, busy),
        other => panic!("expected busy {busy:?}, got {other:?}"),
    }
    assert_eq!(rig.files(), before);
    rig.assert_user_data_untouched();
}

#[test]
fn anything_running_or_unknown_changes_nothing() {
    let rig = Rig::new();
    expect_busy(&rig, Busy::Sync, &|| rig.with("SyncRunning", json!(true)));
    expect_busy(&rig, Busy::Conversion, &|| rig.with("ConversionActive", json!(true)));
    expect_busy(&rig, Busy::Purge, &|| rig.with("PurgeActive", json!(true)));
    expect_busy(&rig, Busy::Unknown, &|| Err("internal: no answer".into()));
}

#[test]
fn a_held_sync_lock_is_busy_even_when_status_sees_no_sync() {
    // Test-SyncRunning answers false when the process list can't be read; the lock still tells.
    let rig = Rig::new();
    let engine = swap::open_lock(&rig.state.join("sync.lock"), 1).unwrap();
    let result = rig.install(&|| rig.idle());
    drop(engine);
    assert!(matches!(result, Ok(Outcome::Busy(Busy::Sync))), "{result:?}");
    assert_eq!(rig.files(), files(&[("X.download", NEW), ("X.exe", OLD)]));
    rig.assert_user_data_untouched();
}

#[test]
fn a_lock_that_cannot_be_opened_for_another_reason_is_unknown() {
    let rig = Rig::new();
    let lock = rig.state.join("sync.lock");
    let writable = fs::metadata(&lock).unwrap().permissions();
    let mut permissions = writable.clone();
    permissions.set_readonly(true);
    fs::set_permissions(&lock, permissions).unwrap(); // access denied, not held
    expect_busy(&rig, Busy::Unknown, &|| rig.idle());
    fs::set_permissions(&lock, writable).unwrap();
}

#[test]
fn a_sync_that_appears_after_the_lock_is_taken_stops_the_swap() {
    let rig = Rig::new();
    let calls = Cell::new(0);
    expect_busy(&rig, Busy::Sync, &|| {
        calls.set(calls.get() + 1);
        rig.with("SyncRunning", json!(calls.get() > 1))
    });
    assert_eq!(calls.get(), 2);
    assert!(swap::open_lock(&rig.state.join("sync.lock"), 1).is_some(), "the lock was not given back");
}

#[test]
fn a_successful_swap_holds_the_lock_and_adds_no_file() {
    let rig = Rig::new();
    let lock_path = rig.state.join("sync.lock");
    let free = RefCell::new(Vec::new());
    let outcome = rig
        .install(&|| {
            free.borrow_mut().push(swap::open_lock(&lock_path, 1).is_some());
            rig.idle()
        })
        .unwrap();
    assert_eq!(*free.borrow(), [true, false], "the second status is read under the lock");
    let Outcome::Swapped { lock, lock_path: given } = outcome else { panic!("not swapped") };
    assert_eq!(given, Some(lock_path.clone()));
    assert!(swap::open_lock(&lock_path, 1).is_none(), "a sync could start now");
    drop(lock);
    assert_eq!(rig.files(), files(&[("X.exe", NEW), ("X.old.exe", OLD)]));
    rig.assert_user_data_untouched();
    // The next update replaces the kept old copy with the version that ran just before.
    put(&rig.names.download, b"newer still");
    swap::swap_in(&rig.names).unwrap();
    assert_eq!(rig.files(), files(&[("X.exe", b"newer still"), ("X.old.exe", NEW)]));
}

#[test]
fn without_settings_it_swaps_and_creates_no_lock() {
    let rig = Rig::new();
    let outcome = rig.install(&|| Ok(json!({ "ok": false, "error": { "code": "config-missing" } })));
    assert!(matches!(outcome, Ok(Outcome::Swapped { lock: None, lock_path: None })), "{outcome:?}");
    assert_eq!(rig.files(), files(&[("X.exe", NEW), ("X.old.exe", OLD)]));
    rig.assert_user_data_untouched();
}

#[test]
fn a_download_changed_while_waiting_is_deleted_not_installed() {
    let rig = Rig::new();
    put(&rig.names.download, b"abd"); // same size
    assert_eq!(rig.install(&|| rig.idle()).unwrap_err(), download::MISMATCH);
    assert_eq!(rig.files(), files(&[("X.exe", OLD)]));
    rig.assert_user_data_untouched();
}

#[test]
fn a_failed_second_rename_puts_the_old_app_back() {
    let rig = Rig::new();
    // Readable, so it verifies, but not renamable: what antivirus does.
    let scanner = hold(&rig.names.download, 1);
    let error = rig.install(&|| rig.idle()).unwrap_err();
    drop(scanner);
    assert_eq!(error, SwapError::Unchanged.message(&rig.names));
    assert_eq!(rig.files().iter().find(|f| f.0 == "X.exe").unwrap().1, OLD);
    assert!(!rig.names.old.exists());
    rig.assert_user_data_untouched();
}

#[test]
fn a_new_version_that_cannot_start_is_swapped_back() {
    // The second time, antivirus has already removed the new exe.
    for removed in [false, true] {
        let rig = Rig::new();
        drop(rig.install(&|| rig.idle()).unwrap()); // gives the lock back
        if removed {
            fs::remove_file(&rig.names.exe).unwrap();
        } else {
            assert!(swap::start(&rig.names.exe, &[]).is_err(), "three letters are not a program");
        }
        swap::swap_back(&rig.names).unwrap();
        assert_eq!(rig.files(), files(&[("X.exe", OLD)]), "removed: {removed}");
        rig.assert_user_data_untouched();
    }
}

#[test]
fn a_leftover_old_copy_in_use_stops_the_swap() {
    let rig = Rig::new();
    put(&rig.names.old, b"older");
    let held = hold(&rig.names.old, 0);
    assert_eq!(swap::swap_in(&rig.names), Err(SwapError::OldInUse));
    drop(held);
    assert_eq!(rig.files(), files(&[("X.download", NEW), ("X.exe", OLD), ("X.old.exe", b"older")]));
}

const NEIGHBOURS: [&str; 6] =
    ["X.old.exe.txt", "X.download.bak", "X.old2.exe", "X (1).old.exe", "Other.old.exe", "Other.download"];

#[test]
fn cleanup_deletes_the_old_copy_and_the_download_and_nothing_else() {
    let rig = Rig::new();
    put(&rig.names.old, OLD);
    for name in NEIGHBOURS {
        put(&rig.app.join(name), b"mine");
    }
    let mut kept: Vec<String> = NEIGHBOURS.iter().map(|n| n.to_string()).chain(["X.exe".into()]).collect();
    kept.sort();
    // A locked file is reported and left for the next start; it doesn't keep the other one.
    let held = hold(&rig.names.old, 0);
    assert_eq!(swap::cleanup(&rig.names), std::slice::from_ref(&rig.names.old));
    assert!(rig.names.old.exists() && !rig.names.download.exists());
    drop(held);
    put(&rig.names.download, NEW);
    let held = hold(&rig.names.download, 0);
    assert_eq!(swap::cleanup(&rig.names), std::slice::from_ref(&rig.names.download));
    assert!(rig.names.download.exists() && !rig.names.old.exists());
    drop(held);
    assert!(swap::cleanup(&rig.names).is_empty());
    assert!(swap::cleanup(&rig.names).is_empty(), "nothing there is not a failure");
    let mut left: Vec<String> = rig.files().into_iter().map(|f| f.0).collect();
    left.sort();
    assert_eq!(left, kept);
    assert_eq!(fs::read(&rig.names.exe).unwrap(), OLD, "the app itself stays");
    rig.assert_user_data_untouched();
}

#[test]
fn the_old_copy_never_deletes_and_takes_the_name_back_only_when_it_is_free() {
    let rig = Rig::new();
    put(&rig.names.old, b"previous");
    let as_old = Names::for_exe(&rig.names.old);
    assert!(as_old.running_as_old && !rig.names.running_as_old);
    assert_eq!(as_old.exe, rig.names.exe);
    assert!(swap::cleanup(&as_old).is_empty());
    assert_eq!(swap::restore_name(&rig.names.old), None);
    assert_eq!(rig.files(), files(&[("X.download", NEW), ("X.exe", OLD), ("X.old.exe", b"previous")]));
    fs::remove_file(&rig.names.exe).unwrap();
    assert_eq!(swap::restore_name(&rig.names.exe), None);
    assert_eq!(swap::restore_name(&rig.names.old), Some(rig.names.exe.clone()));
    assert_eq!(rig.files(), files(&[("X.download", NEW), ("X.exe", b"previous")]));
}

#[test]
fn a_versioned_exe_name_keeps_its_name() {
    let names = Names::for_exe(Path::new(r"D:\a\PikPak-Sync-v0.4.0-windows-x64.exe"));
    assert!(!names.running_as_old);
    assert_eq!(swap::file_name(&names.old), "PikPak-Sync-v0.4.0-windows-x64.old.exe");
    assert_eq!(swap::file_name(&names.download), "PikPak-Sync-v0.4.0-windows-x64.download");
}

#[test]
fn a_write_action_waits_while_an_install_holds_the_write_lock() {
    let dir = Temp::new();
    // A stand-in bridge, so nothing runs the real engine or logs to the real gui.log.
    put(&dir.0.join("scripts").join("Invoke-GuiAction.ps1"), b"'{\"ok\":true}'");
    // Only a guard against a hang: other tests can keep writes queued for this lock for minutes on a busy machine.
    let deadline = Instant::now() + Duration::from_secs(300);
    let held = loop {
        if let Some(lock) = crate::bridge::try_write_lock() {
            break lock;
        }
        assert!(Instant::now() < deadline, "the write lock never came free");
        std::thread::sleep(Duration::from_millis(50));
    };
    let root = dir.0.clone();
    let action = std::thread::spawn(move || crate::bridge::run(Some(&root), "config.save", &Value::Null, false));
    std::thread::sleep(Duration::from_secs(3));
    assert!(!action.is_finished(), "the write action did not wait");
    drop(held);
    assert_eq!(action.join().unwrap(), Ok(json!({ "ok": true })));
}

#[test]
fn dev_and_preview_builds_refuse_to_change_anything() {
    let off = |release_build, preview| super::Updater::new(None, release_build, preview).allowed();
    assert_eq!(off(false, false), Err("Updates are off in development builds.".into()));
    assert_eq!(off(true, true), Err("Updates are off in preview mode.".into()));
    assert_eq!(off(true, false), Ok(()));
}

fn with_feed(current: Version) -> super::Updater {
    let mut up = super::Updater::new(None, true, false);
    up.current = current;
    assert_eq!(up.feed_json(), None);
    let releases = release::parse_releases(include_str!("../../tests/fixtures/updater/releases.json")).unwrap();
    *up.feed.lock().unwrap() = Some(super::Feed { checked_at: "now".into(), releases });
    up
}

/// The names the page reads (update.js); its tests use a hand-written copy of this shape.
#[test]
fn the_feed_reaches_the_page_in_the_shape_it_reads() {
    let notes = "https://github.com/kenjinz/pikpak-mirror/releases/tag/v0.10.0";
    assert_eq!(
        with_feed(Version(0, 4, 0)).feed_json(),
        Some(json!({ "checkedAt": "now", "latest": { "version": "0.10.0", "notesUrl": notes } }))
    );
    assert_eq!(with_feed(Version(0, 10, 0)).feed_json(), Some(json!({ "checkedAt": "now", "latest": null })));
}

#[test]
fn only_the_newest_release_can_be_downloaded() {
    let up = with_feed(Version(0, 4, 0));
    let (version, asset) = up.offered("0.10.0").unwrap();
    assert_eq!((version, asset.name.as_str()), (Version(0, 10, 0), "PikPak-Sync-v0.10.0-windows-x64.exe"));
    // A prerelease, a newer but not newest one, the installed one, an older one, one that does not exist.
    for refused in ["1.0.0", "0.9.0", "0.4.0", "0.3.0", "9.9.9"] {
        assert!(up.offered(refused).is_err(), "{refused}");
    }
    assert!(super::Updater::new(None, true, false).offered("0.10.0").is_err(), "nothing checked yet");
}
