//! Quit: refuse what hasn't begun, wait for what has. The bridge here is a harmless fake script that records
//! that it began and then waits for a file, so a test decides when an action ends. Each test has its own gate.

use super::*;
use crate::bridge;
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};

/// A hang guard only. A call here can queue for `WRITE_LOCK` behind the PowerShell runs of every other test in
/// this binary, and on a busy machine each of those takes many seconds.
const WAIT: Duration = Duration::from_secs(300);
/// Long enough for a call just started to have reached the write lock.
const QUEUE: Duration = Duration::from_millis(500);

/// A gate of this test's own, and how often its exit function has run.
fn new_gate() -> (&'static Gate, Arc<AtomicUsize>) {
    let gate: &'static Gate = Box::leak(Box::new(Gate::new()));
    let exits = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&exits);
    gate.on_exit(move || {
        count.fetch_add(1, Ordering::SeqCst);
    });
    (gate, exits)
}

/// A repo whose bridge writes `begun-<action>` next to itself, waits until `go` exists (at most 30 s), then
/// answers ok.
fn repo(name: &str) -> PathBuf {
    let base = std::env::temp_dir().join(format!("pikpak-quit-test-{}-{}", name, std::process::id()));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(base.join("scripts")).unwrap();
    let script = concat!(
        "$request = [Console]::In.ReadToEnd() | ConvertFrom-Json\r\n",
        "Set-Content -LiteralPath (Join-Path $PSScriptRoot ('begun-' + $request.action)) -Value 'x'\r\n",
        "$end = [DateTime]::UtcNow.AddSeconds(30)\r\n",
        "while ([DateTime]::UtcNow -lt $end -and -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'go'))) {\r\n",
        "  Start-Sleep -Milliseconds 50\r\n",
        "}\r\n",
        "'{\"ok\":true,\"data\":{}}'\r\n",
    );
    fs::write(base.join("scripts").join("Invoke-GuiAction.ps1"), script).unwrap();
    base
}

/// Lets every waiting and later bridge run of `base` end.
fn go(base: &Path) {
    fs::write(base.join("scripts").join("go"), "x").unwrap();
}

fn begun(base: &Path, action: &str) -> bool {
    base.join("scripts").join(format!("begun-{action}")).exists()
}

fn wait_begun(base: &Path, action: &str) {
    let end = Instant::now() + WAIT;
    while !begun(base, action) {
        assert!(Instant::now() < end, "{action} never started");
        std::thread::sleep(Duration::from_millis(50));
    }
}

type Answer = mpsc::Receiver<Result<Value, String>>;

/// Starts a call as the page makes it, without waiting for its answer.
fn start(gate: &'static Gate, base: &Path, action: &str, epoch: Option<u64>) -> Answer {
    let (tx, rx) = mpsc::channel();
    let root = base.to_path_buf();
    let action = action.to_string();
    tauri::async_runtime::spawn(async move {
        let _ = tx.send(bridge::run_async(gate, Some(root), action, json!({}), false, epoch).await);
    });
    rx
}

fn answer(call: &Answer) -> Value {
    call.recv_timeout(WAIT).expect("no answer").expect("an envelope")
}

#[test]
fn quit_with_nothing_running_exits_at_once() {
    let (gate, exits) = new_gate();
    assert_eq!(gate.epoch(), 0);
    assert!(!gate.is_quitting());

    assert_eq!(gate.request(), Quit::Now);
    assert_eq!(exits.load(Ordering::SeqCst), 1);
    assert!(gate.is_quitting());

    assert!(
        gate.enter("folders.stop", gate.epoch()).is_none(),
        "a folder action after the exit"
    );
    assert!(
        gate.enter("config.save", gate.epoch()).is_none(),
        "another write after the exit"
    );
    // Too late to take it back: the app is on its way out.
    assert!(!gate.cancel());
    assert!(
        gate.enter("folders.stop", gate.epoch()).is_none(),
        "a folder action after a late cancel"
    );
    assert_eq!(exits.load(Ordering::SeqCst), 1);
}

