use std::fs;
use std::path::{Path, PathBuf};

use crate::json::{json_opt_str, json_opt_u64, json_str, parse_json, JsonValue};
use crate::platform::atomic_replace_file;

const MAX_HISTORY_ITEMS: usize = 30;

pub fn is_valid_naming_style(style: &str) -> bool {
    matches!(style, "date_first" | "kind_first" | "content_date_first")
}

pub fn is_valid_recording_preset(preset: &str) -> bool {
    matches!(preset, "balanced" | "high" | "compact")
}

pub fn default_dirs_for_platform(home: &Path, is_windows: bool) -> (String, String) {
    let rec = if is_windows { "Videos" } else { "Movies" };
    (
        home.join("Pictures").join("ControlForge").to_string_lossy().into(),
        home.join(rec).join("ControlForge").to_string_lossy().into(),
    )
}

#[allow(dead_code)]
pub fn default_state_file_for_macos(home: &Path) -> PathBuf {
    home.join("Library").join("Application Support").join("ControlForge").join("state.json")
}

#[allow(dead_code)]
pub fn default_state_file_for_windows(local_app_data: Option<&Path>, home: &Path) -> PathBuf {
    local_app_data.unwrap_or(home).join("ControlForge").join("state.json")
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
    pub recording_preset: String,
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
            naming_style: "date_first".into(),
            recording_preset: "balanced".into(),
        }
    }
    pub fn to_json(&self) -> String {
        format!(
            "{{\"screenshot_dir\":{},\"recording_dir\":{},\"auto_copy_screenshot\":{},\"record_microphone\":{},\"record_system_audio\":{},\"show_clicks_in_recording\":{},\"auto_analyze_capture\":{},\"rename_analyzed_files\":{},\"naming_style\":{},\"recording_preset\":{}}}",
            json_str(&self.screenshot_dir), json_str(&self.recording_dir),
            self.auto_copy_screenshot, self.record_microphone, self.record_system_audio,
            self.show_clicks_in_recording, self.auto_analyze_capture, self.rename_analyzed_files,
            json_str(&self.naming_style), json_str(&self.recording_preset),
        )
    }
    pub fn apply_value(&mut self, val: &JsonValue, strict: bool, expand: bool) -> Result<(), String> {
        let dir_of = |k: &str| val.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty());
        if let Some(d) = dir_of("screenshot_dir") { self.screenshot_dir = if expand { expand_tilde(d) } else { d.into() }; }
        if let Some(d) = dir_of("recording_dir") { self.recording_dir = if expand { expand_tilde(d) } else { d.into() }; }
        for (k, slot) in [
            ("auto_copy_screenshot", &mut self.auto_copy_screenshot),
            ("record_microphone", &mut self.record_microphone),
            ("record_system_audio", &mut self.record_system_audio),
            ("show_clicks_in_recording", &mut self.show_clicks_in_recording),
            ("auto_analyze_capture", &mut self.auto_analyze_capture),
            ("rename_analyzed_files", &mut self.rename_analyzed_files),
        ] {
            if let Some(v) = val.get(k).and_then(JsonValue::as_bool) { *slot = v; }
        }
        if let Some(s) = dir_of("naming_style") {
            if is_valid_naming_style(s) { self.naming_style = s.into(); }
            else if strict { return Err(format!("不支持的命名风格 \"{s}\"，可选 date_first / kind_first / content_date_first")); }
        }
        if let Some(p) = dir_of("recording_preset") {
            if is_valid_recording_preset(p) { self.recording_preset = p.into(); }
            else if strict { return Err(format!("不支持的录屏预设 \"{p}\"，可选 balanced / high / compact")); }
        }
        Ok(())
    }
    pub fn apply_json_patch(&mut self, raw: &str) -> Result<(), String> {
        self.apply_value(&parse_json(raw)?, true, true)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureRecord {
    pub id: String,
    pub kind: String,
    pub mode: String,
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
            json_str(&self.id), json_str(&self.kind), json_str(&self.mode), json_str(&self.path),
            self.created_at_epoch, self.size_bytes, json_opt_u64(self.duration_secs),
            json_opt_str(self.display_title.as_deref()), json_opt_str(self.content_date.as_deref()),
            json_opt_str(self.category.as_deref()), json_opt_str(self.app_name.as_deref()),
            json_opt_str(self.summary.as_deref()),
        )
    }
    fn from_json(v: &JsonValue) -> Option<Self> {
        let opt = |k| v.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        Some(Self {
            id: v.get("id")?.as_str()?.into(), kind: v.get("kind")?.as_str()?.into(),
            mode: v.get("mode")?.as_str()?.into(), path: v.get("path")?.as_str()?.into(),
            created_at_epoch: v.get("created_at_epoch")?.as_u64()?, size_bytes: v.get("size_bytes")?.as_u64()?,
            duration_secs: v.get("duration_secs").and_then(JsonValue::as_u64),
            display_title: opt("display_title"), content_date: opt("content_date"),
            category: opt("category"), app_name: opt("app_name"), summary: opt("summary"),
        })
    }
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
        Self::load_from_path(default_state_file_path(&home), &home)
    }
    pub fn load_from_path(state_file: PathBuf, home: &Path) -> Self {
        let mut store = Self { state_file, config: AppConfig::default_for_home(home), history: Vec::new() };
        if let Ok(Ok(root)) = fs::read_to_string(&store.state_file).map(|c| parse_json(&c)) {
            if let Some(cfg) = root.get("config") { let _ = store.config.apply_value(cfg, false, false); }
            if let Some(items) = root.get("history").and_then(JsonValue::as_array) {
                store.history = items.iter().filter_map(CaptureRecord::from_json).take(MAX_HISTORY_ITEMS).collect();
            }
        }
        store
    }
    pub fn push_record(&mut self, record: CaptureRecord) {
        self.history.insert(0, record);
        self.history.truncate(MAX_HISTORY_ITEMS);
        let _ = self.save();
    }
    pub fn remove_record_by_path(&mut self, path: &str) -> bool {
        let before = self.history.len();
        self.history.retain(|r| r.path != path);
        let removed = self.history.len() != before;
        if removed { let _ = self.save(); }
        removed
    }
    #[allow(clippy::too_many_arguments)]
    pub fn update_record_metadata(
        &mut self, old_path: &str, new_path: Option<&str>, size_bytes: Option<u64>,
        display_title: Option<String>, content_date: Option<String>, category: Option<String>,
        app_name: Option<String>, summary: Option<String>,
    ) -> Result<bool, String> {
        let Some(rec) = self.history.iter_mut().find(|r| r.path == old_path) else { return Ok(false); };
        if let Some(np) = new_path.filter(|s| !s.is_empty()) { rec.path = np.into(); }
        if let Some(sz) = size_bytes { rec.size_bytes = sz; }
        rec.display_title = display_title; rec.content_date = content_date;
        rec.category = category; rec.app_name = app_name; rec.summary = summary;
        self.save()?;
        Ok(true)
    }
    pub fn clear_history(&mut self) { self.history.clear(); let _ = self.save(); }
    pub fn save(&self) -> Result<(), String> {
        if let Some(parent) = self.state_file.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("创建配置目录失败: {e}"))?;
        }
        let payload = format!("{{\"config\":{},\"history\":{}}}", self.config.to_json(), self.history_to_json());
        let tmp = self.state_file.with_extension("json.tmp");
        fs::write(&tmp, payload.as_bytes()).map_err(|e| format!("写入临时状态失败: {e}"))?;
        atomic_replace_file(&tmp, &self.state_file)
    }
    pub fn history_to_json(&self) -> String {
        format!("[{}]", self.history.iter().map(CaptureRecord::to_json).collect::<Vec<_>>().join(","))
    }
}

