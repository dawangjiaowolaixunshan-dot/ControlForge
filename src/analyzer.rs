use std::collections::BTreeMap;
use std::path::Path;

use crate::config::is_valid_naming_style;
use crate::json::{json_f64, json_opt_str, json_str, parse_json, JsonValue};
use crate::platform::{
    datetime_to_epoch_secs, epoch_to_local_datetime, is_valid_calendar_date, now_epoch_secs,
    DateTimeParts,
};

const RENAME_CONFIDENCE_THRESHOLD: f64 = 0.35;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureContext {
    pub app_name: Option<String>,
    pub window_title: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureSourceKind {
    Screenshot,
    Recording,
    SysaudioRecording,
    VoiceAnnotated,
}

impl CaptureSourceKind {
    pub fn from_hints(
        original_filename: &str,
        source_kind_hint: Option<&str>,
        mode_hint: Option<&str>,
    ) -> Self {
        let ext = Path::new(original_filename)
            .extension()
            .and_then(|s| s.to_str())
            .map(str::to_ascii_lowercase)
            .unwrap_or_default();
        let is_video_ext = matches!(ext.as_str(), "mov" | "mp4" | "m4v");
        let mode_has_sysaudio = mode_hint
            .map(|m| m.to_ascii_lowercase().contains("sysaudio"))
            .unwrap_or(false);

        if let Some(hint) = source_kind_hint.map(str::trim).filter(|s| !s.is_empty()) {
            match hint {
                "sysaudio_recording" | "sysaudioRecording" => return Self::SysaudioRecording,
                "voice_annotated" | "voiceAnnotated" => return Self::VoiceAnnotated,
                "recording" => {
                    if mode_has_sysaudio || original_filename.starts_with("内录") {
                        return Self::SysaudioRecording;
                    }
                    return Self::Recording;
                }
                "screenshot" => {
                    if mode_hint == Some("voice_annotated") || original_filename.starts_with("口播")
                    {
                        return Self::VoiceAnnotated;
                    }
                    return Self::Screenshot;
                }
                _ => {}
            }
        }

        if is_video_ext {
            if mode_has_sysaudio || original_filename.starts_with("内录") {
                return Self::SysaudioRecording;
            }
            return Self::Recording;
        }
        if mode_hint == Some("voice_annotated") || original_filename.starts_with("口播") {
            return Self::VoiceAnnotated;
        }
        Self::Screenshot
    }

    pub fn default_category(self) -> &'static str {
        match self {
            Self::Screenshot | Self::VoiceAnnotated => "截屏",
            Self::Recording | Self::SysaudioRecording => "录屏",
        }
    }

    pub fn kind_prefix(self) -> &'static str {
        match self {
            Self::Screenshot => "截屏",
            Self::Recording => "录屏",
            Self::SysaudioRecording => "内录",
            Self::VoiceAnnotated => "口播",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureNamingStyle {
    DateFirst,
    KindFirst,
    ContentDateFirst,
}

impl CaptureNamingStyle {
    pub fn from_str_or_default(raw: Option<&str>) -> Self {
        match raw.map(str::trim) {
            Some("kind_first") => Self::KindFirst,
            Some("content_date_first") => Self::ContentDateFirst,
            _ => Self::DateFirst,
        }
    }
}

#[derive(Debug, Clone)]
pub struct OcrTextBlock {
    pub text: String,
    /// 归一化左下角原点坐标 (0.0..=1.0)
    pub x: f64,
    pub y: f64,
    #[allow(dead_code)]
    pub w: f64,
    pub h: f64,
    pub confidence: f64,
}

impl OcrTextBlock {
    pub fn min_x(&self) -> f64 {
        self.x
    }
    pub fn min_y(&self) -> f64 {
        self.y
    }
    pub fn max_y(&self) -> f64 {
        self.y + self.h
    }
    pub fn mid_y(&self) -> f64 {
        self.y + self.h * 0.5
    }
}

#[derive(Debug, Clone)]
pub struct BarcodeBox {
    pub w: f64,
    pub h: f64,
    pub confidence: f64,
}

#[derive(Debug, Clone)]
pub struct ImageStats {
    pub grayscale_stddev: Option<f64>,
}

#[derive(Debug, Clone)]
pub struct LogicalRow {
    pub text: String,
    pub mid_y: f64,
    pub max_height: f64,
    pub avg_confidence: f64,
}

#[derive(Debug, Clone)]
pub struct CaptureAnalysisResult {
    pub display_title: String,
    pub category: String,
    pub app_name: Option<String>,
    pub window_title: Option<String>,
    pub content_date: Option<String>,
    pub summary: String,
    pub confidence: f64,
    pub should_rename: bool,
    pub suggested_filename: String,
}

impl CaptureAnalysisResult {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"ok\":true,\"category\":{},\"display_title\":{},\"content_date\":{},\"app_name\":{},\"window_title\":{},\"summary\":{},\"confidence\":{},\"should_rename\":{},\"suggested_filename\":{}}}",
            json_str(&self.category),
            json_str(&self.display_title),
            json_opt_str(self.content_date.as_deref()),
            json_opt_str(self.app_name.as_deref()),
            json_opt_str(self.window_title.as_deref()),
            json_str(&self.summary),
            json_f64(self.confidence),
            self.should_rename,
            json_str(&self.suggested_filename),
        )
    }
}

// MARK: - 上下文清洗（对齐 CaptureContextCollector）

pub fn clean_app_name(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    let no_ext = trimmed
        .strip_suffix(".exe")
        .or_else(|| trimmed.strip_suffix(".EXE"))
        .unwrap_or(trimmed);
    let lower = no_ext.to_ascii_lowercase();
    let mapped = match lower.as_str() {
        "google chrome" | "chrome" => Some("Chrome"),
        "chromium" => Some("Chromium"),
        "visual studio code" | "code" | "code - insiders" => Some("VSCode"),
        "wechat" | "weixin" | "微信" => Some("微信"),
        "wecom" | "企业微信" | "wxwork" => Some("企微"),
        "dingtalk" | "钉钉" => Some("钉钉"),
        "feishu" | "lark" | "飞书" => Some("飞书"),
        "finder" | "访达" => Some("访达"),
        "explorer" => Some("资源管理器"),
        "messages" | "信息" => Some("信息"),
        "notes" | "备忘录" => Some("备忘录"),
        "preview" | "预览" => Some("预览"),
        "terminal" | "终端" => Some("终端"),
        "windows terminal" | "windowsterminal" | "wt" => Some("Windows Terminal"),
        "powershell" | "pwsh" => Some("PowerShell"),
        "microsoft edge" | "msedge" | "edge" => Some("Edge"),
        "wps office" | "wps" => Some("WPS"),
        "microsoft excel" | "excel" => Some("Excel"),
        "microsoft word" | "winword" | "word" => Some("Word"),
        "microsoft powerpoint" | "powerpnt" | "powerpoint" => Some("PowerPoint"),
        "system settings" | "system preferences" => Some("系统设置"),
        "activity monitor" | "taskmgr" => Some("活动监视器"),
        "mail" => Some("邮件"),
        "calendar" => Some("日历"),
        "reminders" => Some("提醒事项"),
        _ => None,
    };
    Some(mapped.unwrap_or(no_ext).to_string())
}

pub fn clean_window_title(
    raw: Option<&str>,
    raw_owner: Option<&str>,
    cleaned_app: Option<&str>,
) -> Option<String> {
    let mut title = raw?.trim().to_string();
    if title.is_empty() {
        return None;
    }

    // 清理未读数前缀与编辑状态标记
    loop {
        let trimmed = title.trim_start().to_string();
        let next = strip_unread_prefix(&trimmed);
        if next == title {
            break;
        }
        title = next;
    }

    let dirty_tokens = [
        "(未保存)",
        "（未保存）",
        "(Edited)",
        "[Edited]",
        " — 已编辑",
        " - Edited",
        " - 已修改",
    ];
    for tok in dirty_tokens {
        if title.contains(tok) {
            title = title.replace(tok, "");
        }
    }

    let title_suffixes = [
        " - Google Chrome",
        " — Google Chrome",
        " - Chromium",
        " — Safari",
        " - Safari",
        " - Visual Studio Code",
        " — Visual Studio Code",
        " - Cursor",
        " — Cursor",
        " - Microsoft Edge",
        " — Microsoft Edge",
        " - Arc",
        " — Arc",
        " - Firefox",
        " — Firefox",
        " — Mozilla Firefox",
        " - WPS Office",
        " — WPS Office",
        " — 访达",
        " - Finder",
        " - Xcode",
        " - Terminal",
        " - iTerm2",
        " - 微信",
        " - 企业微信",
        " - 钉钉",
        " - 飞书",
        " - Slack",
        " - Telegram",
        " - QQ",
        " - Notion",
        " - Obsidian",
        " - Preview",
        " - 预览",
    ];
    for suffix in title_suffixes {
        if let Some(prefix) = title.strip_suffix(suffix) {
            title = prefix.to_string();
            break;
        }
    }

    for candidate in [raw_owner, cleaned_app].into_iter().flatten() {
        for sep in [" - ", " — ", " | "] {
            let tail = format!("{sep}{candidate}");
            if let Some(prefix) = title.strip_suffix(&tail) {
                title = prefix.to_string();
            }
        }
    }

    let final_title = title.trim();
    if final_title.is_empty() {
        return None;
    }
    if let Some(app) = cleaned_app {
        if final_title.eq_ignore_ascii_case(app) {
            return None;
        }
    }
    if let Some(owner) = raw_owner {
        if final_title.eq_ignore_ascii_case(owner) {
            return None;
        }
    }
    Some(final_title.to_string())
}

fn strip_unread_prefix(s: &str) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.is_empty() {
        return String::new();
    }
    // "(12) " or "[12] "
    if (chars[0] == '(' || chars[0] == '[') && chars.len() >= 3 {
        let close = if chars[0] == '(' { ')' } else { ']' };
        let mut idx = 1;
        while idx < chars.len() && chars[idx].is_ascii_digit() {
            idx += 1;
        }
        if idx > 1 && idx < chars.len() && chars[idx] == close {
            let rest: String = chars[idx + 1..].iter().collect();
            return rest.trim_start().to_string();
        }
    }
    // "（12条未读）" or "（12未读）"
    if chars[0] == '（' {
        let mut idx = 1;
        while idx < chars.len() && chars[idx].is_ascii_digit() {
            idx += 1;
        }
        if idx > 1 {
            let tail: String = chars[idx..].iter().collect();
            if let Some(rest) = tail.strip_prefix("条未读）").or_else(|| tail.strip_prefix("未读）")) {
                return rest.trim_start().to_string();
            }
        }
    }
    // Bullet symbols: ● • ▪ ▫ ◆ ◇
    if matches!(chars[0], '●' | '•' | '▪' | '▫' | '◆' | '◇') {
        return chars[1..].iter().collect::<String>().trim_start().to_string();
    }
    // "[*] "
    if let Some(rest) = s.strip_prefix("[*]") {
        return rest.trim_start().to_string();
    }
    s.to_string()
}

// MARK: - 版面杂边过滤、行聚类与噪声黑名单

pub fn is_system_chrome_block(block: &OcrTextBlock) -> bool {
    if block.min_y() > 0.955 && block.h < 0.045 {
        return true;
    }
    if block.max_y() < 0.030 && block.h < 0.035 {
        return true;
    }
    false
}

