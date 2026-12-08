use std::time::{SystemTime, UNIX_EPOCH};

use crate::json::json_opt_str;

#[cfg(target_os = "macos")] mod macos;
#[cfg(target_os = "windows")] mod windows;
#[cfg(not(any(target_os = "macos", target_os = "windows")))] mod fallback;

#[cfg(target_os = "macos")] use macos as imp;
#[cfg(target_os = "windows")] use windows as imp;
#[cfg(not(any(target_os = "macos", target_os = "windows")))] use fallback as imp;

#[cfg(target_os = "macos")]
pub use macos::{force_kill_external_capture_processes, kill, list_external_capture_pids, SIGINT, SIGKILL, SIGTERM};

#[allow(unused_imports)]
pub use imp::{
    atomic_replace_file, capture_screenshot, detect_wifi_device, get_dark_mode, get_wifi_status,
    local_tz_offset_secs, now_local_timestamp, set_dark_mode, set_wifi_enabled, KeepAwakeManager,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScreenshotMode { Region = 0, Fullscreen = 1, Window = 2 }

impl ScreenshotMode {
    pub fn from_code(code: i32) -> Result<Self, String> {
        match code {
            0 => Ok(Self::Region), 1 => Ok(Self::Fullscreen), 2 => Ok(Self::Window),
            _ => Err(format!("未知截屏模式代码: {code}")),
        }
    }
    #[allow(dead_code)]
    pub fn as_str(&self) -> &'static str {
        match self { Self::Region => "region", Self::Fullscreen => "fullscreen", Self::Window => "window" }
    }
}

#[derive(Debug, Clone)]
pub struct ScreenshotOutcome { pub cancelled: bool, pub mode: String, pub path: Option<String>, pub size_bytes: u64 }

#[derive(Debug, Clone)]
pub struct WifiStatus { pub available: bool, pub device: Option<String>, pub powered_on: bool, pub network_name: Option<String> }

impl WifiStatus {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"available\":{},\"device\":{},\"powered_on\":{},\"network_name\":{}}}",
            self.available, json_opt_str(self.device.as_deref()), self.powered_on, json_opt_str(self.network_name.as_deref()),
        )
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DateTimeParts { pub year: i32, pub month: u32, pub day: u32, pub hour: u32, pub minute: u32, pub second: u32 }

pub fn now_epoch_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}
pub fn is_leap_year(year: i32) -> bool { (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 }
pub fn days_in_month(year: i32, month: u32) -> u32 {
    match month { 1 | 3 | 5 | 7 | 8 | 10 | 12 => 31, 4 | 6 | 9 | 11 => 30, 2 => if is_leap_year(year) { 29 } else { 28 }, _ => 0 }
}
pub fn is_valid_calendar_date(year: i32, month: u32, day: u32) -> bool {
    (1..=12).contains(&month) && day >= 1 && day <= days_in_month(year, month)
}

/// Howard Hinnant 纯跨平台格里高利历双向换算
pub fn epoch_secs_to_datetime(epoch_secs: i64, tz_offset_secs: i32) -> DateTimeParts {
    let local = epoch_secs.saturating_add(tz_offset_secs as i64);
    let (days, rem) = (local.div_euclid(86_400), local.rem_euclid(86_400) as u32);
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    DateTimeParts {
        year: ((yoe as i64) + era * 400 + if m <= 2 { 1 } else { 0 }) as i32,
        month: m as u32,
        day: (doy - (153 * mp + 2) / 5 + 1) as u32,
        hour: rem / 3600,
        minute: (rem % 3600) / 60,
        second: rem % 60,
    }
}

pub fn datetime_to_epoch_secs(dt: DateTimeParts, tz_offset_secs: i32) -> Option<i64> {
    if !is_valid_calendar_date(dt.year, dt.month, dt.day) || dt.hour >= 24 || dt.minute >= 60 || dt.second >= 60 {
        return None;
    }
    let y = (dt.year as i64) - if dt.month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let m = dt.month as u64;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + (dt.day as u64) - 1;
    let days = era * 146_097 + (yoe * 365 + yoe / 4 - yoe / 100 + doy) as i64 - 719_468;
    Some(days * 86_400 + (dt.hour as i64) * 3600 + (dt.minute as i64) * 60 + (dt.second as i64) - tz_offset_secs as i64)
}

pub fn epoch_to_local_datetime(epoch_secs: i64, tz_offset_secs: Option<i32>) -> DateTimeParts {
    epoch_secs_to_datetime(epoch_secs, tz_offset_secs.unwrap_or_else(local_tz_offset_secs))
}