#[cfg(target_os = "windows")]
fn default_state_file_path(home: &Path) -> PathBuf {
    let local = std::env::var_os("LOCALAPPDATA").filter(|s| !s.is_empty()).map(PathBuf::from);
    default_state_file_for_windows(local.as_deref(), home)
}
#[cfg(not(target_os = "windows"))]
fn default_state_file_path(home: &Path) -> PathBuf { default_state_file_for_macos(home) }

#[cfg(target_os = "windows")]
pub fn user_home_dir() -> PathBuf {
    std::env::var_os("USERPROFILE").filter(|s| !s.is_empty()).map(PathBuf::from)
        .or_else(|| match (std::env::var_os("HOMEDRIVE"), std::env::var_os("HOMEPATH")) {
            (Some(d), Some(p)) => { let mut b = PathBuf::from(d); b.push(p); Some(b) }
            _ => None,
        })
        .or_else(|| std::env::var_os("HOME").filter(|s| !s.is_empty()).map(PathBuf::from))
        .unwrap_or_else(std::env::temp_dir)
}
#[cfg(not(target_os = "windows"))]
pub fn user_home_dir() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn expand_tilde(path: &str) -> String {
    if path == "~" { return user_home_dir().to_string_lossy().into(); }
    path.strip_prefix("~/").or_else(|| path.strip_prefix("~\\"))
        .map(|rest| user_home_dir().join(rest).to_string_lossy().into())
        .unwrap_or_else(|| path.into())
}
