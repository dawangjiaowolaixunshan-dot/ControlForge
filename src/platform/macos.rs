use std::fs;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;

use crate::platform::{now_epoch_secs, ScreenshotMode, ScreenshotOutcome, WifiStatus};
use crate::recorder::unique_file_path;

/// macOS POSIX 本地时间格式化结构与外部函数声明（零第三方依赖）
#[repr(C)]
struct Tm {
    tm_sec: i32,
    tm_min: i32,
    tm_hour: i32,
    tm_mday: i32,
    tm_mon: i32,
    tm_year: i32,
    tm_wday: i32,
    tm_yday: i32,
    tm_isdst: i32,
    tm_gmtoff: isize,
    tm_zone: *const i8,
}

extern "C" {
    fn localtime_r(timep: *const i64, result: *mut Tm) -> *mut Tm;
    pub fn kill(pid: i32, sig: i32) -> i32;
}

pub const SIGINT: i32 = 2;
pub const SIGTERM: i32 = 15;
pub const SIGKILL: i32 = 9;

fn zero_tm() -> Tm {
    Tm {
        tm_sec: 0,
        tm_min: 0,
        tm_hour: 0,
        tm_mday: 0,
        tm_mon: 0,
        tm_year: 0,
        tm_wday: 0,
        tm_yday: 0,
        tm_isdst: 0,
        tm_gmtoff: 0,
        tm_zone: std::ptr::null(),
    }
}

pub fn local_tz_offset_secs() -> i32 {
    let epoch = now_epoch_secs() as i64;
    let mut tm = zero_tm();
    unsafe {
        if !localtime_r(&epoch, &mut tm).is_null() {
            return tm.tm_gmtoff as i32;
        }
    }
    0
}

pub fn now_local_timestamp() -> String {
    let epoch = now_epoch_secs() as i64;
    let mut tm = zero_tm();
    unsafe {
        if !localtime_r(&epoch, &mut tm).is_null() {
            return format!(
                "{:04}{:02}{:02}_{:02}{:02}{:02}",
                tm.tm_year + 1900,
                tm.tm_mon + 1,
                tm.tm_mday,
                tm.tm_hour,
                tm.tm_min,
                tm.tm_sec
            );
        }
    }
    format!("{}", epoch)
}

pub fn atomic_replace_file(tmp_path: &Path, target_path: &Path) -> Result<(), String> {
    fs::rename(tmp_path, target_path).map_err(|e| format!("替换状态文件失败: {e}"))
}

/// 极速无动画截屏：不传递 `-u`，彻底跳过苹果自带的右下角浮动缩略图等待动画，瞬间落盘。
pub fn capture_screenshot(mode: ScreenshotMode, output_dir: &str) -> Result<ScreenshotOutcome, String> {
    let dir_path = Path::new(output_dir);
    fs::create_dir_all(dir_path).map_err(|e| format!("创建截屏目录失败: {e}"))?;

    let file_name = format!("截屏_{}.png", now_local_timestamp());
    let target_path = unique_file_path(dir_path, &file_name);
    let target_str = target_path.to_string_lossy().to_string();

    let mut args: Vec<&str> = vec!["-x"];
    match mode {
        ScreenshotMode::Region => {
            args.push("-i");
            args.push("-s");
        }
        ScreenshotMode::Fullscreen => {
            args.push("-m");
        }
        ScreenshotMode::Window => {
            args.push("-i");
            args.push("-w");
            args.push("-o");
        }
    }
    args.push(&target_str);

    let output = Command::new("/usr/sbin/screencapture")
        .args(&args)
        .output()
        .map_err(|e| format!("启动极速截屏失败: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        if target_path.exists() {
            let _ = fs::remove_file(&target_path);
        }
        if stderr.is_empty() {
            return Err("截屏未能完成，请检查是否已授予“录屏与系统录音”权限".to_string());
        }
        return Err(format!("截屏失败：{stderr}"));
    }

    // 用户按 Esc 取消交互截屏时，screencapture 返回 0 且不创建文件
    let meta = match fs::metadata(&target_path) {
        Ok(m) if m.len() > 0 => m,
        _ => {
            if target_path.exists() {
                let _ = fs::remove_file(&target_path);
            }
            return Ok(ScreenshotOutcome {
                cancelled: true,
                mode: mode.as_str().to_string(),
                path: None,
                size_bytes: 0,
            });
        }
    };

    Ok(ScreenshotOutcome {
        cancelled: false,
        mode: mode.as_str().to_string(),
        path: Some(target_str),
        size_bytes: meta.len(),
    })
}

pub struct KeepAwakeManager {
    child: Mutex<Option<Child>>,
}

impl KeepAwakeManager {
    pub fn new() -> Self {
        Self {
            child: Mutex::new(None),
        }
    }

    pub fn is_active(&self) -> bool {
        let mut guard = self.child.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(child) = guard.as_mut() {
            match child.try_wait() {
                Ok(None) => return true,
                _ => {
                    *guard = None;
                    return false;
                }
            }
        }
        false
    }