pub fn build_logical_rows(blocks: &[OcrTextBlock]) -> Vec<LogicalRow> {
    let mut valid: Vec<OcrTextBlock> = blocks
        .iter()
        .filter(|b| !b.text.trim().is_empty())
        .cloned()
        .collect();
    if valid.is_empty() {
        return Vec::new();
    }

    // 严格全序：自顶向下（mid_y 降序），同 y 按 min_x 升序
    valid.sort_by(|a, b| {
        b.mid_y()
            .total_cmp(&a.mid_y())
            .then_with(|| a.min_x().total_cmp(&b.min_x()))
    });

    let mut groups: Vec<Vec<OcrTextBlock>> = Vec::new();
    for block in valid {
        let merged = if let Some(last_group) = groups.last_mut() {
            if let Some(anchor) = last_group.first() {
                let tol = 0.018_f64.max(anchor.h.max(block.h) * 0.55);
                if (anchor.mid_y() - block.mid_y()).abs() <= tol {
                    last_group.push(block.clone());
                    true
                } else {
                    false
                }
            } else {
                false
            }
        } else {
            false
        };
        if !merged {
            groups.push(vec![block]);
        }
    }

    let mut rows: Vec<LogicalRow> = groups
        .into_iter()
        .map(|mut group| {
            group.sort_by(|a, b| a.min_x().total_cmp(&b.min_x()));
            let merged_text = group
                .iter()
                .map(|b| b.text.trim())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join(" ");
            let count = group.len() as f64;
            let mid_y = group.iter().map(OcrTextBlock::mid_y).sum::<f64>() / count;
            let max_height = group.iter().map(|b| b.h).fold(0.0_f64, f64::max);
            let avg_confidence = group.iter().map(|b| b.confidence).sum::<f64>() / count;
            LogicalRow {
                text: merged_text,
                mid_y,
                max_height,
                avg_confidence,
            }
        })
        .collect();

    rows.sort_by(|a, b| b.mid_y.total_cmp(&a.mid_y));
    rows
}

const NOISE_WORD_BLACKLIST: &[&str] = &[
    "确定", "取消", "返回", "保存", "搜索", "登录", "注册", "更多", "编辑", "删除", "关闭", "设置",
    "首页", "全部", "分享", "复制", "下载", "刷新", "提交", "下一步", "上一步", "跳过", "完成",
    "打开", "新建", "同意", "拒绝", "帮助", "窗口", "前往", "显示", "文件", "ok", "cancel", "back",
    "save", "search", "login", "sign in", "register", "more", "edit", "delete", "close",
    "settings", "home", "all", "share", "copy", "download", "refresh", "submit", "next",
    "previous", "skip", "done", "open", "new", "agree", "reject", "help", "window", "go",
    "view", "file",
];

pub fn is_noise_line(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.chars().count() <= 1 {
        return true;
    }

    let lower = trimmed.to_lowercase();
    if NOISE_WORD_BLACKLIST.contains(&lower.as_str()) {
        return true;
    }
    if lower.starts_with("http://") || lower.starts_with("https://") || lower.starts_with("www.") {
        return true;
    }
    if is_battery_percent(&lower) || is_standalone_clock(&lower) {
        return true;
    }

    let has_semantic_char = trimmed
        .chars()
        .any(|c| c.is_alphabetic() || ('\u{4E00}'..='\u{9FFF}').contains(&c));
    !has_semantic_char
}

fn is_battery_percent(s: &str) -> bool {
    let Some(num) = s.strip_suffix('%') else {
        return false;
    };
    !num.is_empty() && num.len() <= 3 && num.chars().all(|c| c.is_ascii_digit())
}

fn is_standalone_clock(s: &str) -> bool {
    let parts: Vec<&str> = s.split(':').collect();
    if parts.len() != 2 && parts.len() != 3 {
        return false;
    }
    let h_ok = (1..=2).contains(&parts[0].len()) && parts[0].chars().all(|c| c.is_ascii_digit());
    let m_ok = parts[1].len() == 2 && parts[1].chars().all(|c| c.is_ascii_digit());
    let s_ok = parts.len() == 2 || (parts[2].len() == 2 && parts[2].chars().all(|c| c.is_ascii_digit()));
    h_ok && m_ok && s_ok
}

// MARK: - 双轨日期提取与文件名时间戳解析

pub fn extract_content_date(rows: &[LogicalRow], reference_epoch: u64, tz_offset_secs: Option<i32>) -> Option<String> {
    let ref_dt = epoch_to_local_datetime(reference_epoch as i64, tz_offset_secs);
    let now_dt = epoch_to_local_datetime(now_epoch_secs() as i64, tz_offset_secs);
    let ref_year = ref_dt.year;
    let max_year = now_dt.year.max(ref_year) + 10;

    let high_keywords: &[(&str, i32)] = &[
        ("开票日期", 85),
        ("发票日期", 85),
        ("付款时间", 80),
        ("交易时间", 80),
        ("支付时间", 80),
        ("下单时间", 80),
        ("成交时间", 78),
        ("发生时间", 75),
        ("会议时间", 70),
        ("签署日期", 70),
        ("截止日期", 65),
        ("截止时间", 65),
        ("截止", 60),
        ("发布于", 60),
        ("日期", 45),
        ("时间", 40),
    ];
    let time_relevant_keywords = [
        "付款时间",
        "交易时间",
        "支付时间",
        "下单时间",
        "成交时间",
        "发生时间",
        "会议时间",
    ];
    let penalty_keywords = [
        "成立于",
        "成立时间",
        "copyright",
        "版权",
        "©",
        "注册日期",
        "营业执照",
        "icp",
        "备案",
    ];

    let mut best_score = i32::MIN;
    let mut best_formatted: Option<String> = None;

    for (idx, row) in rows.iter().enumerate() {
        let line = &row.text;
        let lower = line.to_lowercase();
        let prev_text = if idx > 0 { rows[idx - 1].text.as_str() } else { "" };
        let lower_window = format!("{prev_text} {line}").to_lowercase();

        let mut context_bonus = 0;
        for (kw, weight) in high_keywords {
            if lower_window.contains(kw) {
                context_bonus = context_bonus.max(*weight);
            }
        }
        let wants_time = time_relevant_keywords
            .iter()
            .any(|tk| lower_window.contains(tk));
        let mut penalty = 0;
        for pk in penalty_keywords {
            if lower.contains(pk) {
                penalty += 120;
            }
        }

        let masked = mask_non_date_numbers(line);
        let chars: Vec<char> = masked.chars().collect();
        let mut occupied: Vec<(usize, usize)> = Vec::new();

        for (start, end, formatted) in scan_full_dates(&chars, max_year, wants_time) {
            occupied.push((start, end));
            let score = 30 + context_bonus - penalty;
            if score >= 20 && score > best_score {
                best_score = score;
                best_formatted = Some(formatted);
            }
        }

        for (start, end, formatted) in
            scan_month_day_dates(&chars, ref_year, max_year, &occupied, wants_time)
        {
            occupied.push((start, end));
            let score = 18 + context_bonus - penalty;
            if score >= 20 && score > best_score {
                best_score = score;
                best_formatted = Some(formatted);
            }
        }

        for (_start, _end, formatted) in scan_english_month_dates(&chars, max_year, &occupied) {
            let score = 20 + context_bonus - penalty;
            if score >= 20 && score > best_score {
                best_score = score;
                best_formatted = Some(formatted);
            }
        }
    }

    best_formatted
}

fn mask_non_date_numbers(input: &str) -> String {
    let mut chars: Vec<char> = input.chars().collect();
    let n = chars.len();
    let mut i = 0;

    while i < n {
        // 1. "版本 1.2.3" 或 "版本1.2.3"
        if i + 2 <= n && chars[i] == '版' && chars[i + 1] == '本' {
            let mut j = i + 2;
            while j < n && chars[j].is_whitespace() {
                j += 1;
            }
            if let Some(end) = match_dotted_version(&chars, j, 1, 3) {
                for c in &mut chars[i..end] {
                    *c = ' ';
                }
                i = end;
                continue;
            }
        }

        // 2. "v1.2.3" / "ver. 1.2.3" / "version 1.2.3"
        let prev_is_word = i > 0 && (chars[i - 1].is_ascii_alphanumeric() || chars[i - 1] == '_');
        if !prev_is_word && matches!(chars[i], 'v' | 'V') {
            if let Some(after_prefix) = match_v_prefix(&chars, i) {
                let mut j = after_prefix;
                if j < n && chars[j] == '.' {
                    j += 1;
                }
                while j < n && chars[j].is_whitespace() {
                    j += 1;
                }
                if let Some(end) = match_dotted_version(&chars, j, 1, 3) {
                    let next_word = end < n && (chars[end].is_ascii_alphanumeric() || chars[end] == '_');
                    if !next_word {
                        for c in &mut chars[i..end] {
                            *c = ' ';
                        }
                        i = end;
                        continue;
                    }
                }
            }
        }

        // 3. 分辨率：1920x1080 / 1920×1080 / 1920*1080
        let prev_is_digit = i > 0 && chars[i - 1].is_ascii_digit();
        if !prev_is_digit && chars[i].is_ascii_digit() {
            if let Some(end) = match_resolution(&chars, i) {
                for c in &mut chars[i..end] {
                    *c = ' ';
                }
                i = end;
                continue;
            }
            // 4. IPv4 地址：a.b.c.d
            let prev_dot_or_digit =
                i > 0 && (chars[i - 1].is_ascii_digit() || chars[i - 1] == '.');
            if !prev_dot_or_digit {
                if let Some(end) = match_ipv4(&chars, i) {
                    for c in &mut chars[i..end] {
                        *c = ' ';
                    }
                    i = end;
                    continue;
                }
            }
            // 5. 9 位及以上长数字串
            let mut end = i;
            while end < n && chars[end].is_ascii_digit() {
                end += 1;
            }
            if end - i >= 9 {
                for c in &mut chars[i..end] {
                    *c = ' ';
                }
                i = end;
                continue;
            }
            i = end;
            continue;
        }

        i += 1;
    }

    chars.into_iter().collect()
}

fn match_v_prefix(chars: &[char], start: usize) -> Option<usize> {
    let rest: String = chars[start..].iter().take(7).collect();
    let lower = rest.to_ascii_lowercase();
    if lower.starts_with("version") {
        Some(start + 7)
    } else if lower.starts_with("ver") {
        Some(start + 3)
    } else if lower.starts_with('v') {
        Some(start + 1)
    } else {
        None
    }
}

fn match_dotted_version(chars: &[char], start: usize, min_dots: usize, max_dots: usize) -> Option<usize> {
    let n = chars.len();
    let mut pos = start;
    let first_end = scan_digits(chars, pos)?;
    pos = first_end;
    let mut dots = 0;
    while pos < n && chars[pos] == '.' && dots < max_dots {
        let next_start = pos + 1;
        let Some(seg_end) = scan_digits(chars, next_start) else {
            break;
        };
        dots += 1;
        pos = seg_end;
    }
    if dots >= min_dots {
        Some(pos)
    } else {
        None
    }
}

fn match_resolution(chars: &[char], start: usize) -> Option<usize> {
    let n = chars.len();
    let d1_end = scan_digits(chars, start)?;
    let d1_len = d1_end - start;
    if !(3..=4).contains(&d1_len) {
        return None;
    }
    let mut pos = d1_end;
    while pos < n && chars[pos].is_whitespace() {
        pos += 1;
    }
    if pos >= n || !matches!(chars[pos], 'x' | 'X' | '×' | '*') {
        return None;
    }
    pos += 1;
    while pos < n && chars[pos].is_whitespace() {
        pos += 1;
    }
    let d2_end = scan_digits(chars, pos)?;
    let d2_len = d2_end - pos;
    if !(3..=4).contains(&d2_len) {
        return None;
    }
    if d2_end < n && chars[d2_end].is_ascii_digit() {
        return None;
    }
    Some(d2_end)
}

