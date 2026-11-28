use std::fs;
use std::path::Path;
use std::process::Command;

use crate::recorder::unique_file_path;
use crate::system::now_local_timestamp;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScreenshotMode {
    Region = 0,
    Fullscreen = 1,
    Window = 2,
}

impl ScreenshotMode {
    pub fn from_code(code: i32) -> Result<Self, String> {
        match code {
            0 => Ok(ScreenshotMode::Region),
            1 => Ok(ScreenshotMode::Fullscreen),
            2 => Ok(ScreenshotMode::Window),
            _ => Err(format!("未知截屏模式代码: {code}")),
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            ScreenshotMode::Region => "region",
            ScreenshotMode::Fullscreen => "fullscreen",
            ScreenshotMode::Window => "window",
        }
    }
}

#[derive(Debug, Clone)]
pub struct ScreenshotOutcome {
    pub cancelled: bool,
    pub mode: String,
    pub path: Option<String>,
    pub size_bytes: u64,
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
