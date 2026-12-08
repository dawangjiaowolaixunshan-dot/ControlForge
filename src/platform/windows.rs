use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use crate::platform::{datetime_to_epoch_secs, DateTimeParts, ScreenshotMode, ScreenshotOutcome, WifiStatus};

const MOVEFILE_REPLACE_EXISTING: u32 = 1;
const MOVEFILE_WRITE_THROUGH: u32 = 8;

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct SystemTimeWin {
    w_year: u16, w_month: u16, w_day_of_week: u16, w_day: u16,
    w_hour: u16, w_minute: u16, w_second: u16, w_milliseconds: u16,
}

impl SystemTimeWin {
    fn to_parts(self) -> DateTimeParts {
        DateTimeParts { year: self.w_year as i32, month: self.w_month as u32, day: self.w_day as u32, hour: self.w_hour as u32, minute: self.w_minute as u32, second: self.w_second as u32 }
    }
}

#[link(name = "kernel32")]
extern "system" {
    fn GetLocalTime(lp_system_time: *mut SystemTimeWin);
    fn GetSystemTime(lp_system_time: *mut SystemTimeWin);
    fn MoveFileExW(src: *const u16, dst: *const u16, flags: u32) -> i32;
}

fn wide(p: &Path) -> Vec<u16> { p.as_os_str().encode_wide().chain(Some(0)).collect() }

pub fn local_tz_offset_secs() -> i32 {
    let (mut local, mut utc) = (SystemTimeWin::default(), SystemTimeWin::default());
    unsafe { GetLocalTime(&mut local); GetSystemTime(&mut utc); }
    match (datetime_to_epoch_secs(local.to_parts(), 0), datetime_to_epoch_secs(utc.to_parts(), 0)) {
        (Some(l), Some(u)) => {
            let d = l - u;
            (if d >= 0 { ((d + 30) / 60) * 60 } else { ((d - 30) / 60) * 60 }) as i32
        }
        _ => 0,
    }
}

#[allow(dead_code)]
pub fn now_local_timestamp() -> String {
    let mut l = SystemTimeWin::default();
    unsafe { GetLocalTime(&mut l); }
    format!("{:04}{:02}{:02}_{:02}{:02}{:02}", l.w_year, l.w_month, l.w_day, l.w_hour, l.w_minute, l.w_second)
}

pub fn atomic_replace_file(tmp: &Path, target: &Path) -> Result<(), String> {
    let (s, d) = (wide(tmp), wide(target));
    if unsafe { MoveFileExW(s.as_ptr(), d.as_ptr(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH) } != 0
        || unsafe { MoveFileExW(s.as_ptr(), d.as_ptr(), MOVEFILE_REPLACE_EXISTING) } != 0
    {
        return Ok(());
    }
    Err(format!("替换状态文件失败: {}", std::io::Error::last_os_error()))
}

pub fn capture_screenshot(_: ScreenshotMode, _: &str) -> Result<ScreenshotOutcome, String> { Err("该操作在 Windows 端由原生服务执行".into()) }
pub struct KeepAwakeManager;
impl KeepAwakeManager {
    pub fn new() -> Self { Self }
    pub fn is_active(&self) -> bool { false }
    pub fn set_enabled(&self, _: bool) -> Result<bool, String> { Err("该操作在 Windows 端由原生服务执行".into()) }
    pub fn shutdown(&self) {}
}
pub fn detect_wifi_device() -> Option<String> { None }
pub fn get_wifi_status(_: Option<&str>) -> WifiStatus { WifiStatus { available: false, device: None, powered_on: false, network_name: None } }
pub fn set_wifi_enabled(_: Option<&str>, _: bool) -> Result<WifiStatus, String> { Err("该操作在 Windows 端由原生服务执行".into()) }
pub fn get_dark_mode() -> bool { false }
pub fn set_dark_mode(_: bool) -> Result<bool, String> { Err("该操作在 Windows 端由原生服务执行".into()) }
