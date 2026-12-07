use std::fs;
use std::path::{Path, PathBuf};

use crate::json::{json_opt_str, json_opt_u64, json_str, parse_json, JsonValue};
use crate::platform::atomic_replace_file;

const MAX_HISTORY_ITEMS: usize = 20;

pub fn is_valid_naming_style(style: &str) -> bool {
    matches!(style, "date_first" | "kind_first" | "content_date_first")
}

/// 构造跨平台默认媒体保存目录（截屏目录, 录屏目录）
pub fn default_dirs_for_platform(home: &Path, is_windows: bool) -> (String, String) {
    let screenshot_dir = home
        .join("Pictures")
        .join("ControlForge")
        .to_string_lossy()
        .to_string();
    let rec_folder = if is_windows { "Videos" } else { "Movies" };
    let recording_dir = home
        .join(rec_folder)
        .join("ControlForge")
        .to_string_lossy()
        .to_string();
    (screenshot_dir, recording_dir)
}

#[allow(dead_code)]
pub fn default_state_file_for_macos(home: &Path) -> PathBuf {
    home.join("Library")
        .join("Application Support")
        .join("ControlForge")
        .join("state.json")
}

#[allow(dead_code)]
pub fn default_state_file_for_windows(local_app_data: Option<&Path>, home: &Path) -> PathBuf {
    local_app_data
        .unwrap_or(home)
        .join("ControlForge")
        .join("state.json")
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppConfig {
    pub screenshot_dir: String,
    pub recording_dir: String,
    pub auto_copy_screenshot: bool,
    pub record_microphone: bool,
    pub record_system_audio: bool,
    pub show_clicks_in_recording: bool,
    pub auto_analyze_capture: bool,
    pub rename_analyzed_files: bool,
    pub naming_style: String,
}

impl AppConfig {
    pub fn default_for_home(home: &Path) -> Self {
        Self::default_for_platform(home, cfg!(target_os = "windows"))
    }

    pub fn default_for_platform(home: &Path, is_windows: bool) -> Self {
        let (screenshot_dir, recording_dir) = default_dirs_for_platform(home, is_windows);
        Self {
            screenshot_dir,
            recording_dir,
            auto_copy_screenshot: true,
            record_microphone: false,
            record_system_audio: false,
            show_clicks_in_recording: false,
            auto_analyze_capture: true,
            rename_analyzed_files: true,
            naming_style: "date_first".to_string(),
        }
    }

    pub fn to_json(&self) -> String {
        format!(
            "{{\"screenshot_dir\":{},\"recording_dir\":{},\"auto_copy_screenshot\":{},\"record_microphone\":{},\"record_system_audio\":{},\"show_clicks_in_recording\":{},\"auto_analyze_capture\":{},\"rename_analyzed_files\":{},\"naming_style\":{}}}",
            json_str(&self.screenshot_dir),
            json_str(&self.recording_dir),
            self.auto_copy_screenshot,
            self.record_microphone,
            self.record_system_audio,
            self.show_clicks_in_recording,
            self.auto_analyze_capture,
            self.rename_analyzed_files,
            json_str(&self.naming_style),
        )
    }

    pub fn apply_json_patch(&mut self, raw: &str) -> Result<(), String> {
        let val = parse_json(raw)?;
        if let Some(dir) = val.get("screenshot_dir").and_then(JsonValue::as_str) {
            let trimmed = dir.trim();
            if !trimmed.is_empty() {
                self.screenshot_dir = expand_tilde(trimmed);
            }
        }
        if let Some(dir) = val.get("recording_dir").and_then(JsonValue::as_str) {
            let trimmed = dir.trim();
            if !trimmed.is_empty() {
                self.recording_dir = expand_tilde(trimmed);
            }
        }
        if let Some(v) = val.get("auto_copy_screenshot").and_then(JsonValue::as_bool) {
            self.auto_copy_screenshot = v;
        }
        if let Some(v) = val.get("record_microphone").and_then(JsonValue::as_bool) {
            self.record_microphone = v;
        }
        if let Some(v) = val.get("record_system_audio").and_then(JsonValue::as_bool) {
            self.record_system_audio = v;
        }
        if let Some(v) = val.get("show_clicks_in_recording").and_then(JsonValue::as_bool) {
            self.show_clicks_in_recording = v;
        }
        if let Some(v) = val.get("auto_analyze_capture").and_then(JsonValue::as_bool) {
            self.auto_analyze_capture = v;
        }
        if let Some(v) = val.get("rename_analyzed_files").and_then(JsonValue::as_bool) {
            self.rename_analyzed_files = v;
        }
        if let Some(style) = val.get("naming_style").and_then(JsonValue::as_str) {
            let trimmed = style.trim();
            if !trimmed.is_empty() {
                if !is_valid_naming_style(trimmed) {
                    return Err(format!(
                        "不支持的命名风格 \"{}\"，可选 date_first / kind_first / content_date_first",
                        trimmed
                    ));
                }
                self.naming_style = trimmed.to_string();
            }
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureRecord {
    pub id: String,
    pub kind: String, // "screenshot" | "recording"
    pub mode: String, // "region" | "fullscreen" | "window"
    pub path: String,
    pub created_at_epoch: u64,
    pub size_bytes: u64,
    pub duration_secs: Option<u64>,
    pub display_title: Option<String>,
    pub content_date: Option<String>,
    pub category: Option<String>,
    pub app_name: Option<String>,
    pub summary: Option<String>,
}

impl CaptureRecord {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"id\":{},\"kind\":{},\"mode\":{},\"path\":{},\"created_at_epoch\":{},\"size_bytes\":{},\"duration_secs\":{},\"display_title\":{},\"content_date\":{},\"category\":{},\"app_name\":{},\"summary\":{}}}",
            json_str(&self.id),
            json_str(&self.kind),
            json_str(&self.mode),
            json_str(&self.path),
            self.created_at_epoch,
            self.size_bytes,
            json_opt_u64(self.duration_secs),
            json_opt_str(self.display_title.as_deref()),
            json_opt_str(self.content_date.as_deref()),
            json_opt_str(self.category.as_deref()),
            json_opt_str(self.app_name.as_deref()),
            json_opt_str(self.summary.as_deref()),
        )
    }

    fn from_json(v: &JsonValue) -> Option<Self> {
        Some(Self {
            id: v.get("id")?.as_str()?.to_string(),
            kind: v.get("kind")?.as_str()?.to_string(),
            mode: v.get("mode")?.as_str()?.to_string(),
            path: v.get("path")?.as_str()?.to_string(),
            created_at_epoch: v.get("created_at_epoch")?.as_u64()?,
            size_bytes: v.get("size_bytes")?.as_u64()?,
            duration_secs: v.get("duration_secs").and_then(JsonValue::as_u64),
            display_title: opt_non_empty_str(v.get("display_title")),
            content_date: opt_non_empty_str(v.get("content_date")),
            category: opt_non_empty_str(v.get("category")),
            app_name: opt_non_empty_str(v.get("app_name")),
            summary: opt_non_empty_str(v.get("summary")),
        })
    }
}

fn opt_non_empty_str(v: Option<&JsonValue>) -> Option<String> {
    v.and_then(JsonValue::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

#[derive(Debug, Clone)]
pub struct StateStore {
    state_file: PathBuf,
    pub config: AppConfig,
    pub history: Vec<CaptureRecord>,
}

impl StateStore {
    pub fn load_default() -> Self {
        let home = user_home_dir();
        let state_file = default_state_file_path(&home);
        Self::load_from_path(state_file, &home)
    }

    pub fn load_from_path(state_file: PathBuf, home: &Path) -> Self {
        let mut store = Self {
            state_file,
            config: AppConfig::default_for_home(home),
            history: Vec::new(),
        };
        if let Ok(content) = fs::read_to_string(&store.state_file) {
            if let Ok(root) = parse_json(&content) {
                if let Some(cfg) = root.get("config") {
                    if let Some(s) = cfg.get("screenshot_dir").and_then(JsonValue::as_str) {
                        if !s.trim().is_empty() {
                            store.config.screenshot_dir = s.to_string();
                        }
                    }
                    if let Some(s) = cfg.get("recording_dir").and_then(JsonValue::as_str) {
                        if !s.trim().is_empty() {
                            store.config.recording_dir = s.to_string();
                        }
                    }
                    if let Some(b) = cfg.get("auto_copy_screenshot").and_then(JsonValue::as_bool) {
                        store.config.auto_copy_screenshot = b;
                    }
                    if let Some(b) = cfg.get("record_microphone").and_then(JsonValue::as_bool) {
                        store.config.record_microphone = b;
                    }
                    if let Some(b) = cfg.get("record_system_audio").and_then(JsonValue::as_bool) {
                        store.config.record_system_audio = b;
                    }
                    if let Some(b) = cfg.get("show_clicks_in_recording").and_then(JsonValue::as_bool) {
                        store.config.show_clicks_in_recording = b;
                    }
                    if let Some(b) = cfg.get("auto_analyze_capture").and_then(JsonValue::as_bool) {
                        store.config.auto_analyze_capture = b;
                    }
                    if let Some(b) = cfg.get("rename_analyzed_files").and_then(JsonValue::as_bool) {
                        store.config.rename_analyzed_files = b;
                    }
                    if let Some(s) = cfg.get("naming_style").and_then(JsonValue::as_str) {
                        let trimmed = s.trim();
                        if is_valid_naming_style(trimmed) {
                            store.config.naming_style = trimmed.to_string();
                        }
                    }
                }
                if let Some(items) = root.get("history").and_then(JsonValue::as_array) {
                    store.history = items
                        .iter()
                        .filter_map(CaptureRecord::from_json)
                        .take(MAX_HISTORY_ITEMS)
                        .collect();
                }
            }
        }
        store
    }

    pub fn push_record(&mut self, record: CaptureRecord) {
        self.history.insert(0, record);
        if self.history.len() > MAX_HISTORY_ITEMS {
            self.history.truncate(MAX_HISTORY_ITEMS);
        }
        let _ = self.save();
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_record_metadata(
        &mut self,
        old_path: &str,
        new_path: Option<&str>,
        size_bytes: Option<u64>,
        display_title: Option<String>,
        content_date: Option<String>,
        category: Option<String>,
        app_name: Option<String>,
        summary: Option<String>,
    ) -> Result<bool, String> {
        let Some(rec) = self.history.iter_mut().find(|r| r.path == old_path) else {
            return Ok(false);
        };
        if let Some(np) = new_path {
            if !np.is_empty() {
                rec.path = np.to_string();
            }
        }
        if let Some(sz) = size_bytes {
            rec.size_bytes = sz;
        }
        rec.display_title = display_title;
        rec.content_date = content_date;
        rec.category = category;
        rec.app_name = app_name;
        rec.summary = summary;
        self.save()?;
        Ok(true)
    }

    pub fn clear_history(&mut self) {
        self.history.clear();
        let _ = self.save();
    }

    pub fn save(&self) -> Result<(), String> {
        if let Some(parent) = self.state_file.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("创建配置目录失败: {e}"))?;
        }
        let history_json: Vec<String> = self.history.iter().map(CaptureRecord::to_json).collect();
        let payload = format!(
            "{{\"config\":{},\"history\":[{}]}}",
            self.config.to_json(),
            history_json.join(",")
        );
        let tmp_path = self.state_file.with_extension("json.tmp");
        fs::write(&tmp_path, payload.as_bytes()).map_err(|e| format!("写入临时状态失败: {e}"))?;
        atomic_replace_file(&tmp_path, &self.state_file)?;
        Ok(())
    }

    pub fn history_to_json(&self) -> String {
        let items: Vec<String> = self.history.iter().map(CaptureRecord::to_json).collect();
        format!("[{}]", items.join(","))
    }
}

#[cfg(target_os = "windows")]
fn default_state_file_path(home: &Path) -> PathBuf {
    let local_app_data = std::env::var_os("LOCALAPPDATA")
        .filter(|s| !s.is_empty())
        .map(PathBuf::from);
    default_state_file_for_windows(local_app_data.as_deref(), home)
}

#[cfg(not(target_os = "windows"))]
fn default_state_file_path(home: &Path) -> PathBuf {
    default_state_file_for_macos(home)
}

#[cfg(target_os = "windows")]
pub fn user_home_dir() -> PathBuf {
    if let Some(p) = std::env::var_os("USERPROFILE").filter(|s| !s.is_empty()) {
        return PathBuf::from(p);
    }
    if let (Some(drive), Some(path)) = (std::env::var_os("HOMEDRIVE"), std::env::var_os("HOMEPATH")) {
        let mut combined = PathBuf::from(drive);
        combined.push(path);
        return combined;
    }
    if let Some(p) = std::env::var_os("HOME").filter(|s| !s.is_empty()) {
        return PathBuf::from(p);
    }
    std::env::temp_dir()
}

#[cfg(not(target_os = "windows"))]
pub fn user_home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn expand_tilde(path: &str) -> String {
    if path == "~" {
        return user_home_dir().to_string_lossy().to_string();
    }
    if let Some(rest) = path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\")) {
        return user_home_dir().join(rest).to_string_lossy().to_string();
    }
    path.to_string()
}
