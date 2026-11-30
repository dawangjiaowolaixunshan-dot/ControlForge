use std::fs;
use std::path::{Path, PathBuf};

use crate::json::{json_opt_u64, json_str, parse_json, JsonValue};

const MAX_HISTORY_ITEMS: usize = 20;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppConfig {
    pub screenshot_dir: String,
    pub recording_dir: String,
    pub auto_copy_screenshot: bool,
    pub record_microphone: bool,
    pub record_system_audio: bool,
    pub show_clicks_in_recording: bool,
}

impl AppConfig {
    pub fn default_for_home(home: &Path) -> Self {
        Self {
            screenshot_dir: home
                .join("Pictures")
                .join("ControlForge")
                .to_string_lossy()
                .to_string(),
            recording_dir: home
                .join("Movies")
                .join("ControlForge")
                .to_string_lossy()
                .to_string(),
            auto_copy_screenshot: true,
            record_microphone: false,
            record_system_audio: false,
            show_clicks_in_recording: false,
        }
    }

    pub fn to_json(&self) -> String {
        format!(
            "{{\"screenshot_dir\":{},\"recording_dir\":{},\"auto_copy_screenshot\":{},\"record_microphone\":{},\"record_system_audio\":{},\"show_clicks_in_recording\":{}}}",
            json_str(&self.screenshot_dir),
            json_str(&self.recording_dir),
            self.auto_copy_screenshot,
            self.record_microphone,
            self.record_system_audio,
            self.show_clicks_in_recording,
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
}

impl CaptureRecord {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"id\":{},\"kind\":{},\"mode\":{},\"path\":{},\"created_at_epoch\":{},\"size_bytes\":{},\"duration_secs\":{}}}",
            json_str(&self.id),
            json_str(&self.kind),
            json_str(&self.mode),
            json_str(&self.path),
            self.created_at_epoch,
            self.size_bytes,
            json_opt_u64(self.duration_secs),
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
        let state_file = home
            .join("Library")
            .join("Application Support")
            .join("ControlForge")
            .join("state.json");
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
        fs::rename(&tmp_path, &self.state_file).map_err(|e| format!("替换状态文件失败: {e}"))?;
        Ok(())
    }

    pub fn history_to_json(&self) -> String {
        let items: Vec<String> = self.history.iter().map(CaptureRecord::to_json).collect();
        format!("[{}]", items.join(","))
    }
}

pub fn user_home_dir() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn expand_tilde(path: &str) -> String {
    if path == "~" {
        return user_home_dir().to_string_lossy().to_string();
    }
    if let Some(rest) = path.strip_prefix("~/") {
        return user_home_dir().join(rest).to_string_lossy().to_string();
    }
    path.to_string()
}
