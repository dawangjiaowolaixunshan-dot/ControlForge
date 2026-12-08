use std::fs;
use std::path::Path;

use crate::platform::{epoch_secs_to_datetime, now_epoch_secs, ScreenshotMode, ScreenshotOutcome, WifiStatus};

pub fn local_tz_offset_secs() -> i32 { 0 }
#[allow(dead_code)]
pub fn now_local_timestamp() -> String {
    let dt = epoch_secs_to_datetime(now_epoch_secs() as i64, 0);
    format!("{:04}{:02}{:02}_{:02}{:02}{:02}", dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second)
}
pub fn atomic_replace_file(tmp: &Path, target: &Path) -> Result<(), String> {
    fs::rename(tmp, target).map_err(|e| format!("替换状态文件失败: {e}"))
}
pub fn capture_screenshot(_: ScreenshotMode, _: &str) -> Result<ScreenshotOutcome, String> { Err("当前平台不支持内置截屏服务".into()) }
pub struct KeepAwakeManager;
impl KeepAwakeManager {
    pub fn new() -> Self { Self }
    pub fn is_active(&self) -> bool { false }
    pub fn set_enabled(&self, _: bool) -> Result<bool, String> { Err("当前平台不支持内置防休眠服务".into()) }
    pub fn shutdown(&self) {}
}
pub fn detect_wifi_device() -> Option<String> { None }
pub fn get_wifi_status(_: Option<&str>) -> WifiStatus { WifiStatus { available: false, device: None, powered_on: false, network_name: None } }
pub fn set_wifi_enabled(_: Option<&str>, _: bool) -> Result<WifiStatus, String> { Err("当前平台不支持无线开关控制".into()) }
pub fn get_dark_mode() -> bool { false }
pub fn set_dark_mode(_: bool) -> Result<bool, String> { Err("当前平台不支持深色模式控制".into()) }