    pub fn set_enabled(&self, enabled: bool) -> Result<bool, String> {
        let mut guard = self.child.lock().unwrap_or_else(|e| e.into_inner());
        if !enabled {
            if let Some(mut child) = guard.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
            return Ok(false);
        }

        if let Some(child) = guard.as_mut() {
            if matches!(child.try_wait(), Ok(None)) {
                return Ok(true);
            }
        }

        let child = Command::new("/usr/bin/caffeinate")
            .args(["-d", "-i", "-m"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("启动防息屏进程失败: {e}"))?;
        *guard = Some(child);
        Ok(true)
    }

    pub fn shutdown(&self) {
        let _ = self.set_enabled(false);
    }
}

impl Drop for KeepAwakeManager {
    fn drop(&mut self) {
        self.shutdown();
    }
}

pub fn detect_wifi_device() -> Option<String> {
    let output = Command::new("/usr/sbin/networksetup")
        .arg("-listallhardwareports")
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let mut is_wifi_block = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(port) = trimmed.strip_prefix("Hardware Port:") {
            let name = port.trim();
            is_wifi_block = name.eq_ignore_ascii_case("Wi-Fi") || name.eq_ignore_ascii_case("AirPort");
        } else if is_wifi_block {
            if let Some(dev) = trimmed.strip_prefix("Device:") {
                let dev_name = dev.trim();
                if !dev_name.is_empty() {
                    return Some(dev_name.to_string());
                }
            }
        }
    }
    None
}

pub fn get_wifi_status(cached_device: Option<&str>) -> WifiStatus {
    let device = cached_device
        .map(str::to_string)
        .or_else(detect_wifi_device);

    let Some(dev) = device else {
        return WifiStatus {
            available: false,
            device: None,
            powered_on: false,
            network_name: None,
        };
    };

    let powered_on = Command::new("/usr/sbin/networksetup")
        .args(["-getairportpower", &dev])
        .output()
        .ok()
        .map(|o| {
            let s = String::from_utf8_lossy(&o.stdout);
            s.contains(": On") || s.trim().ends_with("On")
        })
        .unwrap_or(false);

    let network_name = if powered_on {
        Command::new("/usr/sbin/networksetup")
            .args(["-getairportnetwork", &dev])
            .output()
            .ok()
            .and_then(|o| {
                let s = String::from_utf8_lossy(&o.stdout).trim().to_string();
                if let Some(rest) = s.strip_prefix("Current Wi-Fi Network:") {
                    let name = rest.trim();
                    if !name.is_empty() && !name.contains("not associated") {
                        return Some(name.to_string());
                    }
                }
                None
            })
    } else {
        None
    };

    WifiStatus {
        available: true,
        device: Some(dev),
        powered_on,
        network_name,
    }
}

pub fn set_wifi_enabled(cached_device: Option<&str>, enabled: bool) -> Result<WifiStatus, String> {
    let dev = cached_device
        .map(str::to_string)
        .or_else(detect_wifi_device)
        .ok_or_else(|| "未检测到本机无线网卡（Wi-Fi）设备".to_string())?;

    let state_arg = if enabled { "on" } else { "off" };
    let output = Command::new("/usr/sbin/networksetup")
        .args(["-setairportpower", &dev, state_arg])
        .output()
        .map_err(|e| format!("切换无线网络失败: {e}"))?;

    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(if err.is_empty() {
            "切换无线网络开关失败".to_string()
        } else {
            format!("切换无线网络开关失败: {err}")
        });
    }

    Ok(get_wifi_status(Some(&dev)))
}

pub fn get_dark_mode() -> bool {
    Command::new("/usr/bin/defaults")
        .args(["read", "-g", "AppleInterfaceStyle"])
        .output()
        .ok()
        .map(|o| o.status.success() && String::from_utf8_lossy(&o.stdout).trim().eq_ignore_ascii_case("Dark"))
        .unwrap_or(false)
}

pub fn set_dark_mode(enabled: bool) -> Result<bool, String> {
    let script = format!(
        "tell application \"System Events\" to tell appearance preferences to set dark mode to {}",
        if enabled { "true" } else { "false" }
    );
    let output = Command::new("/usr/bin/osascript")
        .args(["-e", &script])
        .output()
        .map_err(|e| format!("切换深色模式失败: {e}"))?;

    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(if err.is_empty() {
            "切换深色模式被系统拒绝，请在隐私设置中允许自动化控制".to_string()
        } else {
            format!("切换深色模式失败: {err}")
        });
    }

    Ok(get_dark_mode())
}

/// 统计系统中是否存在非本引擎托管的外部 screencapture 录屏/截屏残留进程
pub fn list_external_capture_pids(own_pid: Option<u32>) -> Vec<u32> {
    let mut pids = Vec::new();
    for proc_name in ["screencapture", "screencaptureui"] {
        if let Ok(output) = Command::new("/usr/bin/pgrep")
            .args(["-x", proc_name])
            .output()
        {
            if output.status.success() {
                for line in String::from_utf8_lossy(&output.stdout).lines() {
                    if let Ok(pid) = line.trim().parse::<u32>() {
                        if Some(pid) != own_pid && !pids.contains(&pid) {
                            pids.push(pid);
                        }
                    }
                }
            }
        }
    }
    pids
}

/// 强制清理外部残留的苹果系统录屏/截屏卡死进程
pub fn force_kill_external_capture_processes(own_pid: Option<u32>) -> usize {
    let pids = list_external_capture_pids(own_pid);
    let mut killed = 0usize;
    for pid in pids {
        unsafe {
            if kill(pid as i32, SIGKILL) == 0 {
                killed += 1;
            }
        }
    }
    killed
}