fn match_ipv4(chars: &[char], start: usize) -> Option<usize> {
    let n = chars.len();
    let mut pos = start;
    for seg_idx in 0..4 {
        let seg_end = scan_digits(chars, pos)?;
        let seg_len = seg_end - pos;
        if !(1..=3).contains(&seg_len) {
            return None;
        }
        let val: u32 = chars[pos..seg_end].iter().collect::<String>().parse().ok()?;
        if val > 255 {
            return None;
        }
        pos = seg_end;
        if seg_idx < 3 {
            if pos >= n || chars[pos] != '.' {
                return None;
            }
            pos += 1;
        }
    }
    if pos < n && (chars[pos].is_ascii_digit() || chars[pos] == '.') {
        return None;
    }
    Some(pos)
}

fn scan_digits(chars: &[char], start: usize) -> Option<usize> {
    let n = chars.len();
    let mut pos = start;
    while pos < n && chars[pos].is_ascii_digit() {
        pos += 1;
    }
    if pos > start {
        Some(pos)
    } else {
        None
    }
}

fn parse_u32_range(chars: &[char], start: usize, end: usize) -> Option<u32> {
    chars[start..end].iter().collect::<String>().parse::<u32>().ok()
}

fn scan_full_dates(chars: &[char], max_year: i32, wants_time: bool) -> Vec<(usize, usize, String)> {
    let n = chars.len();
    let mut out = Vec::new();
    let mut i = 0;

    while i + 8 <= n {
        if i > 0 && chars[i - 1].is_ascii_digit() {
            i += 1;
            continue;
        }
        let year_ok = ((chars[i] == '1' && chars[i + 1] == '9' && chars[i + 2] == '9')
            || (chars[i] == '2' && chars[i + 1] == '0' && chars[i + 2].is_ascii_digit()))
            && chars[i + 3].is_ascii_digit();
        if !year_ok {
            i += 1;
            continue;
        }
        let year = parse_u32_range(chars, i, i + 4).unwrap_or(0) as i32;
        let mut pos = i + 4;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        if pos >= n || !matches!(chars[pos], '-' | '/' | '.' | '年') {
            i += 1;
            continue;
        }
        pos += 1;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        let Some(m_end) = scan_digits(chars, pos) else {
            i += 1;
            continue;
        };
        if !(1..=2).contains(&(m_end - pos)) {
            i += 1;
            continue;
        }
        let month = parse_u32_range(chars, pos, m_end).unwrap_or(0);
        pos = m_end;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        if pos >= n || !matches!(chars[pos], '-' | '/' | '.' | '月') {
            i += 1;
            continue;
        }
        pos += 1;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        let Some(d_end) = scan_digits(chars, pos) else {
            i += 1;
            continue;
        };
        if !(1..=2).contains(&(d_end - pos)) {
            i += 1;
            continue;
        }
        let day = parse_u32_range(chars, pos, d_end).unwrap_or(0);
        pos = d_end;
        let mut probe_day = pos;
        while probe_day < n && chars[probe_day].is_whitespace() {
            probe_day += 1;
        }
        if probe_day < n && chars[probe_day] == '日' {
            pos = probe_day + 1;
        }
        // 不粘连后续数字
        if pos < n && chars[pos].is_ascii_digit() {
            i += 1;
            continue;
        }
        if year < 1990 || year > max_year || !is_valid_calendar_date(year, month, day) {
            i += 1;
            continue;
        }

        let mut end_idx = pos;
        let mut formatted = format!("{year:04}-{month:02}-{day:02}");
        if let Some((hh, mm, time_end)) = try_parse_trailing_hhmm(chars, pos) {
            end_idx = time_end;
            if wants_time {
                formatted.push_str(&format!(" {hh:02}:{mm:02}"));
            }
        }
        out.push((i, end_idx, formatted));
        i = end_idx;
    }

    out
}

fn scan_month_day_dates(
    chars: &[char],
    ref_year: i32,
    max_year: i32,
    occupied: &[(usize, usize)],
    wants_time: bool,
) -> Vec<(usize, usize, String)> {
    let n = chars.len();
    let mut out = Vec::new();
    let mut i = 0;

    while i + 4 <= n {
        if i > 0 && chars[i - 1].is_ascii_digit() {
            i += 1;
            continue;
        }
        let Some(m_end) = scan_digits(chars, i) else {
            i += 1;
            continue;
        };
        if !(1..=2).contains(&(m_end - i)) {
            i += 1;
            continue;
        }
        let month = parse_u32_range(chars, i, m_end).unwrap_or(0);
        let mut pos = m_end;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        if pos >= n || chars[pos] != '月' {
            i += 1;
            continue;
        }
        pos += 1;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        let Some(d_end) = scan_digits(chars, pos) else {
            i += 1;
            continue;
        };
        if !(1..=2).contains(&(d_end - pos)) {
            i += 1;
            continue;
        }
        let day = parse_u32_range(chars, pos, d_end).unwrap_or(0);
        pos = d_end;
        while pos < n && chars[pos].is_whitespace() {
            pos += 1;
        }
        if pos >= n || chars[pos] != '日' {
            i += 1;
            continue;
        }
        pos += 1;
        if pos < n && chars[pos].is_ascii_digit() {
            i += 1;
            continue;
        }
        if overlaps_any(i, pos, occupied) {
            i += 1;
            continue;
        }
        if ref_year < 1990 || ref_year > max_year || !is_valid_calendar_date(ref_year, month, day) {
            i += 1;
            continue;
        }
        let mut end_idx = pos;
        let mut formatted = format!("{ref_year:04}-{month:02}-{day:02}");
        if let Some((hh, mm, time_end)) = try_parse_trailing_hhmm(chars, pos) {
            end_idx = time_end;
            if wants_time {
                formatted.push_str(&format!(" {hh:02}:{mm:02}"));
            }
        }
        out.push((i, end_idx, formatted));
        i = end_idx;
    }
    out
}

fn scan_english_month_dates(
    chars: &[char],
    max_year: i32,
    occupied: &[(usize, usize)],
) -> Vec<(usize, usize, String)> {
    const MONTHS: &[(&str, u32)] = &[
        ("january", 1), ("jan", 1),
        ("february", 2), ("feb", 2),
        ("march", 3), ("mar", 3),
        ("april", 4), ("apr", 4),
        ("may", 5),
        ("june", 6), ("jun", 6),
        ("july", 7), ("jul", 7),
        ("august", 8), ("aug", 8),
        ("september", 9), ("sep", 9), ("sept", 9),
        ("october", 10), ("oct", 10),
        ("november", 11), ("nov", 11),
        ("december", 12), ("dec", 12),
    ];

    let n = chars.len();
    let mut out = Vec::new();
    let mut i = 0;

    while i < n {
        if !chars[i].is_ascii_alphabetic() || (i > 0 && chars[i - 1].is_ascii_alphabetic()) {
            i += 1;
            continue;
        }
        let mut word_end = i;
        while word_end < n && chars[word_end].is_ascii_alphabetic() {
            word_end += 1;
        }
        let word: String = chars[i..word_end].iter().collect::<String>().to_ascii_lowercase();
        let Some(&(_, month)) = MONTHS.iter().find(|(name, _)| *name == word) else {
            i = word_end;
            continue;
        };
        let mut pos = word_end;
        if pos < n && chars[pos] == '.' {
            pos += 1;
        }
        while pos < n && chars[pos] == ' ' {
            pos += 1;
        }
        let Some(d_end) = scan_digits(chars, pos) else {
            i = word_end;
            continue;
        };
        if !(1..=2).contains(&(d_end - pos)) {
            i = word_end;
            continue;
        }
        let day = parse_u32_range(chars, pos, d_end).unwrap_or(0);
        pos = d_end;
        if pos < n && chars[pos] == ',' {
            pos += 1;
        }
        while pos < n && chars[pos] == ' ' {
            pos += 1;
        }
        let Some(y_end) = scan_digits(chars, pos) else {
            i = word_end;
            continue;
        };
        if y_end - pos != 4 {
            i = word_end;
            continue;
        }
        let year = parse_u32_range(chars, pos, y_end).unwrap_or(0) as i32;
        if y_end < n && chars[y_end].is_ascii_digit() {
            i = word_end;
            continue;
        }
        if !overlaps_any(i, y_end, occupied)
            && (1990..=max_year).contains(&year)
            && is_valid_calendar_date(year, month, day)
        {
            out.push((i, y_end, format!("{year:04}-{month:02}-{day:02}")));
            i = y_end;
        } else {
            i = word_end;
        }
    }
    out
}

fn try_parse_trailing_hhmm(chars: &[char], start: usize) -> Option<(u32, u32, usize)> {
    let n = chars.len();
    let mut pos = start;
    let mut ws = 0;
    while pos < n && matches!(chars[pos], ' ' | '\t' | 'T') {
        pos += 1;
        ws += 1;
    }
    if ws == 0 {
        return None;
    }
    let h_end = scan_digits(chars, pos)?;
    if !(1..=2).contains(&(h_end - pos)) {
        return None;
    }
    let hh = parse_u32_range(chars, pos, h_end)?;
    if hh >= 24 || h_end >= n || chars[h_end] != ':' {
        return None;
    }
    let m_start = h_end + 1;
    let m_end = scan_digits(chars, m_start)?;
    if m_end - m_start != 2 {
        return None;
    }
    let mm = parse_u32_range(chars, m_start, m_end)?;
    if mm >= 60 {
        return None;
    }
    let mut end_idx = m_end;
    if end_idx + 3 <= n && chars[end_idx] == ':' && chars[end_idx + 1].is_ascii_digit() && chars[end_idx + 2].is_ascii_digit() {
        let ss = parse_u32_range(chars, end_idx + 1, end_idx + 3)?;
        if ss < 60 {
            end_idx += 3;
        }
    }
    if end_idx < n && chars[end_idx].is_ascii_digit() {
        return None;
    }
    Some((hh, mm, end_idx))
}

fn overlaps_any(start: usize, end: usize, ranges: &[(usize, usize)]) -> bool {
    ranges.iter().any(|&(s, e)| start < e && end > s)
}

/// 从文件名提取日期时间戳并转换为 Unix epoch 秒
pub fn parse_date_from_filename(stem_or_name: &str, tz_offset_secs: Option<i32>) -> Option<u64> {
    let stem = Path::new(stem_or_name)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(stem_or_name);
    let chars: Vec<char> = stem.chars().collect();
    let n = chars.len();
    let offset = tz_offset_secs.unwrap_or(0);

    // 1. 完整 yyyy[sep]?MM[sep]?dd[sep]?HH[sep]?mm[sep]?ss
    for i in 0..n {
        if i + 14 > n {
            break;
        }
        if i > 0 && chars[i - 1].is_ascii_digit() {
            continue;
        }
        if let Some(dt) = try_parse_filename_6_parts(&chars, i) {
            if let Some(epoch) = datetime_to_epoch_secs(dt, offset) {
                if epoch >= 0 {
                    return Some(epoch as u64);
                }
            }
        }
    }

    // 2. 带分隔符 yyyy-MM-dd HH.mm 或 yyyy_MM_dd_HHmm
    for i in 0..n {
        if i + 12 > n {
            break;
        }
        if i > 0 && chars[i - 1].is_ascii_digit() {
            continue;
        }
        if let Some(dt) = try_parse_filename_5_parts_sep(&chars, i) {
            if let Some(epoch) = datetime_to_epoch_secs(dt, offset) {
                if epoch >= 0 {
                    return Some(epoch as u64);
                }
            }
        }
    }

    // 3. 紧凑 yyyyMMdd_HHmm
    for i in 0..n {
        if i + 13 > n {
            break;
        }
        if i > 0 && chars[i - 1].is_ascii_digit() {
            continue;
        }
        if let Some(dt) = try_parse_filename_compact_5(&chars, i) {
            if let Some(epoch) = datetime_to_epoch_secs(dt, offset) {
                if epoch >= 0 {
                    return Some(epoch as u64);
                }
            }
        }
    }

    // 4. 仅日期 yyyy-MM-dd 或 yyyy年MM月dd日
    for i in 0..n {
        if i + 10 > n {
            break;
        }
        if i > 0 && chars[i - 1].is_ascii_digit() {
            continue;
        }
        if let Some(dt) = try_parse_filename_3_parts(&chars, i) {
            if let Some(epoch) = datetime_to_epoch_secs(dt, offset) {
                if epoch >= 0 {
                    return Some(epoch as u64);
                }
            }
        }
    }

    None
}

