use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use crate::json::{json_opt_str, json_opt_u32, json_opt_u64, json_str, parse_json, JsonValue};
use crate::platform::{atomic_replace_file, epoch_to_local_datetime};

const MAX_HISTORY_ITEMS: usize = 30;
pub const MAX_FULL_HISTORY_ITEMS: usize = 5000;
const HISTORY_INDEX_COMPACT_LINES: usize = 5500;

fn json_opt_i64(input: Option<i64>) -> String {
    input.map(|v| v.to_string()).unwrap_or_else(|| "null".into())
}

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
    pub ocr_text: Option<String>,
    pub amount_cents: Option<i64>,
    pub invoice_no: Option<String>,
    pub sensitive_count: Option<u32>,
    pub storyboard_path: Option<String>,
    pub keyframe_timeline: Option<String>,
}

impl CaptureRecord {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"id\":{},\"kind\":{},\"mode\":{},\"path\":{},\"created_at_epoch\":{},\"size_bytes\":{},\"duration_secs\":{},\"display_title\":{},\"content_date\":{},\"category\":{},\"app_name\":{},\"summary\":{},\"ocr_text\":{},\"amount_cents\":{},\"invoice_no\":{},\"sensitive_count\":{},\"storyboard_path\":{},\"keyframe_timeline\":{}}}",
            json_str(&self.id), json_str(&self.kind), json_str(&self.mode), json_str(&self.path),
            self.created_at_epoch, self.size_bytes, json_opt_u64(self.duration_secs),
            json_opt_str(self.display_title.as_deref()), json_opt_str(self.content_date.as_deref()),
            json_opt_str(self.category.as_deref()), json_opt_str(self.app_name.as_deref()),
            json_opt_str(self.summary.as_deref()), json_opt_str(self.ocr_text.as_deref()),
            json_opt_i64(self.amount_cents), json_opt_str(self.invoice_no.as_deref()),
            json_opt_u32(self.sensitive_count), json_opt_str(self.storyboard_path.as_deref()),
            json_opt_str(self.keyframe_timeline.as_deref()),
        )
    }
    pub fn from_json(v: &JsonValue) -> Option<Self> {
        let opt = |k| v.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        Some(Self {
            id: v.get("id")?.as_str()?.into(), kind: v.get("kind")?.as_str()?.into(),
            mode: v.get("mode")?.as_str()?.into(), path: v.get("path")?.as_str()?.into(),
            created_at_epoch: v.get("created_at_epoch")?.as_u64()?, size_bytes: v.get("size_bytes")?.as_u64()?,
            duration_secs: v.get("duration_secs").and_then(JsonValue::as_u64),
            display_title: opt("display_title"), content_date: opt("content_date"),
            category: opt("category"), app_name: opt("app_name"), summary: opt("summary"),
            ocr_text: opt("ocr_text"),
            amount_cents: v.get("amount_cents").and_then(JsonValue::as_i64),
            invoice_no: opt("invoice_no"),
            sensitive_count: v.get("sensitive_count").and_then(JsonValue::as_u64).map(|n| n as u32),
            storyboard_path: opt("storyboard_path"),
            keyframe_timeline: opt("keyframe_timeline"),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BasketItem {
    pub id: String,
    pub source_path: String,
    pub kind: String,
    pub note: String,
    pub duration_secs: Option<u64>,
    pub display_title: Option<String>,
    pub category: Option<String>,
    pub content_date: Option<String>,
    pub captured_at: Option<String>,
    pub app_name: Option<String>,
    pub summary: Option<String>,
    pub ocr_text: Option<String>,
    pub redacted_path: Option<String>,
    pub storyboard_path: Option<String>,
    pub keyframe_timeline: Option<String>,
}

impl BasketItem {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"id\":{},\"source_path\":{},\"kind\":{},\"note\":{},\"duration_secs\":{},\"display_title\":{},\"category\":{},\"content_date\":{},\"captured_at\":{},\"app_name\":{},\"summary\":{},\"ocr_text\":{},\"redacted_path\":{},\"storyboard_path\":{},\"keyframe_timeline\":{}}}",
            json_str(&self.id), json_str(&self.source_path), json_str(&self.kind), json_str(&self.note),
            json_opt_u64(self.duration_secs), json_opt_str(self.display_title.as_deref()),
            json_opt_str(self.category.as_deref()), json_opt_str(self.content_date.as_deref()),
            json_opt_str(self.captured_at.as_deref()), json_opt_str(self.app_name.as_deref()),
            json_opt_str(self.summary.as_deref()), json_opt_str(self.ocr_text.as_deref()),
            json_opt_str(self.redacted_path.as_deref()), json_opt_str(self.storyboard_path.as_deref()),
            json_opt_str(self.keyframe_timeline.as_deref()),
        )
    }
    pub fn from_json(v: &JsonValue, fallback_idx: usize) -> Option<Self> {
        let opt = |k| v.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        let source_path = opt("source_path")?;
        let id = opt("id").unwrap_or_else(|| format!("basket-{fallback_idx}"));
        let kind = opt("kind").unwrap_or_else(|| "screenshot".into());
        let note = v.get("note").and_then(JsonValue::as_str).unwrap_or("").to_string();
        Some(Self {
            id, source_path, kind, note,
            duration_secs: v.get("duration_secs").and_then(JsonValue::as_u64),
            display_title: opt("display_title"), category: opt("category"),
            content_date: opt("content_date"), captured_at: opt("captured_at"),
            app_name: opt("app_name"), summary: opt("summary"),
            ocr_text: opt("ocr_text"), redacted_path: opt("redacted_path"),
            storyboard_path: opt("storyboard_path"), keyframe_timeline: opt("keyframe_timeline"),
        })
    }
}

pub fn is_invoice_record(
    category: Option<&str>,
    invoice_no: Option<&str>,
    amount_cents: Option<i64>,
) -> bool {
    matches!(category.map(str::trim), Some("发票" | "付款" | "账单" | "订单"))
        || invoice_no.is_some_and(|s| !s.trim().is_empty())
        || amount_cents.is_some()
}

pub fn invoice_dedup_key(
    invoice_no: Option<&str>,
    content_date: Option<&str>,
    display_title: Option<&str>,
    summary: Option<&str>,
    amount_cents: Option<i64>,
) -> Option<String> {
    if let Some(no) = invoice_no.map(str::trim).filter(|s| !s.is_empty()) {
        return Some(format!("no:{no}"));
    }
    let cents = amount_cents?;
    let date = content_date.map(str::trim).filter(|s| !s.is_empty())?;
    let clean_title = |s: &str| -> String {
        s.chars()
            .filter(|ch| ch.is_alphanumeric())
            .flat_map(|ch| ch.to_lowercase())
            .take(24)
            .collect()
    };
    let title_key = display_title
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(clean_title)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            summary
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(clean_title)
                .filter(|s| !s.is_empty())
        })?;
    Some(format!("da:{date}:{title_key}:{cents}"))
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct FileSig {
    mtime: Option<SystemTime>,
    len: u64,
}

