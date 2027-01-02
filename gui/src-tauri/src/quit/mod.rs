//! The quit gate: an action that has begun finishes, and nothing waiting starts once Quit was asked.
//! The bridge asks `GATE.enter` for every write action after it gets `WRITE_LOCK` and before its child starts.
//! Folder actions also carry the page's epoch, so a slow page can't start a dropped item after a cancelled Quit.

use serde_json::{json, Value};
use std::sync::Mutex;

pub static GATE: Gate = Gate::new();

pub struct Gate {
    state: Mutex<State>,
}

struct State {
    quitting: bool,
    exiting: bool,
    running: u32,
    epoch: u64,
    exit: Option<Box<dyn Fn() + Send + Sync>>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Quit {
    Now,
    Finishing,
}

/// Held for the whole child run of one write action; dropping it ends the action.
pub struct Pass<'a> {
    gate: &'a Gate,
    folder: bool,
}

impl Gate {
    pub const fn new() -> Gate {
        Gate {
            state: Mutex::new(State {
                quitting: false,
                exiting: false,
                running: 0,
                epoch: 0,
                exit: None,
            }),
        }
    }

    /// What "exit" does; called at most once.
    pub fn on_exit(&self, f: impl Fn() + Send + Sync + 'static) {
        let mut st = self.lock();
        st.exit = Some(Box::new(f));
    }

    /// Starts at 0 and rises on each Quit that wasn't cancelled.
    pub fn epoch(&self) -> u64 {
        self.lock().epoch
    }

    /// From request() until cancel(), and while exiting.
    pub fn is_quitting(&self) -> bool {
        let st = self.lock();
        st.quitting || st.exiting
    }

    /// Asks to run a write action. None means refused; a folder action must ask with the current epoch.
    pub fn enter(&self, action: &str, asked: u64) -> Option<Pass<'_>> {
        let mut st = self.lock();
        if st.quitting || st.exiting {
            return None;
        }
        let folder = is_folder_action(action);
        if folder && asked != st.epoch {
            return None;
        }
        if folder {
            st.running += 1;
        }
        Some(Pass { gate: self, folder })
    }

    pub fn request(&self) -> Quit {
        let (quit, exit) = {
            let mut st = self.lock();
            if st.exiting {
                return Quit::Finishing;
            }
            if st.quitting {
                return Quit::Finishing;
            }
            st.quitting = true;
            st.epoch += 1;
            if st.running > 0 {
                (Quit::Finishing, None)
            } else {
                st.exiting = true;
                (Quit::Now, st.exit.take())
            }
        };
        if let Some(f) = exit {
            f();
        }
        quit
    }

    /// True when a Quit was cancelled. After the exit has begun false, and everything stays refused.
    pub fn cancel(&self) -> bool {
        let mut st = self.lock();
        if st.quitting && !st.exiting {
            st.quitting = false;
            true
        } else {
            false
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Drop for Pass<'_> {
    fn drop(&mut self) {
        let exit = {
            let mut st = self.gate.lock();
            if self.folder {
                st.running = st.running.saturating_sub(1);
            }
            if self.folder && st.quitting && !st.exiting && st.running == 0 {
                st.exiting = true;
                st.exit.take()
            } else {
                None
            }
        };
        if let Some(f) = exit {
            f();
        }
    }
}

/// The engine calls of the folder action list plus `folders.deleteRemote`.
pub fn is_folder_action(action: &str) -> bool {
    matches!(
        action,
        "folders.add"
            | "folders.pause"
            | "folders.resume"
            | "folders.stop"
            | "folders.stopInside"
            | "folders.start"
            | "folders.forget"
            | "folders.deleteRemote"
            | "sync.folder"
            | "sync.startTargets"
    )
}

pub fn refusal() -> Value {
    json!({
        "ok": false,
        "error": {
            "code": "quitting",
            "message": "PikPak Sync is closing. Nothing was changed."
        }
    })
}

#[cfg(test)]
mod tests;