fn try_parse_year4(chars: &[char], idx: usize) -> Option<i32> {
    if idx + 4 > chars.len() || !chars[idx..idx + 4].iter().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let y = parse_u32_range(chars, idx, idx + 4)? as i32;
    if (1990..=2100).contains(&y) {
        Some(y)
    } else {
        None
    }
}

fn try_parse_2digits(chars: &[char], idx: usize) -> Option<u32> {
    if idx + 2 > chars.len() || !chars[idx].is_ascii_digit() || !chars[idx + 1].is_ascii_digit() {
        return None;
    }
    parse_u32_range(chars, idx, idx + 2)
}

fn skip_opt_char(chars: &[char], idx: usize, pred: fn(char) -> bool) -> usize {
    if idx < chars.len() && pred(chars[idx]) {
        idx + 1
    } else {
        idx
    }
}

fn try_parse_filename_6_parts(chars: &[char], start: usize) -> Option<DateTimeParts> {
    let y = try_parse_year4(chars, start)?;
    let mut p = skip_opt_char(chars, start + 4, |c| matches!(c, '-' | '_' | '.' | '年'));
    let mo = try_parse_2digits(chars, p)?;
    p = skip_opt_char(chars, p + 2, |c| matches!(c, '-' | '_' | '.' | '月'));
    let d = try_parse_2digits(chars, p)?;
    p += 2;
    if p < chars.len() && chars[p] == '日' {
        p += 1;
    }
    p = skip_opt_char(chars, p, |c| matches!(c, ' ' | 'T' | '.' | '_' | '-'));
    let hh = try_parse_2digits(chars, p)?;
    p = skip_opt_char(chars, p + 2, |c| matches!(c, '.' | ':' | '_' | '-'));
    let mm = try_parse_2digits(chars, p)?;
    p = skip_opt_char(chars, p + 2, |c| matches!(c, '.' | ':' | '_' | '-'));
    let ss = try_parse_2digits(chars, p)?;
    let end = p + 2;
    if end < chars.len() && chars[end].is_ascii_digit() {
        return None;
    }
    if !is_valid_calendar_date(y, mo, d) || hh >= 24 || mm >= 60 || ss >= 60 {
        return None;
    }
    Some(DateTimeParts {
        year: y,
        month: mo,
        day: d,
        hour: hh,
        minute: mm,
        second: ss,
    })
}

fn try_parse_filename_5_parts_sep(chars: &[char], start: usize) -> Option<DateTimeParts> {
    let n = chars.len();
    let y = try_parse_year4(chars, start)?;
    let mut p = start + 4;
    if p >= n || !matches!(chars[p], '-' | '_' | '.' | '年') {
        return None;
    }
    p += 1;
    let mo = try_parse_2digits(chars, p)?;
    p += 2;
    if p >= n || !matches!(chars[p], '-' | '_' | '.' | '月') {
        return None;
    }
    p += 1;
    let d = try_parse_2digits(chars, p)?;
    p += 2;
    if p < n && chars[p] == '日' {
        p += 1;
    }
    let sep_start = p;
    while p < n && matches!(chars[p], ' ' | 'T' | '.' | '_' | '-') {
        p += 1;
    }
    if p == sep_start {
        return None;
    }
    let hh = try_parse_2digits(chars, p)?;
    p = skip_opt_char(chars, p + 2, |c| matches!(c, '.' | ':' | '_' | '-'));
    let mm = try_parse_2digits(chars, p)?;
    let end = p + 2;
    if end < n && chars[end].is_ascii_digit() {
        return None;
    }
    if !is_valid_calendar_date(y, mo, d) || hh >= 24 || mm >= 60 {
        return None;
    }
    Some(DateTimeParts {
        year: y,
        month: mo,
        day: d,
        hour: hh,
        minute: mm,
        second: 0,
    })
}

fn try_parse_filename_compact_5(chars: &[char], start: usize) -> Option<DateTimeParts> {
    let y = try_parse_year4(chars, start)?;
    let mo = try_parse_2digits(chars, start + 4)?;
    let d = try_parse_2digits(chars, start + 6)?;
    if !matches!(chars[start + 8], '_' | '-') {
        return None;
    }
    let hh = try_parse_2digits(chars, start + 9)?;
    let mm = try_parse_2digits(chars, start + 11)?;
    let end = start + 13;
    if end < chars.len() && chars[end].is_ascii_digit() {
        return None;
    }
    if !is_valid_calendar_date(y, mo, d) || hh >= 24 || mm >= 60 {
        return None;
    }
    Some(DateTimeParts {
        year: y,
        month: mo,
        day: d,
        hour: hh,
        minute: mm,
        second: 0,
    })
}

fn try_parse_filename_3_parts(chars: &[char], start: usize) -> Option<DateTimeParts> {
    let n = chars.len();
    let y = try_parse_year4(chars, start)?;
    let mut p = start + 4;
    if p >= n || !matches!(chars[p], '-' | '_' | '.' | '年') {
        return None;
    }
    p += 1;
    let mo = try_parse_2digits(chars, p)?;
    p += 2;
    if p >= n || !matches!(chars[p], '-' | '_' | '.' | '月') {
        return None;
    }
    p += 1;
    let d = try_parse_2digits(chars, p)?;
    let mut end = p + 2;
    if end < n && chars[end] == '日' {
        end += 1;
    }
    if end < n && chars[end].is_ascii_digit() {
        return None;
    }
    if !is_valid_calendar_date(y, mo, d) {
        return None;
    }
    Some(DateTimeParts {
        year: y,
        month: mo,
        day: d,
        hour: 0,
        minute: 0,
        second: 0,
    })
}

// MARK: - 10 类中文场景识别与标题打分

struct SceneDecision {
    category: String,
    title: String,
    confidence: f64,
}