#[derive(Debug, Clone)]
pub struct StateStore {
    state_file: PathBuf,
    index_lines: usize,
    state_sig: Option<FileSig>,
    index_sig: Option<FileSig>,
    index_read_offset: u64,
    pub config: AppConfig,
    pub history: Vec<CaptureRecord>,
    pub full_history: Vec<CaptureRecord>,
    pub basket: Vec<BasketItem>,
}

impl StateStore {
    pub fn load_default() -> Self {
        let home = user_home_dir();
        Self::load_from_path(default_state_file_path(&home), &home)
    }

    fn history_index_path(&self) -> PathBuf {
        self.state_file.with_file_name("history_index.jsonl")
    }

    fn read_file_sig(path: &Path) -> Option<FileSig> {
        fs::metadata(path).ok().map(|m| FileSig {
            mtime: m.modified().ok(),
            len: m.len(),
        })
    }

    fn read_file_with_sig(path: &Path) -> Option<(Vec<u8>, FileSig)> {
        let mut f = File::open(path).ok()?;
        let mtime = f.metadata().ok().and_then(|m| m.modified().ok());
        let mut buf = Vec::new();
        f.read_to_end(&mut buf).ok()?;
        let len = buf.len() as u64;
        Some((buf, FileSig { mtime, len }))
    }

