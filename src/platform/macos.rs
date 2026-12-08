use std::fs;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;

use crate::platform::{now_epoch_secs, ScreenshotMode, ScreenshotOutcome, WifiStatus};
use crate::recorder::unique_file_path;

#[repr(C)]
struct Tm {
    tm_sec: i32, tm_min: i32, tm_hour: i32, tm_mday: i32, tm_mon: i32, tm_year: i32,
    tm_wday: i32, tm_yday: i32, tm_isdst: i32, tm_gmtoff: isize, tm_zone: *const i8,
}

extern "C" {
    fn localtime_r(timep: *const i64, result: *mut Tm) -> *mut Tm;
    pub fn kill(pid: i32, sig: i32) -> i32;
}

pub const SIGINT: i32 = 2;
pub const SIGTERM: i32 = 15;
pub const SIGKILL: i32 = 9;

fn local_tm(epoch: i64) -> Option<Tm> {
    let mut tm = Tm { tm_sec: 0, tm_min: 0, tm_hour: 0, tm_mday: 0, tm_mon: 0, tm_year: 0, tm_wday: 0, tm_yday: 0, tm_isdst: 0, tm_gmtoff: 0, tm_zone: std::ptr::null() };
    unsafe { (!localtime_r(&epoch, &mut tm).is_null()).then_some(tm) }
}

pub fn local_tz_offset_secs() -> i32 {
    local_tm(now_epoch_secs() as i64).map(|t| t.tm_gmtoff as i32).unwrap_or(0)
}

pub fn now_local_timestamp() -> String {
    let epoch = now_epoch_secs() as i64;
    local_tm(epoch).map(|t| format!("{:04}{:02}{:02}_{:02}{:02}{:02}", t.tm_year + 1900, t.tm_mon + 1, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec))
        .unwrap_or_else(|| epoch.to_string())
}

pub fn atomic_replace_file(tmp_path: &Path, target_path: &Path) -> Result<(), String> {
    fs::rename(tmp_path, target_path).map_err(|e| format!("替换状态文件失败: {e}"))
}

pub fn capture_screenshot(mode: ScreenshotMode, output_dir: &str) -> Result<ScreenshotOutcome, String> {
    let dir = Path::new(output_dir);
    fs::create_dir_all(dir).map_err(|e| format!("创建截屏目录失败: {e}"))?;
    let target = unique_file_path(dir, &format!("截屏_{}.png", now_local_timestamp()));
    let target_str = target.to_string_lossy().to_string();
    let mut args = vec!["-x"];
    match mode {
        ScreenshotMode::Region => args.extend(["-i", "-s"]),
        ScreenshotMode::Fullscreen => args.push("-m"),
        ScreenshotMode::Window => args.extend(["-i", "-w", "-o"]),
    }
    args.push(&target_str);

    let out = Command::new("/usr/sbin/screencapture").args(&args).output().map_err(|e| format!("启动极速截屏失败: {e}"))?;
    if !out.status.success() {
        let _ = fs::remove_file(&target);
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() { "截屏未能完成，请检查是否已授予“录屏与系统录音”权限".into() } else { format!("截屏失败：{err}") });
    }
    match fs::metadata(&target) {
        Ok(m) if m.len() > 0 => Ok(ScreenshotOutcome { cancelled: false, mode: mode.as_str().into(), path: Some(target_str), size_bytes: m.len() }),
        _ => {
            let _ = fs::remove_file(&target);
            Ok(ScreenshotOutcome { cancelled: true, mode: mode.as_str().into(), path: None, size_bytes: 0 })
        }
    }
}

pub struct KeepAwakeManager { child: Mutex<Option<Child>> }

impl KeepAwakeManager {
    pub fn new() -> Self { Self { child: Mutex::new(None) } }
    pub fn is_active(&self) -> bool {
        let mut g = self.child.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(c) = g.as_mut() {
            if matches!(c.try_wait(), Ok(None)) { return true; }
            *g = None;
        }
        false
    }
    pub fn set_enabled(&self, enabled: bool) -> Result<bool, String> {
        let mut g = self.child.lock().unwrap_or_else(|e| e.into_inner());
        if !enabled {
            if let Some(mut c) = g.take() { let _ = c.kill(); let _ = c.wait(); }
            return Ok(false);
        }
        if g.as_mut().is_some_and(|c| matches!(c.try_wait(), Ok(None))) { return Ok(true); }
        let c = Command::new("/usr/bin/caffeinate").args(["-d", "-i", "-m"])
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null())
            .spawn().map_err(|e| format!("启动防息屏进程失败: {e}"))?;
        *g = Some(c);
        Ok(true)
    }
    pub fn shutdown(&self) { let _ = self.set_enabled(false); }
}
impl Drop for KeepAwakeManager { fn drop(&mut self) { self.shutdown(); } }

