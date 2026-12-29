//! The swap with real programs: the test binary plays the old and the new app.

use super::swap::{self, Names};
use super::tests::{put, snapshot, Temp};
use super::{download, handover_from_args, install_core, release::Version, restore_name_if_old, Expected, Outcome};
use serde_json::json;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

const SLEEP: &str = "PIKPAK_UPDATER_TEST_SLEEP";

fn until(what: &str, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// The old app: only does something when the parent test asks for it.
#[test]
fn child_old_version() {
    if std::env::var_os(SLEEP).is_some() {
        std::thread::sleep(Duration::from_secs(60));
    }
}

/// The new app: only when started with `--updated-from`. It reports next to the app's folder.
#[test]
fn child_new_version() {
    if !std::env::args().any(|a| a == "--updated-from") {
        return;
    }
    let out = std::env::current_exe().unwrap().parent().unwrap().parent().unwrap().to_path_buf();
    put(&out.join("started"), b"");
    let lock = handover_from_args();
    put(&out.join("handover.tmp"), if lock.is_some() { b"held" } else { b"none" });
    fs::rename(out.join("handover.tmp"), out.join("handover")).unwrap();
    until("go", || out.join("go").exists());
}

/// An old copy, or the app it starts: only with `--restore-child`. Each one that gets past start-up adds a line.
#[test]
fn child_restores_name() {
    if !std::env::args().any(|a| a == "--restore-child") {
        return;
    }
    restore_name_if_old();
    let exe = std::env::current_exe().unwrap();
    let line = format!("{} {:?}\n", swap::file_name(&exe), std::env::args().skip(1).collect::<Vec<_>>());
    let out = exe.parent().unwrap().parent().unwrap().join("ran");
    OpenOptions::new().create(true).append(true).open(out).unwrap().write_all(line.as_bytes()).unwrap();
}

#[test]
fn an_old_copy_without_the_app_starts_it_under_its_own_name_and_exits() {
    let root = Temp::new();
    let names = Names::for_exe(&root.0.join("app").join("X.exe"));
    fs::create_dir_all(root.0.join("app")).unwrap();
    fs::copy(std::env::current_exe().unwrap(), &names.old).unwrap();
    let args = ["updater::tests_real::child_restores_name", "--exact", "--", "--restore-child"];
    assert!(Command::new(&names.old).args(args).status().unwrap().success());
    until("the restarted app", || root.0.join("ran").exists());
    until("it to exit", || fs::remove_file(&names.exe).is_ok());
    assert_eq!(fs::read_to_string(root.0.join("ran")).unwrap(), format!("X.exe {:?}\n", args));
    assert!(!names.old.exists());
}

fn new_args(pid: u32, lock: &Path) -> Vec<OsString> {
    let mut args: Vec<OsString> =
        ["updater::tests_real::child_new_version", "--exact", "--", "--updated-from"].map(Into::into).to_vec();
    args.extend([pid.to_string().into(), "--sync-lock".into(), lock.into()]);
    args
}

#[test]
fn a_running_app_is_replaced_and_the_new_one_takes_over_the_sync_lock() {
    let root = Temp::new();
    let (app, user) = (root.0.join("app"), root.0.join("user"));
    let state = user.join("state");
    put(&user.join("config").join("mirror.config.psd1"), b"settings");
    put(&user.join("synced").join(".pikpak-mirror-id"), b"marker");
    put(&state.join("sync.lock"), b"");
    let before = snapshot(&user);
    let names = Names::for_exe(&app.join("X.exe"));
    fs::create_dir_all(&app).unwrap();
    fs::copy(std::env::current_exe().unwrap(), &names.exe).unwrap();
    fs::copy(&names.exe, &names.download).unwrap();
    // Bytes after the image don't stop it running, and tell the two apart.
    OpenOptions::new().append(true).open(&names.download).unwrap().write_all(b"new version").unwrap();
    let old_hash = download::sha256_file(&names.exe).unwrap();
    let expected = Expected {
        version: Version(9, 9, 9),
        size: fs::metadata(&names.download).unwrap().len(),
        sha256: download::sha256_file(&names.download).unwrap(),
    };

    let mut old = Command::new(&names.exe)
        .args(["updater::tests_real::child_old_version", "--exact"])
        .env(SLEEP, "1")
        .spawn()
        .unwrap();
    let status = || {
        Ok(json!({ "ok": true, "data": { "SyncRunning": false, "ConversionActive": false,
            "PurgeActive": false, "StateDir": state.to_str().unwrap() } }))
    };
    let Ok(Outcome::Swapped { lock, lock_path }) = install_core(&names, &expected, &status) else {
        old.kill().unwrap();
        panic!("the running app was not swapped");
    };
    assert_eq!(download::sha256_file(&names.exe).unwrap(), expected.sha256);
    assert_eq!(download::sha256_file(&names.old).unwrap(), old_hash);

    swap::start(&names.exe, &new_args(old.id(), &lock_path.clone().unwrap())).unwrap();
    until("the new app", || root.0.join("started").exists());
    std::thread::sleep(Duration::from_millis(700));
    assert!(!root.0.join("handover").exists(), "it did not wait for the old app to exit");
    drop(lock); // the old app exiting frees it
    old.kill().unwrap();
    old.wait().unwrap();
    until("the hand-over", || root.0.join("handover").exists());
    assert_eq!(fs::read(root.0.join("handover")).unwrap(), b"held");
    assert!(swap::open_lock(&state.join("sync.lock"), 1).is_none(), "an engine sync could start");

    until("cleanup", || swap::cleanup(&names).is_empty());
    let left: Vec<_> = fs::read_dir(&app).unwrap().map(|e| e.unwrap().file_name()).collect();
    assert_eq!(left, ["X.exe", "X.old.exe"]); // no X.download
    assert_eq!(download::sha256_file(&names.old).unwrap(), old_hash, "the old copy is kept");
    put(&root.0.join("go"), b"");
    until("the new app to exit", || fs::remove_file(&names.exe).is_ok());
    assert!(snapshot(&user) == before, "the user's files changed");
}

#[test]
fn the_lock_argument_is_only_an_existing_file_named_sync_lock() {
    // A process that is already gone.
    let mut gone = Command::new("cmd").args(["/c", "exit"]).spawn().unwrap();
    gone.wait().unwrap();
    for (file, exists, answer) in
        [("sync.lock", true, "held"), ("sync.lock.bak", true, "none"), ("sync.lock", false, "none")]
    {
        let root = Temp::new();
        let exe = root.0.join("app").join("X.exe");
        fs::create_dir_all(exe.parent().unwrap()).unwrap();
        fs::copy(std::env::current_exe().unwrap(), &exe).unwrap();
        let lock = root.0.join(file);
        if exists {
            put(&lock, b"bytes");
        }
        put(&root.0.join("go"), b"");
        swap::start(&exe, &new_args(gone.id(), &lock)).unwrap();
        until("the answer", || root.0.join("handover").exists());
        assert_eq!(fs::read_to_string(root.0.join("handover")).unwrap(), answer, "{file} {exists}");
        until("the child to exit", || fs::remove_file(&exe).is_ok());
        assert_eq!(lock.exists(), exists, "{file} was created or removed");
        assert!(!exists || fs::read(&lock).unwrap() == b"bytes");
    }
}