    fn upsert_full_history(full: &mut Vec<CaptureRecord>, rec: CaptureRecord) {
        full.retain(|r| r.id != rec.id && r.path != rec.path);
        full.insert(0, rec);
    }

    fn parse_index_bytes(bytes: &[u8], full: &mut Vec<CaptureRecord>) -> (usize, bool) {
        let content = String::from_utf8_lossy(bytes);
        let mut lines_count = 0usize;
        let mut all_valid = true;
        for line in content.lines() {
            let t = line.trim();
            if t.is_empty() { continue; }
            lines_count += 1;
            match parse_json(t).ok().and_then(|val| CaptureRecord::from_json(&val)) {
                Some(rec) => Self::upsert_full_history(full, rec),
                None => all_valid = false,
            }
        }
        (lines_count, all_valid)
    }

    fn apply_state_bytes(&mut self, bytes: &[u8]) {
        let content = String::from_utf8_lossy(bytes);
        if let Ok(root) = parse_json(&content) {
            if let Some(cfg) = root.get("config") {
                let _ = self.config.apply_value(cfg, false, false);
            }
            if let Some(items) = root.get("history").and_then(JsonValue::as_array) {
                self.history = items.iter().filter_map(CaptureRecord::from_json).take(MAX_HISTORY_ITEMS).collect();
            }
            if let Some(b_items) = root.get("basket").and_then(JsonValue::as_array) {
                self.basket = b_items.iter().enumerate().filter_map(|(i, v)| BasketItem::from_json(v, i + 1)).collect();
            }
        }
    }

    fn sync_history_into_full_history(&mut self) {
        for rec in self.history.iter().rev() {
            let exists = self.full_history.iter().any(|f| f.id == rec.id || f.path == rec.path);
            if !exists {
                Self::upsert_full_history(&mut self.full_history, rec.clone());
            }
        }
    }

    fn managed_redacted_candidate(&self, rec_path: &str) -> Option<PathBuf> {
        let base_dir = self.state_file.parent()?;
        let stem = Path::new(rec_path).file_stem()?.to_str()?.trim();
        if stem.is_empty() { return None; }
        Some(base_dir.join("redacted").join(format!("{stem}_已脱敏.png")))
    }

    fn collect_referenced_managed_paths(&self) -> BTreeSet<PathBuf> {
        let mut refs = BTreeSet::new();
        let mut insert_path = |p: &Path| {
            refs.insert(p.to_path_buf());
            if let Ok(c) = fs::canonicalize(p) {
                refs.insert(c);
            }
        };
        for r in &self.full_history {
            if let Some(ref sb) = r.storyboard_path {
                insert_path(Path::new(sb));
            }
            if let Some(red) = self.managed_redacted_candidate(&r.path) {
                insert_path(&red);
            }
        }
        for b in &self.basket {
            if let Some(ref sb) = b.storyboard_path {
                insert_path(Path::new(sb));
            }
            if let Some(ref red) = b.redacted_path {
                insert_path(Path::new(red));
            }
            if let Some(red) = self.managed_redacted_candidate(&b.source_path) {
                insert_path(&red);
            }
        }
        refs
    }

    fn remove_managed_file_if_unreferenced(
        &self,
        candidate: &Path,
        managed_subdir: &str,
        referenced: &BTreeSet<PathBuf>,
    ) {
        let Some(base_dir) = self.state_file.parent() else { return; };
        let managed_dir = base_dir.join(managed_subdir);
        let Ok(canon_dir) = fs::canonicalize(&managed_dir) else { return; };
        let Ok(meta) = fs::symlink_metadata(candidate) else { return; };
        if !meta.file_type().is_file() {
            return;
        }
        let Ok(canon_file) = fs::canonicalize(candidate) else { return; };
        if !canon_file.starts_with(&canon_dir) || canon_file == canon_dir {
            return;
        }
        if referenced.contains(candidate) || referenced.contains(&canon_file) {
            return;
        }
        let _ = fs::remove_file(&canon_file);
    }