fn classify_and_extract_title(
    rows: &[LogicalRow],
    meaningful_rows: &[LogicalRow],
    barcodes: &[BarcodeBox],
    has_qr_code: bool,
    source_kind: CaptureSourceKind,
    context: Option<&CaptureContext>,
) -> SceneDecision {
    let full_text = rows
        .iter()
        .map(|r| r.text.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    let lower_full = full_text.to_lowercase();
    let app_name = context.and_then(|c| c.app_name.as_deref()).unwrap_or("");
    let win_title = context.and_then(|c| c.window_title.as_deref()).unwrap_or("");

    // 1. 发票场景
    let invoice_keywords = [
        "电子发票",
        "增值税",
        "普通发票",
        "专用发票",
        "发票代码",
        "发票号码",
        "开票日期",
        "价税合计",
        "销售方",
        "购买方",
        "纳税人识别号",
        "税额",
    ];
    let invoice_hits = invoice_keywords
        .iter()
        .filter(|kw| full_text.contains(*kw))
        .count();
    if invoice_hits >= 2
        || full_text.contains("电子发票")
        || full_text.contains("价税合计")
        || full_text.contains("增值税专用发票")
        || full_text.contains("增值税普通发票")
    {
        let title = extract_invoice_title(rows, &full_text);
        return SceneDecision {
            category: "发票".to_string(),
            title,
            confidence: 0.90,
        };
    }

    // 2. 付款 / 账单场景
    let payment_keywords = [
        "付款成功",
        "支付成功",
        "转账成功",
        "账单详情",
        "交易单号",
        "商户单号",
        "收款方",
        "付款时间",
        "支付时间",
        "交易时间",
        "微信支付",
        "支付宝",
        "实付金额",
    ];
    let payment_hits = payment_keywords
        .iter()
        .filter(|kw| full_text.contains(*kw))
        .count();
    if payment_hits >= 2
        || full_text.contains("付款成功")
        || full_text.contains("支付成功")
        || full_text.contains("账单详情")
    {
        let title = extract_payment_title(rows, &full_text);
        return SceneDecision {
            category: "付款".to_string(),
            title,
            confidence: 0.88,
        };
    }

    // 3. 订单场景
    let order_keywords = [
        "订单详情",
        "订单编号",
        "下单时间",
        "确认收货",
        "待付款",
        "已发货",
        "实付款",
        "订单金额",
    ];
    let order_hits = order_keywords
        .iter()
        .filter(|kw| full_text.contains(*kw))
        .count();
    if order_hits >= 2 || full_text.contains("订单详情") {
        let title = extract_order_title(rows, &full_text);
        return SceneDecision {
            category: "订单".to_string(),
            title,
            confidence: 0.85,
        };
    }

    // 4. 报错场景
    if let Some(err_title) = detect_error_headline(meaningful_rows) {
        return SceneDecision {
            category: "报错".to_string(),
            title: err_title,
            confidence: 0.86,
        };
    }

    // 5. 聊天场景
    let chat_apps = [
        "微信",
        "企微",
        "企业微信",
        "钉钉",
        "飞书",
        "QQ",
        "Slack",
        "Telegram",
        "Discord",
        "信息",
        "Messages",
    ];
    let is_chat_ui = full_text.contains("按Enter发送")
        || full_text.contains("发送(S)")
        || full_text.contains("聊天记录");
    if chat_apps.contains(&app_name) || is_chat_ui {
        let resolved_app = if app_name.is_empty() {
            infer_chat_app_name(&full_text)
        } else {
            app_name
        };
        let peer = extract_chat_peer(win_title, meaningful_rows, resolved_app);
        let combined = deduplicate_join(resolved_app, &peer);
        let conf = if combined.is_empty() { 0.30 } else { 0.82 };
        return SceneDecision {
            category: "聊天".to_string(),
            title: combined,
            confidence: conf,
        };
    }

    // 6. 代码 / 终端场景
    let code_apps = [
        "VSCode",
        "Visual Studio Code",
        "Xcode",
        "Cursor",
        "IntelliJ IDEA",
        "PyCharm",
        "WebStorm",
        "Sublime Text",
        "终端",
        "Terminal",
        "iTerm2",
        "Warp",
        "Ghostty",
        "Windows Terminal",
        "PowerShell",
    ];
    let extracted_code_file = extract_code_filename(&full_text);
    let has_code_cue = extracted_code_file.is_some()
        || full_text.contains("func ")
        || full_text.contains("struct ")
        || full_text.contains("pub fn ")
        || full_text.contains("import Foundation");
    if code_apps.contains(&app_name) || (has_code_cue && meaningful_rows.len() >= 2) {
        let resolved_app = if app_name.is_empty() { "代码" } else { app_name };
        let target = if !win_title.is_empty() {
            win_title.to_string()
        } else {
            extracted_code_file
                .or_else(|| best_scored_title(meaningful_rows))
                .unwrap_or_default()
        };
        let combined = deduplicate_join(resolved_app, &target);
        let conf = if combined.is_empty() { 0.30 } else { 0.80 };
        return SceneDecision {
            category: "代码".to_string(),
            title: combined,
            confidence: conf,
        };
    }

    // 7. 二维码 / 条码
    let valid_barcodes: Vec<&BarcodeBox> =
        barcodes.iter().filter(|b| b.confidence >= 0.35).collect();
    let max_barcode_area = valid_barcodes
        .iter()
        .map(|b| b.w * b.h)
        .fold(0.0_f64, f64::max);
    let effective_chars: usize = meaningful_rows.iter().map(|r| r.text.chars().count()).sum();
    let qr_hit = (has_qr_code && (valid_barcodes.is_empty() || max_barcode_area >= 0.035 || effective_chars < 40))
        || (!valid_barcodes.is_empty() && (max_barcode_area >= 0.035 || effective_chars < 12));
    if qr_hit {
        let label = best_scored_title(meaningful_rows).unwrap_or_default();
        let title = if label.is_empty() {
            "二维码".to_string()
        } else if label.contains('码') {
            label
        } else {
            format!("二维码_{label}")
        };
        return SceneDecision {
            category: "二维码".to_string(),
            title,
            confidence: 0.78,
        };
    }

    // 8. 表格 / 报表场景
    let table_apps = ["Excel", "Numbers", "WPS表格", "Google Sheets"];
    let table_cues = [
        "报表",
        "汇总",
        "明细",
        "统计表",
        "资产负债",
        "利润表",
        "月度统计",
    ]
    .iter()
    .filter(|kw| full_text.contains(*kw))
    .count();
    if table_apps.contains(&app_name) || table_cues >= 1 {
        let top = best_scored_title(meaningful_rows).unwrap_or_else(|| win_title.to_string());
        let combined = deduplicate_join(win_title, &top);
        let final_title = if combined.is_empty() {
            "表格报表".to_string()
        } else {
            combined
        };
        return SceneDecision {
            category: "表格".to_string(),
            title: final_title,
            confidence: 0.78,
        };
    }

    // 9. 演示 / 文档 / 网页场景
    let slide_apps = ["Keynote", "PowerPoint", "WPS演示"];
    let doc_apps = [
        "Word",
        "Pages",
        "WPS文字",
        "WPS",
        "Notion",
        "Obsidian",
        "备忘录",
        "预览",
        "Typora",
    ];
    let browser_apps = ["Chrome", "Safari", "Edge", "Firefox", "Arc", "Chromium"];
    let scored_title = best_scored_title(meaningful_rows);

    if slide_apps.contains(&app_name) {
        let title = merge_window_and_ocr_title(win_title, scored_title.as_deref(), app_name);
        return SceneDecision {
            category: "演示".to_string(),
            confidence: if title.is_empty() { 0.30 } else { 0.76 },
            title,
        };
    }
    if doc_apps.contains(&app_name) {
        let title = merge_window_and_ocr_title(win_title, scored_title.as_deref(), app_name);
        return SceneDecision {
            category: "文档".to_string(),
            confidence: if title.is_empty() { 0.30 } else { 0.76 },
            title,
        };
    }
    if browser_apps.contains(&app_name)
        || lower_full.contains("http://")
        || lower_full.contains("https://")
    {
        let title = merge_window_and_ocr_title(win_title, scored_title.as_deref(), app_name);
        return SceneDecision {
            category: "网页".to_string(),
            confidence: if title.is_empty() { 0.30 } else { 0.75 },
            title,
        };
    }

    // 10. 通用有字图文兜底
    if let Some(scored) = scored_title.filter(|s| !s.is_empty()) {
        let title = merge_window_and_ocr_title(win_title, Some(&scored), app_name);
        let cat = match source_kind {
            CaptureSourceKind::Recording | CaptureSourceKind::SysaudioRecording => "录屏",
            _ => "截屏",
        };
        return SceneDecision {
            category: cat.to_string(),
            title,
            confidence: 0.65,
        };
    }

    if !win_title.is_empty() {
        let title = deduplicate_join(app_name, win_title);
        return SceneDecision {
            category: source_kind.default_category().to_string(),
            title,
            confidence: 0.55,
        };
    }

    SceneDecision {
        category: source_kind.default_category().to_string(),
        title: String::new(),
        confidence: 0.20,
    }
}

fn extract_invoice_title(rows: &[LogicalRow], full_text: &str) -> String {
    let amount = extract_amount_text(full_text, &["价税合计", "小写", "合计", "总额"]);

    // 提取 *类别*品名
    let mut item_part = String::new();
    if let Some(first_star) = full_text.find('*') {
        let after_first = &full_text[first_star + 1..];
        if let Some(second_rel) = after_first.find('*') {
            let cat = &after_first[..second_rel];
            if !cat.contains('\n') && cat.chars().count() <= 14 && !cat.is_empty() {
                item_part = cat.trim().to_string();
            }
        }
    }

    // 提取销售方简称
    let mut seller_part = String::new();
    for line in full_text.lines() {
        if let Some(idx) = line.find("销售方").or_else(|| line.find("开票方")) {
            let tail = &line[idx..];
            if let Some(raw) = extract_field_value_after_colon(tail, &["名称", "名 称", "销售方", "开票方"]) {
                let short = shorten_company_name(&raw);
                if !short.is_empty() {
                    seller_part = short;
                    break;
                }
            }
        }
        // 兼容 "销 售 方："
        if let Some(idx) = line.find("销 售 方") {
            let tail = &line[idx..];
            if let Some(raw) = extract_after_colon(tail) {
                let short = shorten_company_name(&raw);
                if !short.is_empty() {
                    seller_part = short;
                    break;
                }
            }
        }
    }

    // 若全文出现 >= 2 个 "名称："，通常最后一个为销售方
    if seller_part.is_empty() {
        let mut all_names: Vec<String> = Vec::new();
        for line in full_text.lines() {
            let mut search_from = 0;
            while search_from < line.len() {
                let sub = &line[search_from..];
                let hit = sub.find("名称").or_else(|| sub.find("名 称"));
                let Some(rel) = hit else { break };
                let abs_pos = search_from + rel;
                let after = &line[abs_pos..];
                if let Some(val) = extract_after_colon(after) {
                    if val.chars().count() >= 2 {
                        all_names.push(val);
                    }
                }
                search_from = abs_pos + 1;
                while search_from < line.len() && !line.is_char_boundary(search_from) {
                    search_from += 1;
                }
            }
        }
        if all_names.len() >= 2 {
            if let Some(last) = all_names.last() {
                seller_part = shorten_company_name(last);
            }
        } else if all_names.len() == 1 {
            // 仅出现一个“名称：”时亦可作为销售方兜底
            seller_part = shorten_company_name(&all_names[0]);
        }
    }

    let mut subject = if !seller_part.is_empty() && !item_part.is_empty() {
        if seller_part.contains(&item_part) {
            seller_part
        } else if item_part.contains(&seller_part) {
            item_part
        } else {
            format!("{seller_part}{item_part}")
        }
    } else if !seller_part.is_empty() {
        seller_part
    } else {
        item_part
    };

    if subject.is_empty() {
        let filtered: Vec<LogicalRow> = rows
            .iter()
            .filter(|r| !is_noise_line(&r.text) && !r.text.contains("发票"))
            .cloned()
            .collect();
        subject = best_scored_title(&filtered).unwrap_or_else(|| "电子发票".to_string());
    }

    if let Some(amt) = amount {
        format!("{subject}_{amt}")
    } else {
        subject
    }
}

fn extract_field_value_after_colon(text: &str, labels: &[&str]) -> Option<String> {
    for label in labels {
        if let Some(pos) = text.find(label) {
            let after = &text[pos + label.len()..];
            if let Some(val) = extract_after_colon(after) {
                if val.chars().count() >= 2 {
                    return Some(val);
                }
            }
        }
    }
    None
}

fn extract_after_colon(text: &str) -> Option<String> {
    let colon_pos = text.find(|c| c == '：' || c == ':')?;
    let colon_len = text[colon_pos..].chars().next()?.len_utf8();
    let after = text[colon_pos + colon_len..].trim_start();
    let token: String = after
        .chars()
        .take_while(|c| !c.is_whitespace())
        .take(24)
        .collect();
    if token.chars().count() >= 2 {
        Some(token)
    } else {
        None
    }
}

fn shorten_company_name(raw: &str) -> String {
    let mut s = raw.trim().to_string();
    let suffixes = [
        "电子商务股份有限公司",
        "电子商务有限公司",
        "网络科技有限公司",
        "信息科技有限公司",
        "科技有限公司",
        "股份有限公司",
        "有限责任公司",
        "有限公司",
        "贸易公司",
        "公司",
    ];
    for suf in suffixes {
        if let Some(prefix) = s.strip_suffix(suf) {
            if prefix.chars().count() > 1 {
                s = prefix.to_string();
            }
        }
    }
    let known_brands = [
        "京东",
        "天猫",
        "淘宝",
        "阿里云",
        "腾讯云",
        "拼多多",
        "美团",
        "滴滴",
        "顺丰",
        "华为",
        "苹果",
        "Apple",
        "微软",
        "中国移动",
        "中国联通",
        "中国电信",
        "星巴克",
        "瑞幸",
    ];
    for brand in known_brands {
        if s.contains(brand) {
            return brand.to_string();
        }
    }
    s.chars().take(8).collect()
}

fn extract_payment_title(rows: &[LogicalRow], full_text: &str) -> String {
    let amount = extract_amount_text(
        full_text,
        &["实付", "支付金额", "付款金额", "金额", "支付成功", "付款成功"],
    );
    let mut merchant = String::new();
    let merchant_labels = [
        "收款方",
        "商户全称",
        "商户名称",
        "商家",
        "对方账户",
        "转账给",
        "当前状态",
        "商品说明",
        "商品",
    ];
    'outer: for line in full_text.lines() {
        for label in merchant_labels {
            if let Some(pos) = line.find(label) {
                let after = line[pos + label.len()..].trim_start_matches(|c: char| {
                    c == '：' || c == ':' || c.is_whitespace()
                });
                let candidate: String = after
                    .chars()
                    .take_while(|c| !c.is_whitespace())
                    .take(20)
                    .collect();
                if candidate.chars().count() >= 2
                    && !is_noise_line(&candidate)
                    && !candidate.contains("成功")
                {
                    merchant = shorten_company_name(&candidate);
                    break 'outer;
                }
            }
        }
    }

    if merchant.is_empty() {
        let candidates: Vec<LogicalRow> = rows
            .iter()
            .filter(|row| {
                let t = row.text.trim();
                !is_noise_line(t)
                    && !t.contains("支付成功")
                    && !t.contains("付款成功")
                    && !t.contains("账单详情")
                    && !starts_with_amount_like(t)
            })
            .cloned()
            .collect();
        merchant = best_scored_title(&candidates).unwrap_or_else(|| "账单支出".to_string());
    }

    if let Some(amt) = amount {
        format!("{merchant}_{amt}")
    } else {
        merchant
    }
}

fn starts_with_amount_like(s: &str) -> bool {
    let trimmed = s.trim_start_matches(|c: char| matches!(c, '¥' | '￥' | '-' | ' ' | '\t'));
    trimmed.chars().next().is_some_and(|c| c.is_ascii_digit())
}

fn extract_order_title(rows: &[LogicalRow], full_text: &str) -> String {
    let amount = extract_amount_text(full_text, &["实付款", "订单金额", "合计", "实付"]);
    let platforms = [
        "淘宝", "天猫", "京东", "拼多多", "美团", "饿了么", "抖音", "小红书", "山姆", "盒马",
    ];
    let platform = platforms
        .iter()
        .find(|p| full_text.contains(*p))
        .copied()
        .unwrap_or("");

    let mut item = String::new();
    for line in full_text.lines() {
        for label in ["商品名称", "商品"] {
            if let Some(pos) = line.find(label) {
                let after = line[pos + label.len()..].trim_start_matches(|c: char| {
                    c == '：' || c == ':' || c.is_whitespace()
                });
                let candidate: String = after.chars().take(20).collect();
                let trimmed = candidate.trim();
                if trimmed.chars().count() >= 2 {
                    item = trimmed.to_string();
                    break;
                }
            }
        }
        if !item.is_empty() {
            break;
        }
    }

    if item.is_empty() {
        let filtered: Vec<LogicalRow> = rows
            .iter()
            .filter(|r| {
                !is_noise_line(&r.text)
                    && !r.text.contains("订单详情")
                    && !r.text.contains("订单编号")
            })
            .cloned()
            .collect();
        item = best_scored_title(&filtered).unwrap_or_else(|| "订单".to_string());
    }

    let subject = deduplicate_join(platform, &item);
    if let Some(amt) = amount {
        format!("{subject}_{amt}")
    } else {
        subject
    }
}

