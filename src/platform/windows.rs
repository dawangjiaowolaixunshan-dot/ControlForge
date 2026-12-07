use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use crate::platform::{
    datetime_to_epoch_secs, DateTimeParts, ScreenshotMode, ScreenshotOutcome, WifiStatus,
};

const MOVEFILE_REPLACE_EXISTING: u32 = 0x0000_0001;
const MOVEFILE_WRITE_THROUGH: u32 = 0x0000_0008;

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct SystemTimeWin {
    w_year: u16,
    w_month: u16,
    w_day_of_week: u16,
    w_day: u16,
    w_hour: u16,
    w_minute: u16,
    w_second: u16,
    w_milliseconds: u16,
}

impl SystemTimeWin {
    fn to_parts(self) -> DateTimeParts {
        DateTimeParts {
            year: self.w_year as i32,
            month: self.w_month as u32,
            day: self.w_day as u32,
            hour: self.w_hour as u32,
            minute: self.w_minute as u32,
            second: self.w_second as u32,
        }
    }
}

#[link(name = "kernel32")]
extern "system" {
    fn GetLocalTime(lp_system_time: *mut SystemTimeWin);
    fn GetSystemTime(lp_system_time: *mut SystemTimeWin);
    fn MoveFileExW(
        lp_existing_file_name: *const u16,
        lp_new_file_name: *const u16,
        dw_flags: u32,
    ) -> i32;
}

fn to_wide_null(path: &Path) -> Vec<u16> {
    let os_str: &OsStr = path.as_os_str();
    os_str.encode_wide().chain(Some(0)).collect()
}

pub fn local_tz_offset_secs() -> i32 {
    let mut local = SystemTimeWin::default();
    let mut utc = SystemTimeWin::default();
    unsafe {
        GetLocalTime(&mut local);
        GetSystemTime(&mut utc);
    }
    let local_epoch = datetime_to_epoch_secs(local.to_parts(), 0);
    let utc_epoch = datetime_to_epoch_secs(utc.to_parts(), 0);
    match (local_epoch, utc_epoch) {
        (Some(l), Some(u)) => {
            let diff = l - u;
            let rounded = if diff >= 0 {
                ((diff + 30) / 60) * 60
            } else {
                ((diff - 30) / 60) * 60
            };
            rounded as i32
        }
        _ => 0,
    }
}

#[allow(dead_code)]
pub fn now_local_timestamp() -> String {
    let mut local = SystemTimeWin::default();
    unsafe {
        GetLocalTime(&mut local);
    }
    format!(
        "{:04}{:02}{:02}_{:02}{:02}{:02}",
        local.w_year,
        local.w_month,
        local.w_day,
        local.w_hour,
        local.w_minute,
        local.w_second
    )
}

pub fn atomic_replace_file(tmp_path: &Path, target_path: &Path) -> Result<(), String> {
    let src_wide = to_wide_null(tmp_path);
    let dst_wide = to_wide_null(target_path);
    let flags = MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH;
    let ok = unsafe { MoveFileExW(src_wide.as_ptr(), dst_wide.as_ptr(), flags) };
    if ok != 0 {
        return Ok(());
    }
    let fallback_ok =
        unsafe { MoveFileExW(src_wide.as_ptr(), dst_wide.as_ptr(), MOVEFILE_REPLACE_EXISTING) };
    if fallback_ok != 0 {
        return Ok(());
    }
    let err = std::io::Error::last_os_error();
    Err(format!("替换状态文件失败: {err}"))
}

pub fn capture_screenshot(
    _mode: ScreenshotMode,
    _output_dir: &str,
) -> Result<ScreenshotOutcome, String> {
    Err("该操作在 Windows 端由原生服务执行".to_string())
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
        Err("该操作在 Windows 端由原生服务执行".to_string())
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
    Err("该操作在 Windows 端由原生服务执行".to_string())
}

pub fn get_dark_mode() -> bool {
    false
}

pub fn set_dark_mode(_enabled: bool) -> Result<bool, String> {
    Err("该操作在 Windows 端由原生服务执行".to_string())
}