    fn cleanup_managed_derivatives(&self, evicted: &[CaptureRecord]) {
        if evicted.is_empty() { return; }
        let referenced = self.collect_referenced_managed_paths();
        for rec in evicted {
            if let Some(ref sb) = rec.storyboard_path {
                self.remove_managed_file_if_unreferenced(Path::new(sb), "storyboards", &referenced);
            }
            if let Some(red) = self.managed_redacted_candidate(&rec.path) {
                self.remove_managed_file_if_unreferenced(&red, "redacted", &referenced);
            }
        }
    }

    pub fn load_from_path(state_file: PathBuf, home: &Path) -> Self {
        let mut store = Self {
            state_file, index_lines: 0,
            state_sig: None, index_sig: None, index_read_offset: 0,
            config: AppConfig::default_for_home(home),
            history: Vec::new(), full_history: Vec::new(), basket: Vec::new(),
        };

        let idx_path = store.history_index_path();
        if let Some((bytes, sig)) = Self::read_file_with_sig(&idx_path) {
            store.index_lines = Self::parse_index_bytes(&bytes, &mut store.full_history).0;
            store.index_read_offset = sig.len;
            store.index_sig = Some(sig);
        }

        if let Some((bytes, sig)) = Self::read_file_with_sig(&store.state_file) {
            store.apply_state_bytes(&bytes);
            store.state_sig = Some(sig);
            store.sync_history_into_full_history();
        }

        store.full_history.sort_by(|a, b| b.created_at_epoch.cmp(&a.created_at_epoch));
        if store.full_history.len() > MAX_FULL_HISTORY_ITEMS {
            let evicted: Vec<CaptureRecord> = store.full_history.drain(MAX_FULL_HISTORY_ITEMS..).collect();
            store.cleanup_managed_derivatives(&evicted);
        }
        store
    }

    pub fn sync_from_disk_if_changed(&mut self) {
        let cur_state_sig = Self::read_file_sig(&self.state_file);
        let state_changed = cur_state_sig != self.state_sig;
        if state_changed {
            if cur_state_sig.is_some() {
                if let Some((bytes, sig)) = Self::read_file_with_sig(&self.state_file) {
                    self.apply_state_bytes(&bytes);
                    self.state_sig = Some(sig);
                }
            } else {
                self.state_sig = None;
            }
        }

        let idx_path = self.history_index_path();
        let cur_idx_sig = Self::read_file_sig(&idx_path);
        let mut index_reloaded_full = false;
        let mut index_updated = false;

        match cur_idx_sig {
            None => {
                if self.index_sig.is_some() || self.index_read_offset > 0 || state_changed {
                    self.full_history.clear();
                    self.index_lines = 0;
                    self.index_read_offset = 0;
                    self.index_sig = None;
                    index_reloaded_full = true;
                }
            }
            Some(cur_sig) => {
                let mut need_full_reload = false;
                if cur_sig.len > self.index_read_offset {
                    if let Ok(mut f) = File::open(&idx_path) {
                        let mtime = f.metadata().ok().and_then(|m| m.modified().ok()).or(cur_sig.mtime);
                        let probe_start = self.index_read_offset.saturating_sub(1);
                        if f.seek(SeekFrom::Start(probe_start)).is_ok() {
                            let mut buf = Vec::new();
                            if f.read_to_end(&mut buf).is_ok() {
                                let boundary_ok = self.index_read_offset == 0 || buf.first() == Some(&b'\n');
                                let tail = if self.index_read_offset > 0 && !buf.is_empty() { &buf[1..] } else { &buf[..] };
                                if boundary_ok {
                                    let (added, all_valid) = Self::parse_index_bytes(tail, &mut self.full_history);
                                    if all_valid {
                                        self.index_lines += added;
                                        self.index_read_offset = probe_start + buf.len() as u64;
                                        self.index_sig = Some(FileSig { mtime, len: self.index_read_offset });
                                        index_updated = true;
                                    } else {
                                        need_full_reload = true;
                                    }
                                } else {
                                    need_full_reload = true;
                                }
                            }
                        }
                    }
                } else {
                    let shrank = cur_sig.len < self.index_read_offset;
                    let mtime_changed = self.index_sig.as_ref().is_some_and(|p| p.mtime != cur_sig.mtime);
                    if shrank || mtime_changed {
                        need_full_reload = true;
                    } else if self.index_sig.is_none() {
                        self.index_sig = Some(cur_sig);
                    }
                }

                if need_full_reload {
                    if let Some((bytes, sig)) = Self::read_file_with_sig(&idx_path) {
                        self.full_history.clear();
                        self.index_lines = Self::parse_index_bytes(&bytes, &mut self.full_history).0;
                        self.index_read_offset = sig.len;
                        self.index_sig = Some(sig);
                        index_reloaded_full = true;
                    }
                }
            }
        }

        if state_changed || index_reloaded_full || index_updated {
            if state_changed || index_reloaded_full {
                self.sync_history_into_full_history();
            }
            self.full_history.sort_by(|a, b| b.created_at_epoch.cmp(&a.created_at_epoch));
            self.full_history.truncate(MAX_FULL_HISTORY_ITEMS);
        }
    }

