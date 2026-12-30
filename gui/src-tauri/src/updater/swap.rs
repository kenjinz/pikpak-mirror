//! The files next to the exe: the swap, the cleanup, and the hand-over between the two processes.

use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;
use windows_sys::Win32::Foundation::{CloseHandle, WAIT_OBJECT_0};
use windows_sys::Win32::System::Threading::{OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE};

/// `X.exe`, the old copy `X.old.exe` and the download `X.download`, all in the app's folder.
#[derive(Clone, Debug)]
pub struct Names {
    pub exe: PathBuf,
    pub old: PathBuf,
    pub download: PathBuf,
    /// This process is `X.old.exe`.
    pub running_as_old: bool,
}

impl Names {
    pub fn for_exe(running: &Path) -> Names {
        let stem = running.file_stem().unwrap_or_default().to_string_lossy().into_owned();
        let cut = stem.len().saturating_sub(4);
        let running_as_old = stem.get(cut..).is_some_and(|s| s.eq_ignore_ascii_case(".old"));
        let x = if running_as_old { &stem[..cut] } else { &stem[..] };
        let named = |end: &str| running.with_file_name(format!("{x}{end}"));
        Names { exe: named(".exe"), old: named(".old.exe"), download: named(".download"), running_as_old }
    }
}

pub fn file_name(path: &Path) -> String {
    path.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

#[derive(Debug, PartialEq, Eq)]
pub enum SwapError {
    /// A leftover old copy can't be deleted. Nothing changed.
    OldInUse,
    /// A rename failed and was undone: the app is as before, but an earlier old copy may be gone.
    Unchanged,
    /// The app is left under the old copy's name.
    Halfway,
}

impl SwapError {
    pub fn message(&self, names: &Names) -> String {
        let (old, exe) = (file_name(&names.old), file_name(&names.exe));
        match self {
            SwapError::OldInUse => format!("{old} is in use. Close the other copy of PikPak Sync and try again."),
            SwapError::Unchanged => "The update couldn't replace the app. You still have the version you were using.".into(),
            SwapError::Halfway => {
                let folder = names.exe.parent().unwrap_or(&names.exe).display();
                format!("The update stopped halfway. In {folder}, rename {old} to {exe} and open it.")
            }
        }
    }
}

/// Antivirus can hold a new file for a moment.
fn rename(from: &Path, to: &Path) -> io::Result<()> {
    let mut tries = 1;
    loop {
        match fs::rename(from, to) {
            Err(_) if tries < 10 => std::thread::sleep(Duration::from_millis(300)),
            done => return done,
        }
        tries += 1;
    }
}

/// `X.exe` becomes `X.old.exe` and `X.download` becomes `X.exe`. Renaming a running exe is allowed.
pub fn swap_in(names: &Names) -> Result<(), SwapError> {
    if names.old.exists() {
        fs::remove_file(&names.old).map_err(|_| SwapError::OldInUse)?;
    }
    rename(&names.exe, &names.old).map_err(|_| SwapError::Unchanged)?;
    if rename(&names.download, &names.exe).is_err() {
        rename(&names.old, &names.exe).map_err(|_| SwapError::Halfway)?;
        return Err(SwapError::Unchanged);
    }
    Ok(())
}

/// Undoes `swap_in` when the new exe could not be started: the old one replaces it, or takes its empty place.
pub fn swap_back(names: &Names) -> Result<(), SwapError> {
    rename(&names.old, &names.exe).map_err(|_| SwapError::Halfway)
}

/// Deletes the old copy and the download; returns those that could not be deleted. Only for a version that works:
/// until then the old copy is the way back. Run as that old copy, this deletes nothing.
pub fn cleanup(names: &Names) -> Vec<PathBuf> {
    if names.running_as_old {
        return Vec::new();
    }
    [&names.old, &names.download]
        .into_iter()
        .filter(|p| fs::remove_file(p).is_err_and(|e| e.kind() != io::ErrorKind::NotFound))
        .cloned()
        .collect()
}

/// Started as `X.old.exe` with `X.exe` missing: takes the name back. Returns the new path.
pub fn restore_name(running: &Path) -> Option<PathBuf> {
    let names = Names::for_exe(running);
    if !names.running_as_old || names.exe.exists() {
        return None;
    }
    rename(running, &names.exe).ok()?;
    Some(names.exe)
}

pub fn start(exe: &Path, args: &[OsString]) -> io::Result<()> {
    Command::new(exe).args(args).spawn().map(drop)
}

/// True when process `pid` is gone before `timeout` passes.
pub fn wait_exit(pid: u32, timeout: Duration) -> bool {
    // SAFETY: a plain wait on a handle that is opened and closed here.
    unsafe {
        let process = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid);
        if process.is_null() {
            return true; // no such process
        }
        let gone = WaitForSingleObject(process, timeout.as_millis() as u32) == WAIT_OBJECT_0;
        CloseHandle(process);
        gone
    }
}

/// Opens `sync.lock` the way the engine does (no sharing).
pub fn lock_file(path: &Path) -> io::Result<File> {
    OpenOptions::new().read(true).write(true).create(true).truncate(false).share_mode(0).open(path)
}

/// `None` when the lock can't be had in `tries` tries.
pub fn open_lock(path: &Path, tries: u32) -> Option<File> {
    (0..tries).find_map(|attempt| {
        if attempt > 0 {
            std::thread::sleep(Duration::from_millis(100));
        }
        lock_file(path).ok()
    })
}
