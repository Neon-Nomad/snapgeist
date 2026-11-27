#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use ad_disk::{DiskInfo, DiskProvider, MockDiskProvider};

#[tauri::command]
fn get_disks() -> Result<Vec<DiskInfo>, String> {
    MockDiskProvider.list_disks().map_err(|e| e.to_string())
}

fn main() {
    tauri::Builder::default()
        .invoke_handler(tauri::generate_handler![get_disks])
        .run(tauri::generate_context!())
        .expect("error while running Snapgeist");
}
