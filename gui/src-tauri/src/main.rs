// No console window in release builds.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod autostart_migrate;
mod bridge;
mod engine;
mod quit;
mod tray;
mod updater;
mod watcher;

use serde::Serialize;
use serde_json::Value;
use std::path::PathBuf;
use tauri::{Manager, State, WindowEvent};
use tauri_plugin_window_state::{AppHandleExt, StateFlags};

/// Fixed at start-up; shared by the commands and the tray.
pub struct AppState {
    pub repo_root: Option<PathBuf>,
    pub preview_setup: bool,
    /// Display name including the development suffix for local builds.
    pub app_name: String,
}

#[derive(Serialize)]
struct AppInfo {
    preview_setup: bool,
    repo_root: String,
    version: String,
    pc_name: String,
    app_name: String,
    quit_epoch: u64,
}

fn has_flag(flag: &str) -> bool {
    std::env::args_os().skip(1).any(|a| a == flag)
}

/// Runs one bridge action off the UI thread and returns its envelope as-is.
/// Write actions run one at a time (`bridge::is_write_action`); reads stay concurrent.
/// In preview mode (`--preview-setup`) every call runs as a preview, whatever the page asks.
#[tauri::command]
async fn gui_action(
    state: State<'_, AppState>,
    action: String,
    args: Value,
    preview: bool,
    epoch: Option<u64>,
) -> Result<Value, String> {
    let root = state.repo_root.clone();
    let preview = preview || state.preview_setup;
    bridge::run_async(&quit::GATE, root, action, args, preview, epoch).await
}

/// Loads the watched folder list again (the window calls it once Home has a working status, e.g. after setup).
#[tauri::command]
fn watch_reload() {
    watcher::reload();
}

#[tauri::command]
fn app_info(app: tauri::AppHandle, state: State<'_, AppState>) -> AppInfo {
    AppInfo {
        preview_setup: state.preview_setup,
        repo_root: state
            .repo_root
            .as_ref()
            .map(|p| p.display().to_string())
            .unwrap_or_default(),
        version: app.package_info().version.to_string(),
        pc_name: std::env::var("COMPUTERNAME").unwrap_or_default(),
        app_name: state.app_name.clone(),
        quit_epoch: quit::GATE.epoch(),
    }
}

/// Size, position, maximized etc. but not visibility: start-up decides whether the window shows.
fn window_state_flags() -> StateFlags {
    StateFlags::all() & !StateFlags::VISIBLE
}

fn main() {
    // Both before anything else: an update's new process must not reach single-instance while the old one runs.
    updater::restore_name_if_old();
    let handover = updater::handover_from_args();
    let preview_setup = has_flag("--preview-setup");
    let start_minimized = has_flag("--minimized");
    // PIKPAK_BACKUP_REPO, then the folders above the exe, then the engine the exe carries.
    let repo_root = bridge::resolve_repo_root().or_else(engine::embedded_root);
    if repo_root.is_none() {
        bridge::log("start-up: no repo folder with scripts\\Invoke-GuiAction.ps1 was found and the built-in scripts could not be unpacked");
    }
    let dev = engine::build_label(
        env!("PIKPAK_BUILD_CHANNEL"),
        option_env!("PIKPAK_BUILD_BRANCH"),
    );
    let app_name = engine::app_name(dev.as_deref());

    tauri::Builder::default()
        // Must be first: a second launch hands over to this one and exits.
        .plugin(tauri_plugin_single_instance::init(|app, argv, _cwd| {
            // A sign-in autostart while the app already runs stays in the tray.
            if !argv.iter().skip(1).any(|a| a == "--minimized") {
                tray::show_main_window(app);
            }
        }))
        .plugin(
            tauri_plugin_window_state::Builder::default()
                .with_state_flags(window_state_flags())
                .build(),
        )
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_fs::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(
            tauri_plugin_autostart::Builder::new()
                .args(["--minimized"])
                .build(),
        )
        .manage(AppState {
            repo_root,
            preview_setup,
            app_name: app_name.clone(),
        })
        .manage(updater::Updater::new(handover, dev.is_none(), preview_setup))
        .invoke_handler(tauri::generate_handler![
            gui_action,
            app_info,
            tray::set_tray_status,
            tray::set_tray_paused,
            updater::update_state,
            updater::update_check,
            updater::update_download,
            updater::update_install,
            updater::update_cancel,
            updater::update_started,
            watch_reload
        ])
        .setup(move |app| {
            let quit_handle = app.handle().clone();
            quit::GATE.on_exit(move || {
                quit_handle.exit(0);
            });
            tray::create(app.handle(), &app_name)?;
            if !preview_setup {
                let state = app.state::<AppState>();
                watcher::start(app.handle().clone(), state.repo_root.clone());
            }
            if let Some(window) = app.get_webview_window(tray::MAIN_WINDOW) {
                let _ = window.set_title(&app_name);
            }
            {
                // Old "PikPak Backup" start-with-Windows entry: move it to the new name (never fails start-up).
                use tauri_plugin_autostart::ManagerExt;
                let handle = app.handle().clone();
                autostart_migrate::migrate(
                    &autostart_migrate::RegExe::run_key(),
                    preview_setup,
                    move || handle.autolaunch().enable().map_err(|e| e.to_string()),
                );
            }
            if !start_minimized {
                tray::show_main_window(app.handle());
            }
            Ok(())
        })
        .on_window_event(|window, event| {
            // Closing the window hides it to the tray; Quit is in the tray menu.
            if let WindowEvent::CloseRequested { api, .. } = event {
                if window.label() == tray::MAIN_WINDOW {
                    api.prevent_close();
                    // Save size/position now too: a Windows sign-out may end the app
                    // without the plugin's own save at exit.
                    let _ = window.app_handle().save_window_state(window_state_flags());
                    let _ = window.hide();
                }
            }
        })
        .run(tauri::generate_context!())
        .expect("PikPak Sync failed to start");
}
