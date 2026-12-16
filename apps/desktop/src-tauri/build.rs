fn main() {
    // The two commands of the "update sales" program get their own permissions
    // (`allow-start-sync`, `allow-sync-status`). Nothing else is allowed to
    // the page except what the capability file lists.
    tauri_build::try_build(
        tauri_build::Attributes::new()
            .app_manifest(tauri_build::AppManifest::new().commands(&["start_sync", "sync_status"])),
    )
    .expect("failed to run tauri-build");
}