#[test]
fn quit_waits_for_the_running_folder_action_then_exits_once() {
    let base = repo("waits");
    let (gate, exits) = new_gate();
    let pause = start(gate, &base, "folders.pause", Some(0));
    wait_begun(&base, "folders.pause");

    assert_eq!(gate.request(), Quit::Finishing);
    assert!(gate.is_quitting());
    assert_eq!(exits.load(Ordering::SeqCst), 0, "exited while an action ran");

    go(&base);
    assert_eq!(answer(&pause)["ok"], true, "the running action must finish");
    assert_eq!(exits.load(Ordering::SeqCst), 1);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn a_write_waiting_for_the_lock_is_refused() {
    let base = repo("queued");
    let (gate, exits) = new_gate();
    let pause = start(gate, &base, "folders.pause", Some(0));
    wait_begun(&base, "folders.pause");
    let stop = start(gate, &base, "folders.stop", Some(0));
    std::thread::sleep(QUEUE);
    assert!(stop.try_recv().is_err(), "the second write did not wait for the first");

    assert_eq!(gate.request(), Quit::Finishing);
    go(&base);
    assert_eq!(answer(&pause)["ok"], true);
    assert_eq!(answer(&stop), refusal());
    assert!(!begun(&base, "folders.stop"), "a refused action was started");
    assert_eq!(exits.load(Ordering::SeqCst), 1);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn no_other_write_starts_while_quitting() {
    let base = repo("refused");
    go(&base);
    let (gate, exits) = new_gate();
    let running = gate.enter("folders.pause", 0).expect("the running action");
    assert_eq!(gate.request(), Quit::Finishing);

    let save = bridge::run_on(gate, Some(&base), "config.save", &json!({}), false).expect("an envelope");
    assert_eq!(save, refusal());
    assert_eq!(
        save,
        json!({"ok": false, "error": {"code": "quitting", "message": "PikPak Sync is closing. Nothing was changed."}})
    );
    assert!(!begun(&base, "config.save"), "a refused write was started");

    let status = bridge::run_on(gate, Some(&base), "status", &json!({}), false).expect("an envelope");
    assert_eq!(status["ok"], true, "a read is never refused: {status}");
    assert!(begun(&base, "status"));

    assert_eq!(exits.load(Ordering::SeqCst), 0);
    drop(running);
    assert_eq!(exits.load(Ordering::SeqCst), 1);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn a_failed_or_timed_out_action_still_lets_the_app_exit() {
    let (gate, exits) = new_gate();
    let pass = gate.enter("folders.stop", 0).expect("the running action");
    assert_eq!(gate.request(), Quit::Finishing);

    let action = std::thread::spawn(move || {
        let _pass = pass;
        panic!("the action failed");
    });
    assert!(action.join().is_err(), "the action was meant to fail");
    assert_eq!(exits.load(Ordering::SeqCst), 1);
}

#[test]
fn opening_the_app_cancels_the_quit() {
    let base = repo("cancelled");
    let (gate, exits) = new_gate();
    assert!(!gate.cancel(), "nothing to cancel yet");
    let pause = start(gate, &base, "folders.pause", Some(0));
    wait_begun(&base, "folders.pause");

    assert_eq!(gate.request(), Quit::Finishing);
    assert!(gate.cancel());
    assert!(!gate.is_quitting());
    assert!(!gate.cancel(), "a second cancel has nothing to cancel");

    go(&base);
    assert_eq!(answer(&pause)["ok"], true);
    assert_eq!(exits.load(Ordering::SeqCst), 0, "exited after the quit was cancelled");

    let resume = start(gate, &base, "folders.resume", Some(gate.epoch()));
    assert_eq!(answer(&resume)["ok"], true, "a call with the new epoch must run");
    assert!(begun(&base, "folders.resume"));
    assert_eq!(exits.load(Ordering::SeqCst), 0);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn a_call_from_before_the_quit_is_refused_after_the_quit_was_cancelled() {
    let base = repo("old-epoch");
    let (gate, exits) = new_gate();
    assert!(
        gate.enter("folders.stop", 1).is_none(),
        "an epoch that isn't the current one"
    );
    let pause = start(gate, &base, "folders.pause", Some(0));
    wait_begun(&base, "folders.pause");
    // All three wait for the write lock through the quit and its cancel. The second has no epoch of the
    // page's: the gate's is taken when the call is made, not when it gets the lock.
    let stop = start(gate, &base, "folders.stop", Some(0));
    let again = start(gate, &base, "folders.start", None);
    let save = start(gate, &base, "config.save", Some(0));
    std::thread::sleep(QUEUE);

    assert_eq!(gate.request(), Quit::Finishing);
    assert!(gate.cancel());
    assert_eq!(gate.epoch(), 1);
    go(&base);

    assert_eq!(answer(&pause)["ok"], true);
    assert_eq!(answer(&stop), refusal(), "a folder action with the old epoch");
    assert_eq!(answer(&again), refusal(), "a folder action made before the quit");
    assert_eq!(answer(&save)["ok"], true, "another write still runs");
    assert!(!begun(&base, "folders.stop"));
    assert!(!begun(&base, "folders.start"));
    assert!(begun(&base, "config.save"));

    // The same for a call that arrives only now, as from a page too slow to have emptied its list.
    let late = start(gate, &base, "folders.stop", Some(0));
    assert_eq!(answer(&late), refusal());
    assert!(!begun(&base, "folders.stop"));
    assert_eq!(exits.load(Ordering::SeqCst), 0);
    let _ = fs::remove_dir_all(&base);
}

#[test]
fn a_second_quit_changes_nothing() {
    let (gate, exits) = new_gate();
    let running = gate.enter("folders.pause", 0).expect("the running action");
    assert_eq!(gate.request(), Quit::Finishing);
    assert_eq!(gate.epoch(), 1, "a quit raises the epoch");

    assert_eq!(gate.request(), Quit::Finishing);
    assert_eq!(gate.epoch(), 1);
    assert!(gate.is_quitting());
    assert_eq!(exits.load(Ordering::SeqCst), 0);

    drop(running);
    assert_eq!(exits.load(Ordering::SeqCst), 1);
    gate.request();
    assert_eq!(exits.load(Ordering::SeqCst), 1, "the exit function runs at most once");
}

#[test]
fn another_write_does_not_hold_the_quit() {
    let (gate, exits) = new_gate();
    let signin = gate.enter("setup.signin", 0).expect("the sign-in");
    assert_eq!(gate.request(), Quit::Now);
    assert_eq!(exits.load(Ordering::SeqCst), 1);
    drop(signin);
    assert_eq!(exits.load(Ordering::SeqCst), 1);
}

#[test]
fn folder_actions_are_write_actions() {
    for action in [
        "folders.add",
        "folders.pause",
        "folders.resume",
        "folders.stop",
        "folders.stopInside",
        "folders.start",
        "folders.forget",
        "folders.deleteRemote",
        "sync.folder",
        "sync.startTargets",
    ] {
        assert!(is_folder_action(action), "{action} is a folder action");
        assert!(bridge::is_write_action(action), "{action} is a write action");
    }
    for action in [
        "config.save",
        "setup.signin",
        "folders.convert",
        "folders.identify",
        "status",
    ] {
        assert!(!is_folder_action(action), "{action} is not a folder action");
    }
}