pub fn detect_wifi_device() -> Option<String> {
    let out = Command::new("/usr/sbin/networksetup").arg("-listallhardwareports").output().ok()?;
    if !out.status.success() { return None; }
    let mut is_wifi = false;
    for line in String::from_utf8_lossy(&out.stdout).lines().map(str::trim) {
        if let Some(p) = line.strip_prefix("Hardware Port:") {
            let n = p.trim();
            is_wifi = n.eq_ignore_ascii_case("Wi-Fi") || n.eq_ignore_ascii_case("AirPort");
        } else if is_wifi {
            if let Some(d) = line.strip_prefix("Device:").map(str::trim).filter(|s| !s.is_empty()) {
                return Some(d.into());
            }
        }
    }
    None
}

pub fn get_wifi_status(cached_device: Option<&str>) -> WifiStatus {
    let Some(dev) = cached_device.map(str::to_string).or_else(detect_wifi_device) else {
        return WifiStatus { available: false, device: None, powered_on: false, network_name: None };
    };
    let powered_on = Command::new("/usr/sbin/networksetup").args(["-getairportpower", &dev]).output().ok()
        .map(|o| { let s = String::from_utf8_lossy(&o.stdout); s.contains(": On") || s.trim().ends_with("On") })
        .unwrap_or(false);
    let network_name = powered_on.then(|| {
        Command::new("/usr/sbin/networksetup").args(["-getairportnetwork", &dev]).output().ok().and_then(|o| {
            let s = String::from_utf8_lossy(&o.stdout);
            s.trim().strip_prefix("Current Wi-Fi Network:").map(str::trim)
                .filter(|n| !n.is_empty() && !n.contains("not associated")).map(str::to_string)
        })
    }).flatten();
    WifiStatus { available: true, device: Some(dev), powered_on, network_name }
}

pub fn set_wifi_enabled(cached_device: Option<&str>, enabled: bool) -> Result<WifiStatus, String> {
    let dev = cached_device.map(str::to_string).or_else(detect_wifi_device).ok_or("未检测到本机无线网卡（Wi-Fi）设备")?;
    let out = Command::new("/usr/sbin/networksetup").args(["-setairportpower", &dev, if enabled { "on" } else { "off" }])
        .output().map_err(|e| format!("切换无线网络失败: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() { "切换无线网络开关失败".into() } else { format!("切换无线网络开关失败: {err}") });
    }
    Ok(get_wifi_status(Some(&dev)))
}

pub fn get_dark_mode() -> bool {
    Command::new("/usr/bin/defaults").args(["read", "-g", "AppleInterfaceStyle"]).output().ok()
        .is_some_and(|o| o.status.success() && String::from_utf8_lossy(&o.stdout).trim().eq_ignore_ascii_case("Dark"))
}

pub fn set_dark_mode(enabled: bool) -> Result<bool, String> {
    let script = format!("tell application \"System Events\" to tell appearance preferences to set dark mode to {enabled}");
    let out = Command::new("/usr/bin/osascript").args(["-e", &script]).output().map_err(|e| format!("切换深色模式失败: {e}"))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if err.is_empty() { "切换深色模式被系统拒绝，请在隐私设置中允许自动化控制".into() } else { format!("切换深色模式失败: {err}") });
    }
    Ok(get_dark_mode())
}

pub fn list_external_capture_pids(own_pid: Option<u32>) -> Vec<u32> {
    let mut pids = Vec::new();
    for name in ["screencapture", "screencaptureui"] {
        if let Some(o) = Command::new("/usr/bin/pgrep").args(["-x", name]).output().ok().filter(|o| o.status.success()) {
            for pid in String::from_utf8_lossy(&o.stdout).lines().filter_map(|l| l.trim().parse::<u32>().ok()) {
                if Some(pid) != own_pid && !pids.contains(&pid) { pids.push(pid); }
            }
        }
    }
    pids
}

pub fn force_kill_external_capture_processes(own_pid: Option<u32>) -> usize {
    list_external_capture_pids(own_pid).into_iter().filter(|&p| unsafe { kill(p as i32, SIGKILL) == 0 }).count()
}