fn extract_amount_text(text: &str, prefer_keywords: &[&str]) -> Option<String> {
    let mut best: Option<(String, i32)> = None;

    for line in text.lines() {
        let has_currency = line.contains('¥')
            || line.contains('￥')
            || line.contains('元')
            || line.contains("RMB");
        let mut kw_score = 0;
        for (idx, kw) in prefer_keywords.iter().enumerate() {
            if line.contains(kw) {
                kw_score = kw_score.max(50 - (idx as i32) * 5);
            }
        }
        if !has_currency && kw_score == 0 {
            continue;
        }

        let chars: Vec<char> = line.chars().collect();
        let n = chars.len();
        let mut i = 0;
        while i < n {
            let mut explicit_symbol = false;
            let mut pos = i;
            if matches!(chars[pos], '¥' | '￥') {
                explicit_symbol = true;
                pos += 1;
                while pos < n && chars[pos].is_whitespace() {
                    pos += 1;
                }
            } else if pos + 3 <= n && chars[pos..pos + 3] == ['人', '民', '币'] {
                explicit_symbol = true;
                pos += 3;
                while pos < n && chars[pos].is_whitespace() {
                    pos += 1;
                }
            } else if chars[pos] == '-' {
                pos += 1;
                while pos < n && chars[pos].is_whitespace() {
                    pos += 1;
                }
            }

            if pos >= n || !chars[pos].is_ascii_digit() {
                i += 1;
                continue;
            }
            if pos == i && i > 0 && chars[i - 1].is_ascii_digit() {
                i += 1;
                continue;
            }

            // 读取整数（含逗号千分位）与最多 2 位小数
            let num_start = pos;
            let mut clean_num = String::new();
            let mut int_digits = 0;
            while pos < n && (chars[pos].is_ascii_digit() || chars[pos] == ',') {
                if chars[pos].is_ascii_digit() {
                    clean_num.push(chars[pos]);
                    int_digits += 1;
                }
                pos += 1;
            }
            if int_digits == 0 || int_digits > 10 {
                i += 1;
                continue;
            }
            let mut has_decimal = false;
            if pos + 1 < n && chars[pos] == '.' && chars[pos + 1].is_ascii_digit() {
                has_decimal = true;
                clean_num.push('.');
                pos += 1;
                let mut dec = 0;
                while pos < n && chars[pos].is_ascii_digit() && dec < 2 {
                    clean_num.push(chars[pos]);
                    pos += 1;
                    dec += 1;
                }
                if pos < n && chars[pos].is_ascii_digit() {
                    // 超过 2 位小数（例如版本号或坐标），跳过
                    i = pos;
                    continue;
                }
            }
            let _ = num_start;

            let mut look = pos;
            while look < n && chars[look].is_whitespace() {
                look += 1;
            }
            if look < n && chars[look] == '元' {
                explicit_symbol = true;
                pos = look + 1;
            }

            let Ok(number) = clean_num.parse::<f64>() else {
                i = pos;
                continue;
            };
            if number <= 0.0 || number >= 10_000_000.0 {
                i = pos;
                continue;
            }
            if !explicit_symbol && !has_decimal && (1990.0..=2100.0).contains(&number) {
                i = pos;
                continue;
            }

            let total_score = kw_score
                + if explicit_symbol { 30 } else { 0 }
                + if has_decimal { 10 } else { 0 };

            let formatted_num = clean_num.strip_suffix(".00").unwrap_or(&clean_num);
            let candidate = format!("{formatted_num}元");
            if best.as_ref().is_none_or(|(_, s)| total_score > *s) {
                best = Some((candidate, total_score));
            }
            i = pos;
        }
    }

    best.map(|(val, _)| val)
}

fn detect_error_headline(rows: &[LogicalRow]) -> Option<String> {
    let mut matched_row: Option<&LogicalRow> = None;

    for row in rows {
        let lower = row.text.to_lowercase();
        if lower.contains("0 error")
            || lower.contains("no error")
            || lower.contains("未发现错误")
            || lower.contains("无错误")
        {
            continue;
        }
        if line_is_error(&row.text, &lower) {
            matched_row = Some(row);
            break;
        }
    }

    let err_row = matched_row?;
    let title_candidate = rows
        .iter()
        .find(|r| {
            r.max_height >= err_row.max_height * 1.15
                && (r.text.contains("失败")
                    || r.text.contains("错误")
                    || r.text.contains("异常")
                    || r.text.contains("Error")
                    || r.text.contains("Failed"))
        })
        .unwrap_or(err_row);

    let mut cleaned = strip_error_prefix(&title_candidate.text);
    if cleaned.chars().count() < 2 {
        cleaned = err_row.text.trim().to_string();
    }
    if let Some(scored) = best_scored_title(rows) {
        if scored.chars().count() >= 4
            && cleaned.chars().count() > 24
            && (scored.contains("失败")
                || scored.contains("错误")
                || scored.contains("崩溃")
                || scored.contains("Error"))
        {
            return Some(scored);
        }
    }
    Some(cleaned.chars().take(24).collect())
}

fn line_is_error(text: &str, lower: &str) -> bool {
    let zh_cues = [
        "发生错误",
        "系统崩溃",
        "编译失败",
        "构建失败",
        "运行失败",
        "连接超时",
        "请求失败",
        "无法连接",
        "未响应",
        "错误代码",
        "崩溃日志",
        "权限被拒绝",
        "连接被拒绝",
        "报错",
    ];
    if zh_cues.iter().any(|c| text.contains(c)) {
        return true;
    }

    // 中文通用错误关键字："崩溃" / "异常" / "失败"+网络或状态码
    if text.contains("崩溃") || text.contains("异常") {
        return true;
    }

    let status_codes = ["404", "500", "502", "503", "504"];
    let has_status_code = status_codes
        .iter()
        .any(|code| contains_ascii_number_token(text, code));
    if has_status_code {
        return true;
    }

    if text.contains("失败")
        && (text.contains("超时")
            || text.contains("无法连接")
            || text.contains("拒绝")
            || text.contains("网关")
            || has_status_code)
    {
        return true;
    }

    let en_phrases = [
        "traceback",
        "fatal",
        "segmentation fault",
        "permission denied",
        "build failed",
    ];
    if en_phrases.iter().any(|p| contains_ascii_phrase(lower, p)) {
        return true;
    }

    // 匹配 [A-Za-z0-9_]*(Error|Exception|Panic)
    for token in lower.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_')) {
        if token.ends_with("error") || token.ends_with("exception") || token.ends_with("panic") {
            return true;
        }
    }
    false
}

fn contains_ascii_number_token(text: &str, code: &str) -> bool {
    let bytes = text.as_bytes();
    let code_bytes = code.as_bytes();
    let clen = code_bytes.len();
    if bytes.len() < clen {
        return false;
    }
    for i in 0..=bytes.len() - clen {
        if &bytes[i..i + clen] == code_bytes {
            let prev_alnum = i > 0 && bytes[i - 1].is_ascii_alphanumeric();
            let next_alnum = i + clen < bytes.len() && bytes[i + clen].is_ascii_alphanumeric();
            if !prev_alnum && !next_alnum {
                return true;
            }
        }
    }
    false
}

fn contains_ascii_phrase(lower: &str, phrase: &str) -> bool {
    let mut start = 0;
    while let Some(rel) = lower[start..].find(phrase) {
        let abs = start + rel;
        let end = abs + phrase.len();
        let prev_alnum = lower[..abs]
            .chars()
            .next_back()
            .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_');
        let next_alnum = lower[end..]
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_');
        if !prev_alnum && !next_alnum {
            return true;
        }
        start = end;
    }
    false
}

fn strip_error_prefix(s: &str) -> String {
    let trimmed = s.trim();
    let lower = trimmed.to_ascii_lowercase();
    for prefix in ["fatal", "error", "exception"] {
        if lower.starts_with(prefix) {
            let after = trimmed[prefix.len()..].trim_start_matches(|c: char| {
                c == ':' || c == '：' || c.is_whitespace()
            });
            return after.trim().to_string();
        }
    }
    trimmed.to_string()
}

fn infer_chat_app_name(full_text: &str) -> &'static str {
    if full_text.contains("企业微信") {
        "企微"
    } else if full_text.contains("微信") {
        "微信"
    } else if full_text.contains("钉钉") {
        "钉钉"
    } else if full_text.contains("飞书") {
        "飞书"
    } else {
        "聊天"
    }
}

fn extract_chat_peer(win_title: &str, rows: &[LogicalRow], app_name: &str) -> String {
    if !win_title.is_empty() && win_title != app_name {
        return win_title.to_string();
    }
    if let Some(top) = rows.iter().find(|row| {
        let t = row.text.trim();
        row.mid_y >= 0.78
            && row.mid_y <= 0.95
            && !is_noise_line(t)
            && t != app_name
            && !t.contains("按Enter发送")
            && !t.starts_with("昨天")
            && !t.starts_with("今天")
            && !t.starts_with("前天")
            && !starts_with_hhmm(t)
    }) {
        return top.text.clone();
    }
    let filtered: Vec<LogicalRow> = rows
        .iter()
        .filter(|r| r.text.trim() != app_name)
        .cloned()
        .collect();
    best_scored_title(&filtered).unwrap_or_default()
}

fn starts_with_hhmm(s: &str) -> bool {
    let chars: Vec<char> = s.chars().take(6).collect();
    if chars.len() >= 4 && chars[0].is_ascii_digit() && chars[1] == ':' {
        return chars[2].is_ascii_digit() && chars[3].is_ascii_digit();
    }
    if chars.len() >= 5 && chars[0].is_ascii_digit() && chars[1].is_ascii_digit() && chars[2] == ':' {
        return chars[3].is_ascii_digit() && chars[4].is_ascii_digit();
    }
    false
}

fn extract_code_filename(full_text: &str) -> Option<String> {
    const EXTS: &[&str] = &[
        "swift", "rs", "py", "ts", "tsx", "js", "jsx", "go", "java", "cpp", "c", "h", "cs",
        "json", "yaml", "yml", "md", "sh",
    ];
    for token in full_text.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')) {
        if let Some((stem, ext)) = token.rsplit_once('.') {
            if !stem.is_empty() && EXTS.contains(&ext) {
                return Some(token.to_string());
            }
        }
    }
    None
}

pub fn best_scored_title(rows: &[LogicalRow]) -> Option<String> {
    if rows.is_empty() {
        return None;
    }
    let mut heights: Vec<f64> = rows.iter().map(|r| r.max_height).collect();
    heights.sort_by(f64::total_cmp);
    let median_h = heights[heights.len() / 2].max(0.01);

    let mut best: Option<(String, f64)> = None;
    for row in rows {
        let trimmed = row.text.trim();
        if is_noise_line(trimmed) {
            continue;
        }
        let height_ratio = row.max_height / median_h;
        let mut score = height_ratio.min(3.0) * 30.0;

        if row.mid_y >= 0.55 && row.mid_y <= 0.94 {
            score += 22.0;
        } else if row.mid_y >= 0.35 {
            score += 10.0;
        }

        let count = trimmed.chars().count();
        if (3..=24).contains(&count) {
            score += 18.0;
        } else if count > 45 {
            score -= 20.0;
        } else if count == 2 {
            score += 4.0;
        }

        score += row.avg_confidence * 10.0;

        let punct_count = trimmed
            .chars()
            .filter(|c| "，。；！？,.;!?".contains(*c))
            .count();
        if punct_count >= 2 {
            score -= 15.0;
        }

        if best.as_ref().is_none_or(|(_, best_s)| score > *best_s) {
            best = Some((trimmed.to_string(), score));
        }
    }
    best.map(|(t, _)| t)
}

