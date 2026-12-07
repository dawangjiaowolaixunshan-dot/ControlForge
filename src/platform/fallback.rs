use std::fs;
use std::path::Path;

use crate::platform::{
    epoch_secs_to_datetime, now_epoch_secs, ScreenshotMode, ScreenshotOutcome, WifiStatus,
};

pub fn local_tz_offset_secs() -> i32 {
    0
}

#[allow(dead_code)]
pub fn now_local_timestamp() -> String {
    let dt = epoch_secs_to_datetime(now_epoch_secs() as i64, 0);
    format!(
        "{:04}{:02}{:02}_{:02}{:02}{:02}",
        dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second
    )
}

pub fn atomic_replace_file(tmp_path: &Path, target_path: &Path) -> Result<(), String> {
    fs::rename(tmp_path, target_path).map_err(|e| format!("替换状态文件失败: {e}"))
}

pub fn capture_screenshot(
    _mode: ScreenshotMode,
    _output_dir: &str,
) -> Result<ScreenshotOutcome, String> {
    Err("当前平台不支持内置截屏服务".to_string())
}

pub struct KeepAwakeManager;

impl KeepAwakeManager {
    pub fn new() -> Self {
        Self
    }

    pub fn is_active(&self) -> bool {
        false
    }

    pub fn set_enabled(&self, _enabled: bool) -> Result<bool, String> {
        Err("当前平台不支持内置防休眠服务".to_string())
    }

    pub fn shutdown(&self) {}
}

pub fn detect_wifi_device() -> Option<String> {
    None
}

pub fn get_wifi_status(_cached_device: Option<&str>) -> WifiStatus {
    WifiStatus {
        available: false,
        device: None,
        powered_on: false,
        network_name: None,
    }
}

pub fn set_wifi_enabled(
    _cached_device: Option<&str>,
    _enabled: bool,
) -> Result<WifiStatus, String> {
    Err("当前平台不支持无线开关控制".to_string())
}

pub fn get_dark_mode() -> bool {
    false
}

pub fn set_dark_mode(_enabled: bool) -> Result<bool, String> {
    Err("当前平台不支持深色模式控制".to_string())
}