    fn append_index_record(&mut self, rec: &CaptureRecord) -> Result<(), String> {
        let idx_path = self.history_index_path();
        if let Some(parent) = idx_path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("创建索引目录失败: {e}"))?;
        }
        let mut f = OpenOptions::new().create(true).append(true).open(&idx_path)
            .map_err(|e| format!("打开历史索引失败: {e}"))?;
        writeln!(f, "{}", rec.to_json()).map_err(|e| format!("追加历史索引失败: {e}"))?;
        drop(f);
        self.index_lines += 1;
        if self.index_lines > HISTORY_INDEX_COMPACT_LINES {
            self.compact_index()?;
        } else {
            let sig = Self::read_file_sig(&idx_path);
            if let Some(ref s) = sig {
                self.index_read_offset = s.len;
            }
            self.index_sig = sig;
        }
        Ok(())
    }

    fn compact_index(&mut self) -> Result<(), String> {
        let idx_path = self.history_index_path();
        if let Some(parent) = idx_path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("创建索引目录失败: {e}"))?;
        }
        // 按从旧到新顺序写盘，保证追加顺序与加载覆盖语义一致
        let mut buf = String::new();
        for rec in self.full_history.iter().rev() {
            buf.push_str(&rec.to_json());
            buf.push('\n');
        }
        let tmp = idx_path.with_extension("jsonl.tmp");
        fs::write(&tmp, buf.as_bytes()).map_err(|e| format!("写入临时索引失败: {e}"))?;
        atomic_replace_file(&tmp, &idx_path)?;
        self.index_lines = self.full_history.len();
        let sig = Self::read_file_sig(&idx_path);
        self.index_read_offset = sig.as_ref().map(|s| s.len).unwrap_or(buf.len() as u64);
        self.index_sig = sig;
        Ok(())
    }

    pub fn push_record(&mut self, record: CaptureRecord) {
        self.history.retain(|r| r.id != record.id && r.path != record.path);
        self.history.insert(0, record.clone());
        self.history.truncate(MAX_HISTORY_ITEMS);
        Self::upsert_full_history(&mut self.full_history, record.clone());
        self.full_history.sort_by(|a, b| b.created_at_epoch.cmp(&a.created_at_epoch));
        if self.full_history.len() > MAX_FULL_HISTORY_ITEMS {
            let evicted: Vec<CaptureRecord> = self.full_history.drain(MAX_FULL_HISTORY_ITEMS..).collect();
            self.cleanup_managed_derivatives(&evicted);
        }
        let _ = self.save();
        let _ = self.append_index_record(&record);
    }

    pub fn remove_record_by_path(&mut self, path: &str) -> bool {
        let mut evicted: Vec<CaptureRecord> = self
            .full_history
            .iter()
            .filter(|r| r.path == path)
            .cloned()
            .collect();
        for r in &self.history {
            if r.path == path && !evicted.iter().any(|e| e.id == r.id && e.path == r.path) {
                evicted.push(r.clone());
            }
        }
        let before_h = self.history.len();
        let before_f = self.full_history.len();
        self.history.retain(|r| r.path != path);
        self.full_history.retain(|r| r.path != path);
        let removed = self.history.len() != before_h || self.full_history.len() != before_f;
        if removed {
            self.cleanup_managed_derivatives(&evicted);
            let _ = self.save();
            let _ = self.compact_index();
        }
        removed
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_record_metadata(
        &mut self, old_path: &str, new_path: Option<&str>, size_bytes: Option<u64>,
        display_title: Option<String>, content_date: Option<String>, category: Option<String>,
        app_name: Option<String>, summary: Option<String>,
    ) -> Result<bool, String> {
        self.update_record_metadata_ext(
            old_path, new_path, size_bytes, display_title, content_date, category, app_name, summary,
            None, None, None, None, None, None, false,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_record_metadata_ext(
        &mut self, old_path: &str, new_path: Option<&str>, size_bytes: Option<u64>,
        display_title: Option<String>, content_date: Option<String>, category: Option<String>,
        app_name: Option<String>, summary: Option<String>,
        ocr_text: Option<String>, amount_cents: Option<i64>, invoice_no: Option<String>,
        sensitive_count: Option<u32>, storyboard_path: Option<String>, keyframe_timeline: Option<String>,
        preserve_unset_basic: bool,
    ) -> Result<bool, String> {
        let apply = |rec: &mut CaptureRecord| {
            if let Some(np) = new_path.filter(|s| !s.is_empty()) { rec.path = np.into(); }
            if let Some(sz) = size_bytes { rec.size_bytes = sz; }
            if !preserve_unset_basic || display_title.is_some() { rec.display_title = display_title.clone(); }
            if !preserve_unset_basic || content_date.is_some() { rec.content_date = content_date.clone(); }
            if !preserve_unset_basic || category.is_some() { rec.category = category.clone(); }
            if !preserve_unset_basic || app_name.is_some() { rec.app_name = app_name.clone(); }
            if !preserve_unset_basic || summary.is_some() { rec.summary = summary.clone(); }
            if ocr_text.is_some() { rec.ocr_text = ocr_text.clone(); }
            if amount_cents.is_some() { rec.amount_cents = amount_cents; }
            if invoice_no.is_some() { rec.invoice_no = invoice_no.clone(); }
            if sensitive_count.is_some() { rec.sensitive_count = sensitive_count; }
            if storyboard_path.is_some() { rec.storyboard_path = storyboard_path.clone(); }
            if keyframe_timeline.is_some() { rec.keyframe_timeline = keyframe_timeline.clone(); }
        };

        let mut updated_rec: Option<CaptureRecord> = None;
        if let Some(rec) = self.history.iter_mut().find(|r| r.path == old_path) {
            apply(rec);
            updated_rec = Some(rec.clone());
        }
        if let Some(rec) = self.full_history.iter_mut().find(|r| r.path == old_path) {
            apply(rec);
            if updated_rec.is_none() { updated_rec = Some(rec.clone()); }
        }
        let Some(rec) = updated_rec else { return Ok(false); };
        self.save()?;
        let _ = self.append_index_record(&rec);
        Ok(true)
    }

    pub fn clear_history(&mut self) {
        let mut evicted: Vec<CaptureRecord> = std::mem::take(&mut self.full_history);
        for r in self.history.drain(..) {
            if !evicted.iter().any(|e| e.id == r.id && e.path == r.path) {
                evicted.push(r);
            }
        }
        self.cleanup_managed_derivatives(&evicted);
        let _ = self.save();
        let _ = self.compact_index();
    }

    pub fn replace_basket_from_json(&mut self, basket_json: &str) -> Result<(), String> {
        let root = parse_json(basket_json)?;
        let arr = if let Some(a) = root.as_array() {
            a
        } else if let Some(a) = root.get("items").and_then(JsonValue::as_array) {
            a
        } else if let Some(a) = root.get("basket").and_then(JsonValue::as_array) {
            a
        } else {
            return Err("素材篮 JSON 格式无效：需要数组或包含 items/basket 数组".into());
        };
        self.basket = arr.iter().enumerate().filter_map(|(i, v)| BasketItem::from_json(v, i + 1)).collect();
        self.save()
    }

    pub fn save(&mut self) -> Result<(), String> {
        if let Some(parent) = self.state_file.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("创建配置目录失败: {e}"))?;
        }
        let payload = format!(
            "{{\"config\":{},\"history\":{},\"basket\":{}}}",
            self.config.to_json(), self.history_to_json(), self.basket_to_json()
        );
        let tmp = self.state_file.with_extension("json.tmp");
        fs::write(&tmp, payload.as_bytes()).map_err(|e| format!("写入临时状态失败: {e}"))?;
        atomic_replace_file(&tmp, &self.state_file)?;
        self.state_sig = Self::read_file_sig(&self.state_file);
        Ok(())
    }

    pub fn history_to_json(&self) -> String {
        format!("[{}]", self.history.iter().map(CaptureRecord::to_json).collect::<Vec<_>>().join(","))
    }

    pub fn basket_to_json(&self) -> String {
        format!("[{}]", self.basket.iter().map(BasketItem::to_json).collect::<Vec<_>>().join(","))
    }

    pub fn search_history(
        &self,
        query: &str,
        category: Option<&str>,
        month: Option<&str>,
        kind: Option<&str>,
        limit: usize,
    ) -> String {
        let tokens: Vec<String> = query
            .split_whitespace()
            .map(|t| t.trim().to_lowercase())
            .filter(|t| !t.is_empty())
            .collect();
        let cat_filter = category.map(str::trim).filter(|s| !s.is_empty());
        let month_filter = month.map(str::trim).filter(|s| !s.is_empty());
        let kind_filter = kind.map(str::trim).filter(|s| !s.is_empty());
        let eff_limit = if limit == 0 { 60 } else { limit.min(MAX_FULL_HISTORY_ITEMS) };

        let matched: Vec<&CaptureRecord> = self.full_history.iter().filter(|rec| {
            if let Some(c) = cat_filter {
                if rec.category.as_deref() != Some(c) { return false; }
            }
            if let Some(k) = kind_filter {
                if rec.kind != k { return false; }
            }
            if let Some(m) = month_filter {
                let date_hit = rec.content_date.as_deref().is_some_and(|cd| cd.starts_with(m));
                let epoch_hit = if rec.content_date.as_deref().is_none_or(|s| s.is_empty()) {
                    let dt = epoch_to_local_datetime(rec.created_at_epoch as i64, None);
                    format!("{:04}-{:02}", dt.year, dt.month) == m
                } else { false };
                if !date_hit && !epoch_hit { return false; }
            }
            if !tokens.is_empty() {
                let hay = format!(
                    "{} {} {} {} {} {} {} {}",
                    rec.display_title.as_deref().unwrap_or(""),
                    rec.summary.as_deref().unwrap_or(""),
                    rec.ocr_text.as_deref().unwrap_or(""),
                    rec.app_name.as_deref().unwrap_or(""),
                    rec.category.as_deref().unwrap_or(""),
                    rec.content_date.as_deref().unwrap_or(""),
                    rec.invoice_no.as_deref().unwrap_or(""),
                    rec.path,
                ).to_lowercase();
                if !tokens.iter().all(|tok| hay.contains(tok)) { return false; }
            }
            true
        }).collect();

        let mut invoice_count = 0usize;
        let mut total_amount_cents: i64 = 0;
        let mut duplicate_invoice_count = 0usize;
        let mut seen_invoices: BTreeSet<String> = BTreeSet::new();

        for rec in &matched {
            let is_inv = is_invoice_record(
                rec.category.as_deref(),
                rec.invoice_no.as_deref(),
                rec.amount_cents,
            );
            if is_inv {
                invoice_count += 1;
                let dedup_key = invoice_dedup_key(
                    rec.invoice_no.as_deref(),
                    rec.content_date.as_deref(),
                    rec.display_title.as_deref(),
                    rec.summary.as_deref(),
                    rec.amount_cents,
                );
                if let Some(key) = dedup_key {
                    if !seen_invoices.insert(key) {
                        duplicate_invoice_count += 1;
                        continue;
                    }
                }
                if let Some(cents) = rec.amount_cents {
                    total_amount_cents = total_amount_cents.saturating_add(cents);
                }
            }
        }

        let items_json: Vec<String> = matched.iter().take(eff_limit).map(|r| r.to_json()).collect();
        format!(
            "{{\"ok\":true,\"total_indexed\":{},\"matched_count\":{},\"invoice_count\":{},\"total_amount_cents\":{},\"duplicate_invoice_count\":{},\"items\":[{}]}}",
            self.full_history.len(),
            matched.len(),
            invoice_count,
            total_amount_cents,
            duplicate_invoice_count,
            items_json.join(","),
        )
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