fn merge_window_and_ocr_title(window_title: &str, ocr_title: Option<&str>, app_name: &str) -> String {
    let w = window_title.trim();
    let o = ocr_title.unwrap_or("").trim();
    if !w.is_empty() && !o.is_empty() {
        if contains_ignore_ascii_case(w, o) {
            return w.to_string();
        }
        if contains_ignore_ascii_case(o, w) {
            return o.to_string();
        }
        return deduplicate_join(w, o);
    }
    if !o.is_empty() {
        return o.to_string();
    }
    if !w.is_empty() {
        return deduplicate_join(app_name, w);
    }
    String::new()
}

pub fn deduplicate_join(first: &str, second: &str) -> String {
    let a = first.trim();
    let b = second.trim();
    if a.is_empty() {
        return b.to_string();
    }
    if b.is_empty() {
        return a.to_string();
    }
    if a.eq_ignore_ascii_case(b) {
        return a.to_string();
    }
    if contains_ignore_ascii_case(b, a) {
        return b.to_string();
    }
    if contains_ignore_ascii_case(a, b) {
        return a.to_string();
    }
    format!("{a}_{b}")
}

fn contains_ignore_ascii_case(haystack: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return true;
    }
    haystack.to_lowercase().contains(&needle.to_lowercase())
}

pub fn clean_spoken_note(raw: Option<&str>) -> Option<String> {
    let mut text = raw?.trim().to_string();
    if text.is_empty() {
        return None;
    }
    let fillers = [
        "帮我看一下",
        "那个啥",
        "我想说",
        "看一下",
        "那个",
        "就是",
        "然后",
        "这个",
        "其实",
    ];
    let single_chars = ['嗯', '呃', '啊'];

    for _ in 0..12 {
        let mut changed = false;
        let trimmed = text.trim_start().to_string();
        if let Some(first) = trimmed.chars().next() {
            if single_chars.contains(&first) {
                let mut rest = trimmed.trim_start_matches(first);
                rest = rest.trim_start_matches(|c: char| matches!(c, '，' | ',' | '。' | '.') || c.is_whitespace());
                text = rest.to_string();
                changed = true;
            }
        }
        if !changed {
            for f in fillers {
                if let Some(rest) = trimmed.strip_prefix(f) {
                    let clean_rest = rest
                        .trim_start_matches(f)
                        .trim_start_matches(|c: char| matches!(c, '，' | ',' | '。' | '.') || c.is_whitespace());
                    text = clean_rest.to_string();
                    changed = true;
                    break;
                }
            }
        }
        if !changed {
            text = trimmed;
            break;
        }
    }

    let final_trimmed = text.trim();
    if final_trimmed.is_empty() {
        None
    } else {
        Some(final_trimmed.chars().take(18).collect())
    }
}

fn build_summary(meaningful_rows: &[LogicalRow], fallback_note: Option<&str>) -> String {
    let lines: Vec<&str> = meaningful_rows
        .iter()
        .map(|r| r.text.trim())
        .filter(|s| !s.is_empty())
        .take(2)
        .collect();
    if !lines.is_empty() {
        return lines.join(" | ").chars().take(80).collect();
    }
    fallback_note.unwrap_or("").to_string()
}

// MARK: - 命名格式化器（Unicode 安全 + Windows 保留设备名保护 + kind_first 去重）

pub fn sanitize_title(raw: &str, max_chars: usize) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }

    let mut mapped = String::with_capacity(trimmed.len());
    for ch in trimmed.chars() {
        if matches!(ch, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|')
            || ch.is_control()
            || ch.is_whitespace()
        {
            mapped.push('_');
        } else {
            mapped.push(ch);
        }
    }

    let collapsed = collapse_double_underscores(&mapped);
    let trimmed_edges = trim_filename_edges(&collapsed);
    if trimmed_edges.chars().count() > max_chars {
        let truncated: String = trimmed_edges.chars().take(max_chars).collect();
        trim_filename_edges(&truncated)
    } else {
        trimmed_edges
    }
}

fn collapse_double_underscores(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut prev_underscore = false;
    for ch in s.chars() {
        if ch == '_' {
            if !prev_underscore {
                out.push('_');
            }
            prev_underscore = true;
        } else {
            out.push(ch);
            prev_underscore = false;
        }
    }
    out
}

fn trim_filename_edges(s: &str) -> String {
    s.trim_matches(|c: char| matches!(c, '.' | '_' | ' ')).to_string()
}

pub fn is_windows_reserved_stem(stem: &str) -> bool {
    let upper = stem.trim().to_ascii_uppercase();
    matches!(
        upper.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
    )
}

pub fn protect_windows_reserved_stem(stem: &str) -> String {
    if is_windows_reserved_stem(stem) {
        format!("{stem}_file")
    } else {
        stem.to_string()
    }
}

pub fn format_suggested_filename(
    display_title: &str,
    category: &str,
    content_date: Option<&str>,
    captured_epoch: u64,
    tz_offset_secs: Option<i32>,
    confidence: f64,
    should_rename_override: Option<bool>,
    original_filename: &str,
    style: CaptureNamingStyle,
    source_kind: CaptureSourceKind,
) -> (bool, String) {
    let orig_name = Path::new(original_filename)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(original_filename);
    let ext = Path::new(orig_name)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("");

    let clean_title = sanitize_title(display_title, 24);
    let can_rename = should_rename_override.unwrap_or(true)
        && confidence >= RENAME_CONFIDENCE_THRESHOLD
        && clean_title.chars().count() >= 2;
    if !can_rename {
        return (false, orig_name.to_string());
    }

    let clean_cat = sanitize_title(category, 8);
    let redundant_kind_category = style == CaptureNamingStyle::KindFirst
        && (clean_cat == source_kind.kind_prefix() || clean_cat == source_kind.default_category());

    let cat_segment = if clean_cat.is_empty()
        || clean_title.starts_with(&clean_cat)
        || redundant_kind_category
    {
        ""
    } else {
        clean_cat.as_str()
    };

    let dt = epoch_to_local_datetime(captured_epoch as i64, tz_offset_secs);
    let mut parts: Vec<String> = Vec::new();
    match style {
        CaptureNamingStyle::DateFirst => {
            parts.push(format!(
                "{:04}-{:02}-{:02}_{:02}{:02}",
                dt.year, dt.month, dt.day, dt.hour, dt.minute
            ));
        }
        CaptureNamingStyle::KindFirst => {
            parts.push(source_kind.kind_prefix().to_string());
            parts.push(format!(
                "{:04}{:02}{:02}_{:02}{:02}",
                dt.year, dt.month, dt.day, dt.hour, dt.minute
            ));
        }
        CaptureNamingStyle::ContentDateFirst => {
            if let Some(cd) = content_date.map(str::trim).filter(|s| !s.is_empty()) {
                let sanitized_cd = sanitize_title(&cd.replace(' ', "_").replace(':', ""), 24);
                if !sanitized_cd.is_empty() {
                    parts.push(sanitized_cd);
                } else {
                    parts.push(format!(
                        "{:04}-{:02}-{:02}_{:02}{:02}",
                        dt.year, dt.month, dt.day, dt.hour, dt.minute
                    ));
                }
            } else {
                parts.push(format!(
                    "{:04}-{:02}-{:02}_{:02}{:02}",
                    dt.year, dt.month, dt.day, dt.hour, dt.minute
                ));
            }
        }
    }

    if !cat_segment.is_empty() {
        parts.push(cat_segment.to_string());
    }
    parts.push(clean_title);

    let joined = parts
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("_");
    let collapsed = collapse_double_underscores(&joined);
    let stem = trim_filename_edges(&collapsed);
    if stem.is_empty() {
        return (false, orig_name.to_string());
    }
    let safe_stem = protect_windows_reserved_stem(&stem);
    let final_name = if ext.is_empty() {
        safe_stem
    } else {
        format!("{safe_stem}.{ext}")
    };
    (true, final_name)
}

// MARK: - 单图分析与跨帧视频投票聚合入口

struct SingleFrameInput<'a> {
    blocks: &'a [OcrTextBlock],
    barcodes: &'a [BarcodeBox],
    has_qr_code: bool,
    grayscale_stddev: Option<f64>,
    source_kind: CaptureSourceKind,
    captured_epoch: u64,
    tz_offset_secs: Option<i32>,
    context: Option<&'a CaptureContext>,
    spoken_note: Option<&'a str>,
    original_filename: &'a str,
    style: CaptureNamingStyle,
}

fn analyze_single_frame(input: &SingleFrameInput<'_>) -> CaptureAnalysisResult {
    let cleaned_note = clean_spoken_note(input.spoken_note);
    let content_blocks: Vec<OcrTextBlock> = input
        .blocks
        .iter()
        .filter(|b| !is_system_chrome_block(b))
        .cloned()
        .collect();
    let rows = build_logical_rows(&content_blocks);
    let meaningful_rows: Vec<LogicalRow> = rows
        .iter()
        .filter(|r| !is_noise_line(&r.text))
        .cloned()
        .collect();

    let content_date = extract_content_date(&rows, input.captured_epoch, input.tz_offset_secs);
    let summary_text = build_summary(&meaningful_rows, cleaned_note.as_deref());

    let scene = classify_and_extract_title(
        &rows,
        &meaningful_rows,
        input.barcodes,
        input.has_qr_code,
        input.source_kind,
        input.context,
    );

    let app_name = input.context.and_then(|c| c.app_name.clone());
    let window_title = input.context.and_then(|c| c.window_title.clone());

    if let Some(note_title) = cleaned_note.filter(|s| !s.is_empty()) {
        let final_category = if scene.category == "截屏" {
            "截屏".to_string()
        } else {
            scene.category
        };
        let final_summary = if summary_text.is_empty() {
            note_title.clone()
        } else {
            summary_text
        };
        let final_conf = scene.confidence.max(0.88);
        let (should_rename, suggested_filename) = format_suggested_filename(
            &note_title,
            &final_category,
            content_date.as_deref(),
            input.captured_epoch,
            input.tz_offset_secs,
            final_conf,
            None,
            input.original_filename,
            input.style,
            input.source_kind,
        );
        return CaptureAnalysisResult {
            display_title: note_title,
            category: final_category,
            app_name,
            window_title,
            content_date,
            summary: final_summary,
            confidence: final_conf,
            should_rename,
            suggested_filename,
        };
    }

    let effective_char_count: usize = meaningful_rows.iter().map(|r| r.text.chars().count()).sum();
    if scene.confidence < RENAME_CONFIDENCE_THRESHOLD && effective_char_count < 4 {
        if let Some(stddev) = input.grayscale_stddev {
            if stddev < 5.5 {
                let orig_name = Path::new(input.original_filename)
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(input.original_filename)
                    .to_string();
                return CaptureAnalysisResult {
                    display_title: String::new(),
                    category: input.source_kind.default_category().to_string(),
                    app_name,
                    window_title,
                    content_date,
                    summary: String::new(),
                    confidence: 0.08,
                    should_rename: false,
                    suggested_filename: orig_name,
                };
            }
        }
    }

    let display_title = if scene.confidence >= RENAME_CONFIDENCE_THRESHOLD {
        scene.title.clone()
    } else {
        String::new()
    };
    let final_summary = if summary_text.is_empty() {
        scene.title
    } else {
        summary_text
    };
    let (should_rename, suggested_filename) = format_suggested_filename(
        &display_title,
        &scene.category,
        content_date.as_deref(),
        input.captured_epoch,
        input.tz_offset_secs,
        scene.confidence,
        None,
        input.original_filename,
        input.style,
        input.source_kind,
    );

    CaptureAnalysisResult {
        display_title,
        category: scene.category,
        app_name,
        window_title,
        content_date,
        summary: final_summary,
        confidence: scene.confidence,
        should_rename,
        suggested_filename,
    }
}

