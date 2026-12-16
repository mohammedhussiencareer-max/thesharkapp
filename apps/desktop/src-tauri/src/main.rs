// Prevents an extra console window on Windows in release.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod sync;

use std::sync::Arc;
use sync::{
    launch_spec, ProcessLauncher, Sink, StartError, SyncController, SyncEvent, SyncMode, SyncStatus,
};
use tauri::{AppHandle, Emitter, Manager, RunEvent, State, WindowEvent};

/// The page listens to this one event name.
const EVENT_NAME: &str = "pos-sync-event";

struct TauriSink(AppHandle);

impl Sink for TauriSink {
    fn emit(&self, event: &SyncEvent) {
        let _ = self.0.emit(EVENT_NAME, event);
    }
}

/// Starts the "update sales" program. The page gives the mode name and the two
/// credentials; the program and its file are fixed paths.
#[tauri::command]
fn start_sync(
    app: AppHandle,
    controller: State<'_, SyncController>,
    mode: SyncMode,
    publishable_key: String,
    access_token: String,
) -> Result<(), StartError> {
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(std::path::Path::to_path_buf))
        .ok_or(StartError::CannotStart)?;
    let resource_dir = app
        .path()
        .resource_dir()
        .map_err(|_| StartError::CannotStart)?;
    let spec = launch_spec(&exe_dir, &resource_dir);
    let script = std::path::PathBuf::from(spec.args.first().ok_or(StartError::CannotStart)?);
    if !spec.program.is_file() || !script.is_file() {
        return Err(StartError::CannotStart);
    }
    controller.start(&spec, mode, &publishable_key, &access_token)
}

/// Whether the program runs, and the last event of the run.
#[tauri::command]
fn sync_status(controller: State<'_, SyncController>) -> SyncStatus {
    controller.status()
}

fn main() {
    let app = tauri::Builder::default()
        .setup(|app| {
            let sink = Arc::new(TauriSink(app.handle().clone()));
            app.manage(SyncController::new(Box::new(ProcessLauncher), sink));
            Ok(())
        })
        .on_window_event(|window, event| {
            // The program ends with its window.
            if let WindowEvent::Destroyed = event {
                if let Some(controller) = window.app_handle().try_state::<SyncController>() {
                    controller.stop();
                }
            }
        })
        .invoke_handler(tauri::generate_handler![start_sync, sync_status])
        .build(tauri::generate_context!())
        .expect("error while building The Shark");
    app.run(|handle, event| {
        // ... and with the app.
        if let RunEvent::ExitRequested { .. } | RunEvent::Exit = event {
            if let Some(controller) = handle.try_state::<SyncController>() {
                controller.stop();
            }
        }
    });
}