// MARK: - JSON 解析与 C ABI 业务入口

fn parse_context(val: Option<&JsonValue>) -> Option<CaptureContext> {
    let obj = val?;
    let raw_app = obj.get("app_name").and_then(JsonValue::as_str);
    let raw_title = obj.get("window_title").and_then(JsonValue::as_str);
    let app_name = clean_app_name(raw_app);
    let window_title = clean_window_title(raw_title, raw_app, app_name.as_deref());
    if app_name.is_none() && window_title.is_none() {
        None
    } else {
        Some(CaptureContext {
            app_name,
            window_title,
        })
    }
}

fn parse_blocks(val: Option<&JsonValue>) -> Vec<OcrTextBlock> {
    let Some(arr) = val.and_then(JsonValue::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            let text = item.get("text")?.as_str()?.trim().to_string();
            if text.is_empty() {
                return None;
            }
            let x = item.get("x").and_then(JsonValue::as_f64).unwrap_or(0.0);
            let y = item.get("y").and_then(JsonValue::as_f64).unwrap_or(0.0);
            let w = item.get("w").and_then(JsonValue::as_f64).unwrap_or(0.0);
            let h = item.get("h").and_then(JsonValue::as_f64).unwrap_or(0.0);
            let confidence = item
                .get("confidence")
                .and_then(JsonValue::as_f64)
                .unwrap_or(1.0)
                .clamp(0.0, 1.0);
            Some(OcrTextBlock {
                text,
                x,
                y,
                w,
                h,
                confidence,
            })
        })
        .collect()
}

fn parse_barcodes(val: Option<&JsonValue>) -> Vec<BarcodeBox> {
    let Some(arr) = val.and_then(JsonValue::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .map(|item| BarcodeBox {
            w: item.get("w").and_then(JsonValue::as_f64).unwrap_or(0.0),
            h: item.get("h").and_then(JsonValue::as_f64).unwrap_or(0.0),
            confidence: item
                .get("confidence")
                .and_then(JsonValue::as_f64)
                .unwrap_or(1.0),
        })
        .collect()
}

fn parse_image_stats(val: Option<&JsonValue>) -> ImageStats {
    ImageStats {
        grayscale_stddev: val
            .and_then(|v| v.get("grayscale_stddev"))
            .and_then(JsonValue::as_f64),
    }
}

fn resolve_captured_epoch(
    root: &JsonValue,
    original_filename: &str,
    tz_offset_secs: Option<i32>,
) -> u64 {
    if let Some(ep) = root.get("captured_epoch").and_then(JsonValue::as_u64) {
        if ep > 0 {
            return ep;
        }
    }
    if let Some(ep) = parse_date_from_filename(original_filename, tz_offset_secs) {
        return ep;
    }
    now_epoch_secs()
}

pub fn analyze_text_layout_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let original_filename = root
        .get("original_filename")
        .and_then(JsonValue::as_str)
        .unwrap_or("");
    let source_kind_hint = root.get("source_kind").and_then(JsonValue::as_str);
    let mode_hint = root.get("mode_hint").and_then(JsonValue::as_str);
    let source_kind = CaptureSourceKind::from_hints(original_filename, source_kind_hint, mode_hint);
    let tz_offset_secs = root
        .get("tz_offset_secs")
        .and_then(JsonValue::as_i64)
        .map(|v| v as i32);
    let captured_epoch = resolve_captured_epoch(&root, original_filename, tz_offset_secs);
    let style = CaptureNamingStyle::from_str_or_default(
        root.get("naming_style").and_then(JsonValue::as_str),
    );
    let context = parse_context(root.get("context"));
    let spoken_note = root.get("spoken_note").and_then(JsonValue::as_str);
    let stats = parse_image_stats(root.get("image_stats"));
    let has_qr_code = root
        .get("has_qr_code")
        .and_then(JsonValue::as_bool)
        .unwrap_or(false);
    let barcodes = parse_barcodes(root.get("barcodes"));
    let blocks = parse_blocks(root.get("blocks"));

    let result = analyze_single_frame(&SingleFrameInput {
        blocks: &blocks,
        barcodes: &barcodes,
        has_qr_code,
        grayscale_stddev: stats.grayscale_stddev,
        source_kind,
        captured_epoch,
        tz_offset_secs,
        context: context.as_ref(),
        spoken_note,
        original_filename,
        style,
    });
    Ok(result.to_json())
}

pub fn analyze_video_frames_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let original_filename = root
        .get("original_filename")
        .and_then(JsonValue::as_str)
        .unwrap_or("");
    let source_kind_hint = root
        .get("source_kind")
        .and_then(JsonValue::as_str)
        .or(Some("recording"));
    let mode_hint = root.get("mode_hint").and_then(JsonValue::as_str);
    let source_kind = CaptureSourceKind::from_hints(original_filename, source_kind_hint, mode_hint);
    let tz_offset_secs = root
        .get("tz_offset_secs")
        .and_then(JsonValue::as_i64)
        .map(|v| v as i32);
    let captured_epoch = resolve_captured_epoch(&root, original_filename, tz_offset_secs);
    let style = CaptureNamingStyle::from_str_or_default(
        root.get("naming_style").and_then(JsonValue::as_str),
    );
    let context = parse_context(root.get("context"));
    let frames = root
        .get("frames")
        .and_then(JsonValue::as_array)
        .ok_or_else(|| "视频分析输入缺少 frames 数组".to_string())?;

    let mut category_scores: BTreeMap<String, f64> = BTreeMap::new();
    let mut title_scores: BTreeMap<String, f64> = BTreeMap::new();
    let mut date_scores: BTreeMap<String, f64> = BTreeMap::new();
    let mut best_summary = String::new();
    let mut max_confidence = 0.0_f64;

    for frame in frames {
        let weight = frame
            .get("weight")
            .and_then(JsonValue::as_f64)
            .unwrap_or(1.0)
            .max(1.0);
        let blocks = parse_blocks(frame.get("blocks"));
        let barcodes = parse_barcodes(frame.get("barcodes"));
        let has_qr_code = frame
            .get("has_qr_code")
            .and_then(JsonValue::as_bool)
            .unwrap_or(false);
        let stats = parse_image_stats(frame.get("image_stats"));

        let r = analyze_single_frame(&SingleFrameInput {
            blocks: &blocks,
            barcodes: &barcodes,
            has_qr_code,
            grayscale_stddev: stats.grayscale_stddev,
            source_kind,
            captured_epoch,
            tz_offset_secs,
            context: context.as_ref(),
            spoken_note: None,
            original_filename,
            style,
        });

        max_confidence = max_confidence.max(r.confidence);
        let cat_weight = if r.category == "截屏" || r.category == "录屏" {
            weight * 0.4
        } else {
            weight * r.confidence.max(0.5)
        };
        *category_scores.entry(r.category).or_insert(0.0) += cat_weight;

        if !r.display_title.is_empty() && r.confidence >= RENAME_CONFIDENCE_THRESHOLD {
            *title_scores.entry(r.display_title).or_insert(0.0) += weight * r.confidence;
        }
        if let Some(d) = r.content_date.filter(|s| !s.is_empty()) {
            *date_scores.entry(d).or_insert(0.0) += weight;
        }
        if best_summary.is_empty() && !r.summary.is_empty() {
            best_summary = r.summary;
        } else if r.summary.chars().count() > best_summary.chars().count() && r.confidence >= 0.5 {
            best_summary = r.summary;
        }
    }

    let mut chosen_category = pick_top_scored(&category_scores)
        .unwrap_or_else(|| source_kind.default_category().to_string());
    if chosen_category == "截屏" {
        chosen_category = source_kind.default_category().to_string();
    }

    let mut chosen_title = pick_top_scored(&title_scores).unwrap_or_default();
    let chosen_date = pick_top_scored(&date_scores);
    let mut final_confidence = max_confidence;

    if chosen_title.is_empty() {
        if let Some(ref ctx) = context {
            let app = ctx.app_name.as_deref().unwrap_or("").trim();
            let win = ctx.window_title.as_deref().unwrap_or("").trim();
            if !app.is_empty() && !win.is_empty() {
                chosen_title = deduplicate_join(app, win);
                final_confidence = final_confidence.max(0.72);
            } else if !win.is_empty() {
                chosen_title = win.to_string();
                final_confidence = final_confidence.max(0.62);
            } else if !app.is_empty() {
                chosen_title = app.to_string();
                final_confidence = final_confidence.max(0.52);
            }
        }
    }

    let cleaned_final = sanitize_title(&chosen_title, 24);
    if final_confidence < RENAME_CONFIDENCE_THRESHOLD || cleaned_final.chars().count() < 2 {
        chosen_title.clear();
    }

    let (should_rename, suggested_filename) = format_suggested_filename(
        &chosen_title,
        &chosen_category,
        chosen_date.as_deref(),
        captured_epoch,
        tz_offset_secs,
        final_confidence,
        None,
        original_filename,
        style,
        source_kind,
    );

    let final_summary = if best_summary.is_empty() {
        chosen_title.clone()
    } else {
        best_summary
    };

    let result = CaptureAnalysisResult {
        display_title: chosen_title,
        category: chosen_category,
        app_name: context.as_ref().and_then(|c| c.app_name.clone()),
        window_title: context.as_ref().and_then(|c| c.window_title.clone()),
        content_date: chosen_date,
        summary: final_summary,
        confidence: final_confidence,
        should_rename,
        suggested_filename,
    };
    Ok(result.to_json())
}

fn pick_top_scored(scores: &BTreeMap<String, f64>) -> Option<String> {
    scores
        .iter()
        .max_by(|a, b| a.1.total_cmp(b.1))
        .map(|(k, _)| k.clone())
}

pub fn format_capture_filename_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let original_filename = root
        .get("original_filename")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "缺少 original_filename 参数".to_string())?;

    let style_raw = root
        .get("naming_style")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "缺少 naming_style 参数".to_string())?;
    let trimmed_style = style_raw.trim();
    if !is_valid_naming_style(trimmed_style) {
        return Err(format!(
            "不支持的命名风格 \"{trimmed_style}\"，可选 date_first / kind_first / content_date_first"
        ));
    }
    let style = CaptureNamingStyle::from_str_or_default(Some(trimmed_style));

    let source_kind = CaptureSourceKind::from_hints(
        original_filename,
        root.get("source_kind").and_then(JsonValue::as_str),
        root.get("mode_hint").and_then(JsonValue::as_str),
    );
    let tz_offset_secs = root
        .get("tz_offset_secs")
        .and_then(JsonValue::as_i64)
        .map(|v| v as i32);
    let captured_epoch = resolve_captured_epoch(&root, original_filename, tz_offset_secs);

    let analysis_obj = root.get("analysis").unwrap_or(&root);
    let display_title = analysis_obj
        .get("display_title")
        .and_then(JsonValue::as_str)
        .unwrap_or("");
    let category = analysis_obj
        .get("category")
        .and_then(JsonValue::as_str)
        .unwrap_or_else(|| source_kind.default_category());
    let content_date = analysis_obj
        .get("content_date")
        .and_then(JsonValue::as_str);
    let confidence = analysis_obj
        .get("confidence")
        .and_then(JsonValue::as_f64)
        .unwrap_or(1.0);
    let should_rename_override = analysis_obj
        .get("should_rename")
        .and_then(JsonValue::as_bool);

    let (should_rename, suggested_filename) = format_suggested_filename(
        display_title,
        category,
        content_date,
        captured_epoch,
        tz_offset_secs,
        confidence,
        should_rename_override,
        original_filename,
        style,
        source_kind,
    );

    Ok(format!(
        "{{\"ok\":true,\"should_rename\":{},\"suggested_filename\":{}}}",
        should_rename,
        json_str(&suggested_filename),
    ))
}
