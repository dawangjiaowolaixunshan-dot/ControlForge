use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use crate::config::is_valid_naming_style;
use crate::json::{json_f64, json_opt_str, json_str, parse_json, JsonValue};
use crate::platform::{datetime_to_epoch_secs, epoch_to_local_datetime, is_valid_calendar_date, now_epoch_secs, DateTimeParts};

fn json_opt_i64(input: Option<i64>) -> String {
    input.map(|v| v.to_string()).unwrap_or_else(|| "null".into())
}

const RENAME_CONFIDENCE_THRESHOLD: f64 = 0.35;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CaptureContext { pub app_name: Option<String>, pub window_title: Option<String> }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureSourceKind { Screenshot, Recording, SysaudioRecording, VoiceAnnotated }

impl CaptureSourceKind {
    pub fn from_hints(orig: &str, kind_hint: Option<&str>, mode_hint: Option<&str>) -> Self {
        let ext = Path::new(orig).extension().and_then(|s| s.to_str()).map(str::to_ascii_lowercase).unwrap_or_default();
        let is_video = matches!(ext.as_str(), "mov" | "mp4" | "m4v");
        let sysaudio = mode_hint.is_some_and(|m| m.to_ascii_lowercase().contains("sysaudio")) || orig.starts_with("内录");
        let voice = mode_hint == Some("voice_annotated") || orig.starts_with("口播");
        match kind_hint.map(str::trim).filter(|s| !s.is_empty()) {
            Some("sysaudio_recording" | "sysaudioRecording") => return Self::SysaudioRecording,
            Some("voice_annotated" | "voiceAnnotated") => return Self::VoiceAnnotated,
            Some("recording") => return if sysaudio { Self::SysaudioRecording } else { Self::Recording },
            Some("screenshot") => return if voice { Self::VoiceAnnotated } else { Self::Screenshot },
            _ => {}
        }
        if is_video { if sysaudio { Self::SysaudioRecording } else { Self::Recording } }
        else if voice { Self::VoiceAnnotated } else { Self::Screenshot }
    }
    pub fn default_category(self) -> &'static str {
        match self { Self::Screenshot | Self::VoiceAnnotated => "截屏", Self::Recording | Self::SysaudioRecording => "录屏" }
    }
    pub fn kind_prefix(self) -> &'static str {
        match self { Self::Screenshot => "截屏", Self::Recording => "录屏", Self::SysaudioRecording => "内录", Self::VoiceAnnotated => "口播" }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureNamingStyle { DateFirst, KindFirst, ContentDateFirst }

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
pub struct OcrTextBlock { pub text: String, pub x: f64, pub y: f64, pub w: f64, pub h: f64, pub confidence: f64 }
impl OcrTextBlock {
    pub fn max_y(&self) -> f64 { self.y + self.h }
    pub fn mid_y(&self) -> f64 { self.y + self.h * 0.5 }
}

#[derive(Debug, Clone, PartialEq)]
pub struct SensitiveBox {
    pub kind: String,
    pub label: String,
    pub masked_preview: String,
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
    pub block_index: usize,
    pub char_start: usize,
    pub char_end: usize,
}

impl SensitiveBox {
    pub fn to_json(&self) -> String {
        format!(
            "{{\"kind\":{},\"label\":{},\"masked_preview\":{},\"x\":{},\"y\":{},\"w\":{},\"h\":{},\"block_index\":{},\"char_start\":{},\"char_end\":{}}}",
            json_str(&self.kind), json_str(&self.label), json_str(&self.masked_preview),
            json_f64(self.x), json_f64(self.y), json_f64(self.w), json_f64(self.h),
            self.block_index, self.char_start, self.char_end,
        )
    }
}

#[derive(Debug, Clone)]
pub struct BarcodeBox { pub w: f64, pub h: f64, pub confidence: f64 }

#[derive(Debug, Clone)]
pub struct LogicalRow { pub text: String, pub mid_y: f64, pub max_height: f64, pub avg_confidence: f64 }

#[derive(Debug, Clone)]
pub struct CaptureAnalysisResult {
    pub display_title: String, pub category: String, pub app_name: Option<String>, pub window_title: Option<String>,
    pub content_date: Option<String>, pub summary: String, pub confidence: f64, pub should_rename: bool, pub suggested_filename: String,
    pub sensitive_boxes: Vec<SensitiveBox>, pub ocr_text: String, pub amount_cents: Option<i64>, pub invoice_no: Option<String>,
}
impl CaptureAnalysisResult {
    pub fn to_json(&self) -> String {
        let boxes = self.sensitive_boxes.iter().map(SensitiveBox::to_json).collect::<Vec<_>>().join(",");
        format!(
            "{{\"ok\":true,\"category\":{},\"display_title\":{},\"content_date\":{},\"app_name\":{},\"window_title\":{},\"summary\":{},\"confidence\":{},\"should_rename\":{},\"suggested_filename\":{},\"sensitive_boxes\":[{boxes}],\"ocr_text\":{},\"amount_cents\":{},\"invoice_no\":{}}}",
            json_str(&self.category), json_str(&self.display_title), json_opt_str(self.content_date.as_deref()),
            json_opt_str(self.app_name.as_deref()), json_opt_str(self.window_title.as_deref()),
            json_str(&self.summary), json_f64(self.confidence), self.should_rename, json_str(&self.suggested_filename),
            json_str(&self.ocr_text), json_opt_i64(self.amount_cents), json_opt_str(self.invoice_no.as_deref()),
        )
    }
}

// MARK: - 上下文清洗

pub fn clean_app_name(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() { return None; }
    let no_ext = trimmed.strip_suffix(".exe").or_else(|| trimmed.strip_suffix(".EXE")).unwrap_or(trimmed);
    let mapped = match no_ext.to_ascii_lowercase().as_str() {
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
    Some(mapped.unwrap_or(no_ext).into())
}

const DIRTY_TITLE_TOKENS: &[&str] = &["(未保存)", "（未保存）", "(Edited)", "[Edited]", " — 已编辑", " - Edited", " - 已修改"];
const TITLE_SUFFIXES: &[&str] = &[
    " - Google Chrome", " — Google Chrome", " - Chromium", " — Safari", " - Safari",
    " - Visual Studio Code", " — Visual Studio Code", " - Cursor", " — Cursor",
    " - Microsoft Edge", " — Microsoft Edge", " - Arc", " — Arc",
    " - Firefox", " — Firefox", " — Mozilla Firefox", " - WPS Office", " — WPS Office",
    " — 访达", " - Finder", " - Xcode", " - Terminal", " - iTerm2",
    " - 微信", " - 企业微信", " - 钉钉", " - 飞书", " - Slack", " - Telegram",
    " - QQ", " - Notion", " - Obsidian", " - Preview", " - 预览",
];

pub fn clean_window_title(raw: Option<&str>, raw_owner: Option<&str>, cleaned_app: Option<&str>) -> Option<String> {
    let mut title = raw?.trim().to_string();
    if title.is_empty() { return None; }
    loop {
        let next = strip_unread_prefix(title.trim_start());
        if next == title { break; }
        title = next;
    }
    for tok in DIRTY_TITLE_TOKENS { if title.contains(tok) { title = title.replace(tok, ""); } }
    for suf in TITLE_SUFFIXES { if let Some(p) = title.strip_suffix(suf) { title = p.into(); break; } }
    for cand in [raw_owner, cleaned_app].into_iter().flatten() {
        for sep in [" - ", " — ", " | "] {
            if let Some(p) = title.strip_suffix(&format!("{sep}{cand}")) { title = p.into(); }
        }
    }
    let final_t = title.trim();
    if final_t.is_empty() || cleaned_app.is_some_and(|a| final_t.eq_ignore_ascii_case(a)) || raw_owner.is_some_and(|o| final_t.eq_ignore_ascii_case(o)) {
        return None;
    }
    Some(final_t.into())
}

fn strip_unread_prefix(s: &str) -> String {
    let chars: Vec<char> = s.chars().collect();
    if chars.is_empty() { return String::new(); }
    if matches!(chars[0], '(' | '[') && chars.len() >= 3 {
        let close = if chars[0] == '(' { ')' } else { ']' };
        let mut i = 1;
        while i < chars.len() && chars[i].is_ascii_digit() { i += 1; }
        if i > 1 && chars.get(i) == Some(&close) { return chars[i + 1..].iter().collect::<String>().trim_start().into(); }
    }
    if chars[0] == '（' {
        let mut i = 1;
        while i < chars.len() && chars[i].is_ascii_digit() { i += 1; }
        if i > 1 {
            let tail: String = chars[i..].iter().collect();
            if let Some(rest) = tail.strip_prefix("条未读）").or_else(|| tail.strip_prefix("未读）")) { return rest.trim_start().into(); }
        }
    }
    if matches!(chars[0], '●' | '•' | '▪' | '▫' | '◆' | '◇') { return chars[1..].iter().collect::<String>().trim_start().into(); }
    if let Some(rest) = s.strip_prefix("[*]") { return rest.trim_start().into(); }
    s.into()
}

// MARK: - 版面过滤、行聚类与噪声黑名单

pub fn is_system_chrome_block(b: &OcrTextBlock) -> bool {
    (b.y > 0.955 && b.h < 0.045) || (b.max_y() < 0.030 && b.h < 0.035)
}

pub fn build_logical_rows(blocks: &[OcrTextBlock]) -> Vec<LogicalRow> {
    let mut valid: Vec<OcrTextBlock> = blocks.iter().filter(|b| !b.text.trim().is_empty()).cloned().collect();
    valid.sort_by(|a, b| b.mid_y().total_cmp(&a.mid_y()).then_with(|| a.x.total_cmp(&b.x)));
    let mut groups: Vec<Vec<OcrTextBlock>> = Vec::new();
    for b in valid {
        if let Some(last) = groups.last_mut().filter(|g| {
            g.first().is_some_and(|a| (a.mid_y() - b.mid_y()).abs() <= 0.018_f64.max(a.h.max(b.h) * 0.55))
        }) {
            last.push(b);
        } else {
            groups.push(vec![b]);
        }
    }
    let mut rows: Vec<LogicalRow> = Vec::new();
    for mut g in groups {
        g.sort_by(|a, b| a.x.total_cmp(&b.x));
        let mut sub_groups: Vec<Vec<OcrTextBlock>> = Vec::new();
        for b in g {
            let split = sub_groups
                .last()
                .and_then(|sg| sg.last())
                .is_some_and(|prev| {
                    let gap = b.x - (prev.x + prev.w);
                    prev.w > 0.0 && gap > prev.h.max(b.h) * 2.2
                });
            if split {
                sub_groups.push(vec![b]);
            } else if let Some(last) = sub_groups.last_mut() {
                last.push(b);
            } else {
                sub_groups.push(vec![b]);
            }
        }
        for sg in sub_groups {
            let n = sg.len() as f64;
            rows.push(LogicalRow {
                text: sg.iter().map(|b| b.text.trim()).filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" "),
                mid_y: sg.iter().map(OcrTextBlock::mid_y).sum::<f64>() / n,
                max_height: sg.iter().map(|b| b.h).fold(0.0_f64, f64::max),
                avg_confidence: sg.iter().map(|b| b.confidence).sum::<f64>() / n,
            });
        }
    }
    rows.sort_by(|a, b| b.mid_y.total_cmp(&a.mid_y));
    rows
}

const NOISE_WORDS: &[&str] = &[
    "确定", "取消", "返回", "保存", "搜索", "登录", "注册", "更多", "编辑", "删除", "关闭", "设置",
    "首页", "全部", "分享", "复制", "下载", "刷新", "提交", "下一步", "上一步", "跳过", "完成",
    "打开", "新建", "同意", "拒绝", "帮助", "窗口", "前往", "显示", "文件", "ok", "cancel", "back",
    "save", "search", "login", "sign in", "register", "more", "edit", "delete", "close",
    "settings", "home", "all", "share", "copy", "download", "refresh", "submit", "next",
    "previous", "skip", "done", "open", "new", "agree", "reject", "help", "window", "go", "view", "file",
];

pub fn is_noise_line(raw: &str) -> bool {
    let t = raw.trim();
    if t.chars().count() <= 1 { return true; }
    let low = t.to_lowercase();
    if NOISE_WORDS.contains(&low.as_str()) || low.starts_with("http://") || low.starts_with("https://") || low.starts_with("www.") { return true; }
    if low.strip_suffix('%').is_some_and(|n| !n.is_empty() && n.len() <= 3 && n.chars().all(|c| c.is_ascii_digit())) { return true; }
    let clock_parts: Vec<&str> = low.split(':').collect();
    if matches!(clock_parts.len(), 2 | 3)
        && (1..=2).contains(&clock_parts[0].len()) && clock_parts[0].chars().all(|c| c.is_ascii_digit())
        && clock_parts[1].len() == 2 && clock_parts[1].chars().all(|c| c.is_ascii_digit())
        && (clock_parts.len() == 2 || (clock_parts[2].len() == 2 && clock_parts[2].chars().all(|c| c.is_ascii_digit())))
    { return true; }
    !t.chars().any(|c| c.is_alphabetic() || ('\u{4E00}'..='\u{9FFF}').contains(&c))
}

// MARK: - 双轨日期提取与文件名时间戳解析

fn scan_digits(c: &[char], s: usize) -> Option<usize> {
    let mut p = s;
    while p < c.len() && c[p].is_ascii_digit() { p += 1; }
    (p > s).then_some(p)
}
fn parse_u32(c: &[char], s: usize, e: usize) -> Option<u32> { c[s..e].iter().collect::<String>().parse().ok() }
fn skip_ws(c: &[char], mut p: usize) -> usize { while p < c.len() && c[p].is_whitespace() { p += 1; } p }
fn overlaps(s: usize, e: usize, occ: &[(usize, usize)]) -> bool { occ.iter().any(|&(a, b)| s < b && e > a) }

fn match_dotted(c: &[char], s: usize, min_d: usize, max_d: usize) -> Option<usize> {
    let mut p = scan_digits(c, s)?;
    let mut dots = 0;
    while p < c.len() && c[p] == '.' && dots < max_d {
        let Some(ne) = scan_digits(c, p + 1) else { break };
        dots += 1; p = ne;
    }
    (dots >= min_d).then_some(p)
}

fn mask_non_date_numbers(input: &str) -> String {
    let mut c: Vec<char> = input.chars().collect();
    let (n, mut i) = (c.len(), 0);
    while i < n {
        if i + 2 <= n && c[i] == '版' && c[i + 1] == '本' {
            if let Some(end) = match_dotted(&c, skip_ws(&c, i + 2), 1, 3) { c[i..end].fill(' '); i = end; continue; }
        }
        let prev_word = i > 0 && (c[i - 1].is_ascii_alphanumeric() || c[i - 1] == '_');
        if !prev_word && matches!(c[i], 'v' | 'V') {
            let low: String = c[i..].iter().take(7).collect::<String>().to_ascii_lowercase();
            let adv = if low.starts_with("version") { 7 } else if low.starts_with("ver") { 3 } else { 1 };
            let mut j = i + adv;
            if c.get(j) == Some(&'.') { j += 1; }
            if let Some(end) = match_dotted(&c, skip_ws(&c, j), 1, 3).filter(|&e| !c.get(e).is_some_and(|ch| ch.is_ascii_alphanumeric() || *ch == '_')) {
                c[i..end].fill(' '); i = end; continue;
            }
        }
        if c[i].is_ascii_digit() && !(i > 0 && c[i - 1].is_ascii_digit()) {
            // 分辨率
            if let Some(e1) = scan_digits(&c, i).filter(|&e| (3..=4).contains(&(e - i))) {
                let sep = skip_ws(&c, e1);
                if c.get(sep).is_some_and(|ch| matches!(ch, 'x' | 'X' | '×' | '*')) {
                    let s2 = skip_ws(&c, sep + 1);
                    if let Some(e2) = scan_digits(&c, s2).filter(|&e| (3..=4).contains(&(e - s2)) && !c.get(e).is_some_and(|ch| ch.is_ascii_digit())) {
                        c[i..e2].fill(' '); i = e2; continue;
                    }
                }
            }
            // IPv4
            if !(i > 0 && (c[i - 1].is_ascii_digit() || c[i - 1] == '.')) {
                let mut pos = i;
                let mut ok = true;
                for seg in 0..4 {
                    if let Some(e) = scan_digits(&c, pos).filter(|&e| (1..=3).contains(&(e - pos)) && parse_u32(&c, pos, e).is_some_and(|v| v <= 255)) {
                        pos = e;
                        if seg < 3 { if c.get(pos) == Some(&'.') { pos += 1; } else { ok = false; break; } }
                    } else { ok = false; break; }
                }
                if ok && !c.get(pos).is_some_and(|ch| ch.is_ascii_digit() || *ch == '.') {
                    c[i..pos].fill(' '); i = pos; continue;
                }
            }
            // >= 9 位长数字
            let end = scan_digits(&c, i).unwrap_or(i + 1);
            if end - i >= 9 { c[i..end].fill(' '); }
            i = end; continue;
        }
        i += 1;
    }
    c.into_iter().collect()
}

fn trailing_hhmm(c: &[char], s: usize) -> Option<(u32, u32, usize)> {
    let mut p = s;
    while p < c.len() && matches!(c[p], ' ' | '\t' | 'T') { p += 1; }
    if p == s { return None; }
    let he = scan_digits(c, p).filter(|&e| (1..=2).contains(&(e - p)))?;
    let hh = parse_u32(c, p, he).filter(|&v| v < 24)?;
    if c.get(he) != Some(&':') { return None; }
    let me = scan_digits(c, he + 1).filter(|&e| e - (he + 1) == 2)?;
    let mm = parse_u32(c, he + 1, me).filter(|&v| v < 60)?;
    let mut end = me;
    if end + 3 <= c.len() && c[end] == ':' && c[end + 1].is_ascii_digit() && c[end + 2].is_ascii_digit() && parse_u32(c, end + 1, end + 3).is_some_and(|ss| ss < 60) {
        end += 3;
    }
    (!c.get(end).is_some_and(|ch| ch.is_ascii_digit())).then_some((hh, mm, end))
}

pub fn extract_content_date(rows: &[LogicalRow], reference_epoch: u64, tz_offset_secs: Option<i32>) -> Option<String> {
    let ref_year = epoch_to_local_datetime(reference_epoch as i64, tz_offset_secs).year;
    let max_year = epoch_to_local_datetime(now_epoch_secs() as i64, tz_offset_secs).year.max(ref_year) + 10;
    const HIGH_KW: &[(&str, i32)] = &[
        ("开票日期", 85), ("发票日期", 85), ("付款时间", 80), ("交易时间", 80), ("支付时间", 80),
        ("下单时间", 80), ("成交时间", 78), ("发生时间", 75), ("会议时间", 70), ("签署日期", 70),
        ("截止日期", 65), ("截止时间", 65), ("截止", 60), ("发布于", 60), ("日期", 45), ("时间", 40),
    ];
    const TIME_KW: &[&str] = &["付款时间", "交易时间", "支付时间", "下单时间", "成交时间", "发生时间", "会议时间"];
    const PENALTY_KW: &[&str] = &["成立于", "成立时间", "copyright", "版权", "©", "注册日期", "营业执照", "icp", "备案"];
    const EN_MONTHS: &[(&str, u32)] = &[
        ("january", 1), ("jan", 1), ("february", 2), ("feb", 2), ("march", 3), ("mar", 3),
        ("april", 4), ("apr", 4), ("may", 5), ("june", 6), ("jun", 6), ("july", 7), ("jul", 7),
        ("august", 8), ("aug", 8), ("september", 9), ("sep", 9), ("sept", 9),
        ("october", 10), ("oct", 10), ("november", 11), ("nov", 11), ("december", 12), ("dec", 12),
    ];

    let mut best: Option<(i32, String)> = None;
    let mut offer = |score: i32, fmt: String| {
        if score >= 20 && best.as_ref().is_none_or(|(s, _)| score > *s) { best = Some((score, fmt)); }
    };

    for (idx, row) in rows.iter().enumerate() {
        let low = row.text.to_lowercase();
        let win = format!("{} {}", if idx > 0 { &rows[idx - 1].text } else { "" }, row.text).to_lowercase();
        let bonus = HIGH_KW.iter().filter(|(k, _)| win.contains(k)).map(|(_, w)| *w).max().unwrap_or(0);
        let wants_time = TIME_KW.iter().any(|k| win.contains(k));
        let penalty: i32 = PENALTY_KW.iter().filter(|k| low.contains(*k)).count() as i32 * 120;
        let c: Vec<char> = mask_non_date_numbers(&row.text).chars().collect();
        let (n, mut occ) = (c.len(), Vec::<(usize, usize)>::new());

        // 1. 完整 yyyy[-/./年]M[-/./月]d[日]
        let mut i = 0;
        while i + 8 <= n {
            if !(i > 0 && c[i - 1].is_ascii_digit())
                && (((c[i] == '1' && c[i + 1] == '9' && c[i + 2] == '9') || (c[i] == '2' && c[i + 1] == '0' && c[i + 2].is_ascii_digit())) && c[i + 3].is_ascii_digit())
            {
                let y = parse_u32(&c, i, i + 4).unwrap_or(0) as i32;
                let p = skip_ws(&c, i + 4);
                if c.get(p).is_some_and(|ch| matches!(ch, '-' | '/' | '.' | '年')) {
                    let ms = skip_ws(&c, p + 1);
                    if let Some(me) = scan_digits(&c, ms).filter(|&e| (1..=2).contains(&(e - ms))) {
                        let mo = parse_u32(&c, ms, me).unwrap_or(0);
                        let p2 = skip_ws(&c, me);
                        if c.get(p2).is_some_and(|ch| matches!(ch, '-' | '/' | '.' | '月')) {
                            let ds = skip_ws(&c, p2 + 1);
                            if let Some(de) = scan_digits(&c, ds).filter(|&e| (1..=2).contains(&(e - ds))) {
                                let d = parse_u32(&c, ds, de).unwrap_or(0);
                                let mut end = de;
                                let pd = skip_ws(&c, end);
                                if c.get(pd) == Some(&'日') { end = pd + 1; }
                                if !c.get(end).is_some_and(|ch| ch.is_ascii_digit()) && (1990..=max_year).contains(&y) && is_valid_calendar_date(y, mo, d) {
                                    let mut fmt = format!("{y:04}-{mo:02}-{d:02}");
                                    if let Some((hh, mm, te)) = trailing_hhmm(&c, end) { end = te; if wants_time { fmt.push_str(&format!(" {hh:02}:{mm:02}")); } }
                                    occ.push((i, end)); offer(30 + bonus - penalty, fmt); i = end; continue;
                                }
                            }
                        }
                    }
                }
            }
            i += 1;
        }
        // 2. M月d日
        let mut i = 0;
        while i + 4 <= n {
            if !(i > 0 && c[i - 1].is_ascii_digit()) {
                if let Some(me) = scan_digits(&c, i).filter(|&e| (1..=2).contains(&(e - i))) {
                    let mo = parse_u32(&c, i, me).unwrap_or(0);
                    let p = skip_ws(&c, me);
                    if c.get(p) == Some(&'月') {
                        let ds = skip_ws(&c, p + 1);
                        if let Some(de) = scan_digits(&c, ds).filter(|&e| (1..=2).contains(&(e - ds))) {
                            let d = parse_u32(&c, ds, de).unwrap_or(0);
                            let p2 = skip_ws(&c, de);
                            if c.get(p2) == Some(&'日') && !c.get(p2 + 1).is_some_and(|ch| ch.is_ascii_digit()) && !overlaps(i, p2 + 1, &occ)
                                && (1990..=max_year).contains(&ref_year) && is_valid_calendar_date(ref_year, mo, d)
                            {
                                let mut end = p2 + 1;
                                let mut fmt = format!("{ref_year:04}-{mo:02}-{d:02}");
                                if let Some((hh, mm, te)) = trailing_hhmm(&c, end) { end = te; if wants_time { fmt.push_str(&format!(" {hh:02}:{mm:02}")); } }
                                occ.push((i, end)); offer(18 + bonus - penalty, fmt); i = end; continue;
                            }
                        }
                    }
                }
            }
            i += 1;
        }
        // 3. 英文月份 Dec 7, 2026
        let mut i = 0;
        while i < n {
            if !c[i].is_ascii_alphabetic() || (i > 0 && c[i - 1].is_ascii_alphabetic()) { i += 1; continue; }
            let mut we = i;
            while we < n && c[we].is_ascii_alphabetic() { we += 1; }
            let word = c[i..we].iter().collect::<String>().to_ascii_lowercase();
            if let Some(&(_, mo)) = EN_MONTHS.iter().find(|(nm, _)| *nm == word) {
                let mut p = we + usize::from(c.get(we) == Some(&'.'));
                while c.get(p) == Some(&' ') { p += 1; }
                if let Some(de) = scan_digits(&c, p).filter(|&e| (1..=2).contains(&(e - p))) {
                    let d = parse_u32(&c, p, de).unwrap_or(0);
                    let mut py = de + usize::from(c.get(de) == Some(&','));
                    while c.get(py) == Some(&' ') { py += 1; }
                    if let Some(ye) = scan_digits(&c, py).filter(|&e| e - py == 4 && !c.get(e).is_some_and(|ch| ch.is_ascii_digit())) {
                        let y = parse_u32(&c, py, ye).unwrap_or(0) as i32;
                        if !overlaps(i, ye, &occ) && (1990..=max_year).contains(&y) && is_valid_calendar_date(y, mo, d) {
                            offer(20 + bonus - penalty, format!("{y:04}-{mo:02}-{d:02}")); i = ye; continue;
                        }
                    }
                }
            }
            i = we;
        }
    }
    best.map(|(_, s)| s)
}

pub fn parse_date_from_filename(stem_or_name: &str, tz_offset_secs: Option<i32>) -> Option<u64> {
    let stem = Path::new(stem_or_name).file_stem().and_then(|s| s.to_str()).unwrap_or(stem_or_name);
    let c: Vec<char> = stem.chars().collect();
    let (n, offset) = (c.len(), tz_offset_secs.unwrap_or(0));
    let y4 = |i: usize| (i + 4 <= n && c[i..i + 4].iter().all(|ch| ch.is_ascii_digit())).then(|| parse_u32(&c, i, i + 4)).flatten().map(|v| v as i32).filter(|y| (1990..=2100).contains(y));
    let d2 = |i: usize| (i + 2 <= n && c[i].is_ascii_digit() && c[i + 1].is_ascii_digit()).then(|| parse_u32(&c, i, i + 2)).flatten();
    let opt_sep = |i: usize, pred: fn(char) -> bool| i + usize::from(c.get(i).is_some_and(|&ch| pred(ch)));
    let valid_end = |end: usize| !c.get(end).is_some_and(|ch| ch.is_ascii_digit());
    let to_ep = |y, mo, d, hh, mm, ss| (is_valid_calendar_date(y, mo, d) && hh < 24 && mm < 60 && ss < 60).then(|| datetime_to_epoch_secs(DateTimeParts { year: y, month: mo, day: d, hour: hh, minute: mm, second: ss }, offset)).flatten().filter(|&e| e >= 0).map(|e| e as u64);

    let is_dsep = |ch: char| matches!(ch, '-' | '_' | '.' | '年');
    let is_msep = |ch: char| matches!(ch, '-' | '_' | '.' | '月');
    let is_tsep = |ch: char| matches!(ch, '.' | ':' | '_' | '-');
    let is_dtsep = |ch: char| matches!(ch, ' ' | 'T' | '.' | '_' | '-');

    for mode in 0..4 {
        for i in 0..n {
            if i > 0 && c[i - 1].is_ascii_digit() { continue; }
            let Some(y) = y4(i) else { continue };
            let res = match mode {
                0 => { // 6 段
                    let p = opt_sep(i + 4, is_dsep);
                    d2(p).and_then(|mo| {
                        let p = opt_sep(p + 2, is_msep);
                        d2(p).and_then(|d| {
                            let p = opt_sep(opt_sep(p + 2, |ch| ch == '日'), is_dtsep);
                            d2(p).and_then(|hh| {
                                let p = opt_sep(p + 2, is_tsep);
                                d2(p).and_then(|mm| {
                                    let p = opt_sep(p + 2, is_tsep);
                                    d2(p).filter(|_| valid_end(p + 2)).and_then(|ss| to_ep(y, mo, d, hh, mm, ss))
                                })
                            })
                        })
                    })
                }
                1 => { // 5 段带分隔
                    (c.get(i + 4).is_some_and(|&ch| is_dsep(ch))).then(|| d2(i + 5)).flatten().and_then(|mo| {
                        (c.get(i + 7).is_some_and(|&ch| is_msep(ch))).then(|| d2(i + 8)).flatten().and_then(|d| {
                            let mut p = opt_sep(i + 10, |ch| ch == '日');
                            let s0 = p; while c.get(p).is_some_and(|&ch| is_dtsep(ch)) { p += 1; }
                            (p > s0).then(|| d2(p)).flatten().and_then(|hh| {
                                let p = opt_sep(p + 2, is_tsep);
                                d2(p).filter(|_| valid_end(p + 2)).and_then(|mm| to_ep(y, mo, d, hh, mm, 0))
                            })
                        })
                    })
                }
                2 => { // 紧凑 yyyyMMdd_HHmm
                    (i + 13 <= n && matches!(c[i + 8], '_' | '-') && valid_end(i + 13)).then(|| {
                        Some((d2(i + 4)?, d2(i + 6)?, d2(i + 9)?, d2(i + 11)?))
                    }).flatten().and_then(|(mo, d, hh, mm)| to_ep(y, mo, d, hh, mm, 0))
                }
                _ => { // 3 段仅日期
                    (c.get(i + 4).is_some_and(|&ch| is_dsep(ch))).then(|| d2(i + 5)).flatten().and_then(|mo| {
                        (c.get(i + 7).is_some_and(|&ch| is_msep(ch))).then(|| d2(i + 8)).flatten().and_then(|d| {
                            let end = opt_sep(i + 10, |ch| ch == '日');
                            valid_end(end).then(|| to_ep(y, mo, d, 0, 0, 0)).flatten()
                        })
                    })
                }
            };
            if res.is_some() { return res; }
        }
    }
    None
}

// MARK: - 10 类中文场景识别与标题提取

struct SceneDecision { category: String, title: String, confidence: f64 }

fn classify_and_extract_title(
    rows: &[LogicalRow], meaningful: &[LogicalRow], barcodes: &[BarcodeBox], has_qr: bool,
    kind: CaptureSourceKind, ctx: Option<&CaptureContext>,
) -> SceneDecision {
    let full = rows.iter().map(|r| r.text.as_str()).collect::<Vec<_>>().join("\n");
    let low = full.to_lowercase();
    let app = ctx.and_then(|c| c.app_name.as_deref()).unwrap_or("");
    let win = ctx.and_then(|c| c.window_title.as_deref()).unwrap_or("");
    let hits = |kws: &[&str]| kws.iter().filter(|k| full.contains(*k)).count();

    if hits(&["电子发票", "增值税", "普通发票", "专用发票", "发票代码", "发票号码", "开票日期", "价税合计", "销售方", "购买方", "纳税人识别号", "税额"]) >= 2
        || ["电子发票", "价税合计", "增值税专用发票", "增值税普通发票"].iter().any(|k| full.contains(k))
    { return SceneDecision { category: "发票".into(), title: extract_invoice_title(rows, &full), confidence: 0.90 }; }

    if hits(&["付款成功", "支付成功", "转账成功", "账单详情", "交易单号", "商户单号", "收款方", "付款时间", "支付时间", "交易时间", "微信支付", "支付宝", "实付金额"]) >= 2
        || ["付款成功", "支付成功", "账单详情"].iter().any(|k| full.contains(k))
    { return SceneDecision { category: "付款".into(), title: extract_payment_title(rows, &full), confidence: 0.88 }; }

    if hits(&["订单详情", "订单编号", "下单时间", "确认收货", "待付款", "已发货", "实付款", "订单金额"]) >= 2 || full.contains("订单详情")
    { return SceneDecision { category: "订单".into(), title: extract_order_title(rows, &full), confidence: 0.85 }; }

    if let Some(err_t) = detect_error_headline(meaningful) {
        return SceneDecision { category: "报错".into(), title: err_t, confidence: 0.86 };
    }

    const CHAT_APPS: &[&str] = &["微信", "企微", "企业微信", "钉钉", "飞书", "QQ", "Slack", "Telegram", "Discord", "信息", "Messages"];
    if CHAT_APPS.contains(&app) || ["按Enter发送", "发送(S)", "聊天记录"].iter().any(|k| full.contains(k)) {
        let a = if !app.is_empty() { app } else if full.contains("企业微信") { "企微" } else if full.contains("微信") { "微信" } else if full.contains("钉钉") { "钉钉" } else if full.contains("飞书") { "飞书" } else { "聊天" };
        let peer = extract_chat_peer(win, meaningful, a);
        let title = deduplicate_join(a, &peer);
        return SceneDecision { category: "聊天".into(), confidence: if title.is_empty() { 0.30 } else { 0.82 }, title };
    }

    const CODE_APPS: &[&str] = &["VSCode", "Visual Studio Code", "Xcode", "Cursor", "IntelliJ IDEA", "PyCharm", "WebStorm", "Sublime Text", "终端", "Terminal", "iTerm2", "Warp", "Ghostty", "Windows Terminal", "PowerShell"];
    let code_file = extract_code_filename(&full);
    let code_cue = code_file.is_some() || ["func ", "struct ", "pub fn ", "import Foundation"].iter().any(|k| full.contains(k));
    if CODE_APPS.contains(&app) || (code_cue && meaningful.len() >= 2) {
        let target = if !win.is_empty() { win.into() } else { code_file.or_else(|| best_scored_title(meaningful)).unwrap_or_default() };
        let title = deduplicate_join(if app.is_empty() { "代码" } else { app }, &target);
        return SceneDecision { category: "代码".into(), confidence: if title.is_empty() { 0.30 } else { 0.80 }, title };
    }

    let valid_bc: Vec<&BarcodeBox> = barcodes.iter().filter(|b| b.confidence >= 0.35).collect();
    let max_area = valid_bc.iter().map(|b| b.w * b.h).fold(0.0_f64, f64::max);
    let eff_chars: usize = meaningful.iter().map(|r| r.text.chars().count()).sum();
    if (has_qr && (valid_bc.is_empty() || max_area >= 0.035 || eff_chars < 40)) || (!valid_bc.is_empty() && (max_area >= 0.035 || eff_chars < 12)) {
        let lbl = best_scored_title(meaningful).unwrap_or_default();
        let title = if lbl.is_empty() { "二维码".into() } else if lbl.contains('码') { lbl } else { format!("二维码_{lbl}") };
        return SceneDecision { category: "二维码".into(), title, confidence: 0.78 };
    }

    if ["Excel", "Numbers", "WPS表格", "Google Sheets"].contains(&app) || hits(&["报表", "汇总", "明细", "统计表", "资产负债", "利润表", "月度统计"]) >= 1 {
        let top = best_scored_title(meaningful).unwrap_or_else(|| win.into());
        let comb = deduplicate_join(win, &top);
        return SceneDecision { category: "表格".into(), title: if comb.is_empty() { "表格报表".into() } else { comb }, confidence: 0.78 };
    }

    let scored = best_scored_title(meaningful);
    for (cat, conf, matched) in [
        ("演示", 0.76, ["Keynote", "PowerPoint", "WPS演示"].contains(&app)),
        ("文档", 0.76, ["Word", "Pages", "WPS文字", "WPS", "Notion", "Obsidian", "备忘录", "预览", "Typora"].contains(&app)),
        ("网页", 0.75, ["Chrome", "Safari", "Edge", "Firefox", "Arc", "Chromium"].contains(&app) || low.contains("http://") || low.contains("https://")),
    ] {
        if matched {
            let title = merge_window_and_ocr_title(win, scored.as_deref(), app);
            return SceneDecision { category: cat.into(), confidence: if title.is_empty() { 0.30 } else { conf }, title };
        }
    }

    if let Some(s) = scored.filter(|s| !s.is_empty()) {
        return SceneDecision { category: kind.default_category().into(), title: merge_window_and_ocr_title(win, Some(&s), app), confidence: 0.65 };
    }
    if !win.is_empty() {
        return SceneDecision { category: kind.default_category().into(), title: deduplicate_join(app, win), confidence: 0.55 };
    }
    SceneDecision { category: kind.default_category().into(), title: String::new(), confidence: 0.20 }
}

fn after_colon(text: &str) -> Option<String> {
    let pos = text.find(['：', ':'])?;
    let tok: String = text[pos + text[pos..].chars().next()?.len_utf8()..].trim_start().chars().take_while(|c| !c.is_whitespace()).take(24).collect();
    (tok.chars().count() >= 2).then_some(tok)
}

fn shorten_company(raw: &str) -> String {
    let mut s = raw.trim().to_string();
    for suf in ["电子商务股份有限公司", "电子商务有限公司", "网络科技有限公司", "信息科技有限公司", "科技有限公司", "股份有限公司", "有限责任公司", "有限公司", "贸易公司", "公司"] {
        if let Some(p) = s.strip_suffix(suf).filter(|p| p.chars().count() > 1) { s = p.into(); }
    }
    for brand in ["京东", "天猫", "淘宝", "阿里云", "腾讯云", "拼多多", "美团", "滴滴", "顺丰", "华为", "苹果", "Apple", "微软", "中国移动", "中国联通", "中国电信", "星巴克", "瑞幸"] {
        if s.contains(brand) { return brand.into(); }
    }
    s.chars().take(8).collect()
}

fn extract_invoice_title(rows: &[LogicalRow], full: &str) -> String {
    let amount = extract_amount_text(full, &["价税合计", "小写", "合计", "总额"]);
    let item_part = full.find('*').and_then(|a| {
        let rest = &full[a + 1..];
        rest.find('*').map(|b| &rest[..b]).filter(|s| !s.is_empty() && !s.contains('\n') && s.chars().count() <= 14).map(|s| s.trim().to_string())
    }).unwrap_or_default();

    let mut seller = String::new();
    for line in full.lines() {
        if let Some(idx) = line.find("销售方").or_else(|| line.find("开票方")) {
            let tail = &line[idx..];
            if let Some(v) = ["名称", "名 称", "销售方", "开票方"].iter().find_map(|l| tail.find(l).and_then(|p| after_colon(&tail[p + l.len()..]))) {
                seller = shorten_company(&v); if !seller.is_empty() { break; }
            }
        }
        if let Some(idx) = line.find("销 售 方") {
            if let Some(v) = after_colon(&line[idx..]) { seller = shorten_company(&v); if !seller.is_empty() { break; } }
        }
    }
    if seller.is_empty() {
        let mut names = Vec::new();
        for line in full.lines() {
            let mut from = 0;
            while let Some(rel) = line[from..].find("名称").or_else(|| line[from..].find("名 称")) {
                let abs = from + rel;
                if let Some(v) = after_colon(&line[abs..]) { names.push(v); }
                from = abs + 1;
                while from < line.len() && !line.is_char_boundary(from) { from += 1; }
            }
        }
        if let Some(last) = names.last() { seller = shorten_company(last); }
    }

    let mut subj = match (seller.is_empty(), item_part.is_empty()) {
        (false, false) if seller.contains(&item_part) => seller,
        (false, false) if item_part.contains(&seller) => item_part,
        (false, false) => format!("{seller}{item_part}"),
        (false, true) => seller,
        _ => item_part,
    };
    if subj.is_empty() {
        let f: Vec<LogicalRow> = rows.iter().filter(|r| !is_noise_line(&r.text) && !r.text.contains("发票")).cloned().collect();
        subj = best_scored_title(&f).unwrap_or_else(|| "电子发票".into());
    }
    amount.map(|a| format!("{subj}_{a}")).unwrap_or(subj)
}

fn extract_payment_title(rows: &[LogicalRow], full: &str) -> String {
    let amount = extract_amount_text(full, &["实付", "支付金额", "付款金额", "金额", "支付成功", "付款成功"]);
    let mut merchant = String::new();
    'outer: for line in full.lines() {
        for lbl in ["收款方", "商户全称", "商户名称", "商家", "对方账户", "转账给", "当前状态", "商品说明", "商品"] {
            if let Some(pos) = line.find(lbl) {
                let cand: String = line[pos + lbl.len()..].trim_start_matches(|c: char| c == '：' || c == ':' || c.is_whitespace())
                    .chars().take_while(|c| !c.is_whitespace()).take(20).collect();
                if cand.chars().count() >= 2 && !is_noise_line(&cand) && !cand.contains("成功") {
                    merchant = shorten_company(&cand); break 'outer;
                }
            }
        }
    }
    if merchant.is_empty() {
        let f: Vec<LogicalRow> = rows.iter().filter(|r| {
            let t = r.text.trim();
            !is_noise_line(t) && !t.contains("支付成功") && !t.contains("付款成功") && !t.contains("账单详情")
                && !t.trim_start_matches(|c: char| matches!(c, '¥' | '￥' | '-' | ' ' | '\t')).chars().next().is_some_and(|c| c.is_ascii_digit())
        }).cloned().collect();
        merchant = best_scored_title(&f).unwrap_or_else(|| "账单支出".into());
    }
    amount.map(|a| format!("{merchant}_{a}")).unwrap_or(merchant)
}

fn extract_order_title(rows: &[LogicalRow], full: &str) -> String {
    let amount = extract_amount_text(full, &["实付款", "订单金额", "合计", "实付"]);
    let platform = ["淘宝", "天猫", "京东", "拼多多", "美团", "饿了么", "抖音", "小红书", "山姆", "盒马"].iter().find(|p| full.contains(*p)).copied().unwrap_or("");
    let mut item = String::new();
    'outer: for line in full.lines() {
        for lbl in ["商品名称", "商品"] {
            if let Some(pos) = line.find(lbl) {
                let cand: String = line[pos + lbl.len()..].trim_start_matches(|c: char| c == '：' || c == ':' || c.is_whitespace()).chars().take(20).collect();
                if cand.trim().chars().count() >= 2 { item = cand.trim().into(); break 'outer; }
            }
        }
    }
    if item.is_empty() {
        let f: Vec<LogicalRow> = rows.iter().filter(|r| !is_noise_line(&r.text) && !r.text.contains("订单详情") && !r.text.contains("订单编号")).cloned().collect();
        item = best_scored_title(&f).unwrap_or_else(|| "订单".into());
    }
    let subj = deduplicate_join(platform, &item);
    amount.map(|a| format!("{subj}_{a}")).unwrap_or(subj)
}

fn extract_amount_text(text: &str, prefer: &[&str]) -> Option<String> {
    let mut best: Option<(String, i32)> = None;
    for line in text.lines() {
        let has_cur = line.contains('¥') || line.contains('￥') || line.contains('元') || line.contains("RMB");
        let kw_score = prefer.iter().enumerate().filter(|(_, k)| line.contains(*k)).map(|(i, _)| 50 - i as i32 * 5).max().unwrap_or(0);
        if !has_cur && kw_score == 0 { continue; }
        let c: Vec<char> = line.chars().collect();
        let (n, mut i) = (c.len(), 0);
        while i < n {
            let (mut sym, mut p) = (false, i);
            if matches!(c[p], '¥' | '￥') { sym = true; p = skip_ws(&c, p + 1); }
            else if p + 3 <= n && c[p..p + 3] == ['人', '民', '币'] { sym = true; p = skip_ws(&c, p + 3); }
            else if c[p] == '-' { p = skip_ws(&c, p + 1); }
            if p >= n || !c[p].is_ascii_digit() || (p == i && i > 0 && c[i - 1].is_ascii_digit()) { i += 1; continue; }
            let (mut num, mut ints) = (String::new(), 0);
            while p < n && (c[p].is_ascii_digit() || c[p] == ',') { if c[p].is_ascii_digit() { num.push(c[p]); ints += 1; } p += 1; }
            if ints == 0 || ints > 10 { i += 1; continue; }
            let mut has_dec = false;
            if p + 1 < n && c[p] == '.' && c[p + 1].is_ascii_digit() {
                has_dec = true; num.push('.'); p += 1;
                let mut dec = 0;
                while p < n && c[p].is_ascii_digit() && dec < 2 { num.push(c[p]); p += 1; dec += 1; }
                if c.get(p).is_some_and(|ch| ch.is_ascii_digit()) { i = p; continue; }
            }
            let lk = skip_ws(&c, p);
            if c.get(lk) == Some(&'元') { sym = true; p = lk + 1; }
            if num.parse::<f64>().ok().is_some_and(|v| v > 0.0 && v < 10_000_000.0 && (sym || has_dec || !(1990.0..=2100.0).contains(&v))) {
                let score = kw_score + if sym { 30 } else { 0 } + if has_dec { 10 } else { 0 };
                let cand = format!("{}元", num.strip_suffix(".00").unwrap_or(&num));
                if best.as_ref().is_none_or(|(_, s)| score > *s) { best = Some((cand, score)); }
            }
            i = p;
        }
    }
    best.map(|(v, _)| v)
}

fn extract_amount_cents(text: &str, category: &str) -> Option<i64> {
    let triggered = matches!(category, "发票" | "付款" | "账单" | "订单")
        || ["价税合计", "实付", "合计", "应付", "总计", "金额", "¥", "￥"].iter().any(|k| text.contains(k));
    if !triggered { return None; }
    const PREFER: &[&str] = &["价税合计", "小写", "实付款", "实付金额", "实付", "支付金额", "付款金额", "应付", "总计", "合计", "总额", "订单金额", "金额"];
    let mut best: Option<(i64, i32)> = None;
    for line in text.lines() {
        let has_cur = line.contains('¥') || line.contains('￥') || line.contains('元') || line.contains("RMB");
        let kw_score = PREFER.iter().enumerate().filter(|(_, k)| line.contains(*k)).map(|(i, _)| 60 - i as i32 * 4).max().unwrap_or(0);
        if !has_cur && kw_score == 0 { continue; }
        let c: Vec<char> = line.chars().collect();
        let (n, mut i) = (c.len(), 0);
        while i < n {
            let (mut sym, mut p) = (false, i);
            if matches!(c[p], '¥' | '￥') { sym = true; p = skip_ws(&c, p + 1); }
            else if p + 3 <= n && c[p..p + 3] == ['人', '民', '币'] { sym = true; p = skip_ws(&c, p + 3); }
            else if c[p] == '-' { p = skip_ws(&c, p + 1); }
            if p >= n || !c[p].is_ascii_digit() || (p == i && i > 0 && c[i - 1].is_ascii_digit()) { i += 1; continue; }
            let (mut int_str, mut ints) = (String::new(), 0);
            while p < n && (c[p].is_ascii_digit() || c[p] == ',') {
                if c[p].is_ascii_digit() { int_str.push(c[p]); ints += 1; }
                p += 1;
            }
            if ints == 0 || ints > 10 { i += 1; continue; }
            let mut has_dec = false;
            let mut dec_cents: i64 = 0;
            if p + 1 < n && c[p] == '.' && c[p + 1].is_ascii_digit() {
                has_dec = true; p += 1;
                let mut dec_digits = [b'0'; 2];
                let mut dec_len = 0;
                while p < n && c[p].is_ascii_digit() && dec_len < 2 {
                    dec_digits[dec_len] = c[p] as u8;
                    dec_len += 1; p += 1;
                }
                if c.get(p).is_some_and(|ch| ch.is_ascii_digit()) { i = p; continue; }
                dec_cents = ((dec_digits[0] - b'0') as i64) * 10 + ((dec_digits[1] - b'0') as i64);
            }
            let lk = skip_ws(&c, p);
            if c.get(lk) == Some(&'元') { sym = true; p = lk + 1; }
            if let Ok(yuan) = int_str.parse::<i64>() {
                let cents = yuan.saturating_mul(100).saturating_add(dec_cents);
                if cents > 0 && yuan < 10_000_000 && (sym || has_dec || !(1990..=2100).contains(&yuan)) {
                    let score = kw_score + if sym { 30 } else { 0 } + if has_dec { 10 } else { 0 };
                    if best.as_ref().is_none_or(|(_, s)| score > *s) { best = Some((cents, score)); }
                }
            }
            i = p;
        }
    }
    best.map(|(v, _)| v)
}

fn extract_invoice_no(rows: &[LogicalRow]) -> Option<String> {
    const KWS: &[&str] = &["发票号码", "发票号", "票号", "交易单号", "商户单号"];
    let skip_sep = |ch: char| ch.is_whitespace() || matches!(ch, ':' | '：' | '#');
    for kw in KWS {
        for row in rows {
            let mut from = 0;
            while let Some(rel) = row.text[from..].find(kw) {
                let abs = from + rel + kw.len();
                let tail: Vec<char> = row.text[abs..].chars().collect();
                let mut p = 0;
                while p < tail.len() && skip_sep(tail[p]) {
                    p += 1;
                }
                if p + 2 <= tail.len()
                    && tail[p].eq_ignore_ascii_case(&'n')
                    && tail[p + 1].eq_ignore_ascii_case(&'o')
                {
                    let after = tail.get(p + 2).copied();
                    if after.is_some_and(|ch| ch.is_whitespace() || matches!(ch, '.' | ':' | '：' | '#')) {
                        p += 2;
                        if tail.get(p) == Some(&'.') {
                            p += 1;
                        }
                        while p < tail.len() && skip_sep(tail[p]) {
                            p += 1;
                        }
                    }
                }
                let start = p;
                while p < tail.len() && tail[p].is_ascii_alphanumeric() { p += 1; }
                let len = p - start;
                if (8..=24).contains(&len) {
                    let digits = tail[start..p].iter().filter(|c| c.is_ascii_digit()).count();
                    if digits >= 4 {
                        return Some(tail[start..p].iter().collect());
                    }
                }
                from = abs;
            }
        }
    }
    None
}

// MARK: - 敏感信息子串级坐标检测

struct SensitiveCand {
    kind: &'static str,
    label: &'static str,
    masked_preview: String,
    priority: u8,
    cs: usize,
    ce: usize,
}

fn char_display_width(ch: char) -> f64 {
    if ch.is_ascii() { 1.0 } else { 2.0 }
}

fn mask_edges(s: &str, head: usize, tail: usize) -> String {
    let ch: Vec<char> = s.chars().collect();
    if ch.len() <= head + tail { return "****".into(); }
    let h: String = ch[..head].iter().collect();
    let t: String = ch[ch.len() - tail..].iter().collect();
    format!("{h}****{t}")
}

fn luhn_valid(digits: &[u8]) -> bool {
    if !(16..=19).contains(&digits.len()) { return false; }
    let mut sum = 0u32;
    let mut dbl = false;
    for &d in digits.iter().rev() {
        let mut v = d as u32;
        if dbl { v *= 2; if v > 9 { v -= 9; } }
        sum += v;
        dbl = !dbl;
    }
    sum % 10 == 0
}

fn same_line_context(blocks: &[OcrTextBlock], idx: usize) -> String {
    let target = &blocks[idx];
    let mut same: Vec<&OcrTextBlock> = blocks.iter().filter(|b| {
        (b.mid_y() - target.mid_y()).abs() <= 0.018_f64.max(b.h.max(target.h) * 0.55)
    }).collect();
    same.sort_by(|a, b| a.x.total_cmp(&b.x));
    same.into_iter().map(|b| b.text.trim()).filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ")
}

fn scan_block_sensitive(text: &str, line_ctx: &str) -> Vec<SensitiveCand> {
    let c: Vec<char> = text.chars().collect();
    let n = c.len();
    let mut cands: Vec<SensitiveCand> = Vec::new();
    let has_tax_kw = ["税号", "识别号", "纳税人", "信用代码"].iter().any(|k| line_ctx.contains(k));
    let has_order_kw = ["订单号", "交易单号", "商户单号", "流水号", "订单编号"].iter().any(|k| line_ctx.contains(k));

    // 1. API Key
    let mut i = 0;
    while i < n {
        let prev_alnum = i > 0 && (c[i - 1].is_ascii_alphanumeric() || c[i - 1] == '_');
        if !prev_alnum {
            let slice: String = c[i..].iter().take(16).collect();
            // Bearer <token>
            if slice.starts_with("Bearer ") {
                let mut p = i + 7;
                while p < n && c[p] == ' ' { p += 1; }
                let ts = p;
                while p < n && (c[p].is_ascii_alphanumeric() || matches!(c[p], '.' | '_' | '~' | '+' | '/' | '-' | '=')) { p += 1; }
                if p - ts >= 12 {
                    let raw: String = c[ts..p].iter().collect();
                    cands.push(SensitiveCand {
                        kind: "api_key", label: "API密钥", masked_preview: format!("Bearer {}", mask_edges(&raw, 4, 4)),
                        priority: 95, cs: i, ce: p,
                    });
                    i = p; continue;
                }
            }
            let prefix_min = if slice.starts_with("github_pat_") { Some((11, 16)) }
                else if slice.starts_with("sk-proj-") || slice.starts_with("sk-live-") { Some((8, 12)) }
                else if slice.starts_with("sk-ant-") { Some((7, 12)) }
                else if slice.starts_with("xoxb-") { Some((5, 12)) }
                else if slice.starts_with("ghp_") || slice.starts_with("gho_") { Some((4, 16)) }
                else if slice.starts_with("AIza") { Some((4, 20)) }
                else if slice.starts_with("sk-") { Some((3, 16)) }
                else { None };
            if let Some((plen, min_rest)) = prefix_min {
                let mut p = i + plen;
                while p < n && (c[p].is_ascii_alphanumeric() || matches!(c[p], '_' | '-')) { p += 1; }
                if p - (i + plen) >= min_rest {
                    let raw: String = c[i..p].iter().collect();
                    cands.push(SensitiveCand {
                        kind: "api_key", label: "API密钥", masked_preview: mask_edges(&raw, plen.min(8), 4),
                        priority: 95, cs: i, ce: p,
                    });
                    i = p; continue;
                }
            }
            if slice.starts_with("AKIA") && i + 20 <= n
                && c[i + 4..i + 20].iter().all(|ch| ch.is_ascii_digit() || ('A'..='Z').contains(ch))
                && !c.get(i + 20).is_some_and(|ch| ch.is_ascii_alphanumeric() || *ch == '_')
            {
                let raw: String = c[i..i + 20].iter().collect();
                cands.push(SensitiveCand {
                    kind: "api_key", label: "API密钥", masked_preview: mask_edges(&raw, 4, 4),
                    priority: 95, cs: i, ce: i + 20,
                });
                i += 20; continue;
            }
        }
        i += 1;
    }

    // 2. 身份证号 (18 位)
    for i in 0..n {
        if i + 18 > n { break; }
        let prev_bad = i > 0 && c[i - 1].is_ascii_alphanumeric();
        let next_bad = c.get(i + 18).is_some_and(|ch| ch.is_ascii_alphanumeric());
        if prev_bad || next_bad { continue; }
        let s = &c[i..i + 18];
        let body_digits = s[..17].iter().all(|ch| ch.is_ascii_digit());
        let last_ok = s[17].is_ascii_digit() || matches!(s[17], 'X' | 'x');
        if body_digits && last_ok {
            let y: i32 = s[6..10].iter().collect::<String>().parse().unwrap_or(0);
            let mo: u32 = s[10..12].iter().collect::<String>().parse().unwrap_or(0);
            let d: u32 = s[12..14].iter().collect::<String>().parse().unwrap_or(0);
            if (1900..=2099).contains(&y) && is_valid_calendar_date(y, mo, d) {
                let raw: String = s.iter().collect();
                cands.push(SensitiveCand {
                    kind: "id_card", label: "身份证号", masked_preview: format!("{}********{}", &raw[..6], &raw[14..]),
                    priority: 90, cs: i, ce: i + 18,
                });
            }
        }
    }

    // 3. 银行卡号 (16-19 位，支持每 4 位空格分隔 + Luhn)
    let mut i = 0;
    while i < n {
        if !c[i].is_ascii_digit() || (i > 0 && c[i - 1].is_ascii_alphanumeric()) { i += 1; continue; }
        let mut p = i;
        let mut digits = Vec::<u8>::new();
        while p < n && digits.len() <= 20 {
            if c[p].is_ascii_digit() {
                digits.push((c[p] as u8) - b'0');
                p += 1;
            } else if c[p] == ' ' && digits.len() % 4 == 0 && digits.len() < 19 && c.get(p + 1).is_some_and(|ch| ch.is_ascii_digit()) {
                p += 1;
            } else { break; }
        }
        let next_bad = c.get(p).is_some_and(|ch| ch.is_ascii_alphanumeric());
        if !next_bad && (16..=19).contains(&digits.len()) && luhn_valid(&digits) {
            let dstr: String = digits.iter().map(|d| (b'0' + *d) as char).collect();
            cands.push(SensitiveCand {
                kind: "bank_card", label: "银行卡号",
                masked_preview: format!("{} **** **** {}", &dstr[..4], &dstr[dstr.len() - 4..]),
                priority: 85, cs: i, ce: p,
            });
            i = p; continue;
        }
        i += 1;
    }

    // 4. 手机号 (1[3-9]\d{9}，支持空格或 -，排除 12 位以上纯数字)
    for i in 0..n {
        if c[i] != '1' || i > 0 && (c[i - 1].is_ascii_digit() || c[i - 1] == '.') { continue; }
        if !c.get(i + 1).is_some_and(|ch| ('3'..='9').contains(ch)) { continue; }
        let mut p = i;
        let mut digits = String::new();
        while p < n && digits.len() < 11 {
            if c[p].is_ascii_digit() {
                digits.push(c[p]);
                p += 1;
            } else if matches!(c[p], ' ' | '-') && !digits.is_empty() && c.get(p + 1).is_some_and(|ch| ch.is_ascii_digit()) {
                p += 1;
            } else { break; }
        }
        if digits.len() == 11 && !c.get(p).is_some_and(|ch| ch.is_ascii_digit()) {
            cands.push(SensitiveCand {
                kind: "phone", label: "手机号",
                masked_preview: format!("{}****{}", &digits[..3], &digits[7..]),
                priority: 80, cs: i, ce: p,
            });
        }
    }

    // 5. 纳税人识别号 (同行含税号关键词，15/18/20 位大写字母+数字)
    if has_tax_kw {
        let mut i = 0;
        while i < n {
            let is_alnum_up = |ch: char| ch.is_ascii_digit() || ('A'..='Z').contains(&ch);
            if is_alnum_up(c[i]) && !(i > 0 && c[i - 1].is_ascii_alphanumeric()) {
                let mut p = i;
                while p < n && is_alnum_up(c[p]) { p += 1; }
                let len = p - i;
                let next_bad = c.get(p).is_some_and(|ch| ch.is_ascii_alphanumeric());
                if !next_bad && matches!(len, 15 | 18 | 20) {
                    let dig_cnt = c[i..p].iter().filter(|ch| ch.is_ascii_digit()).count();
                    if dig_cnt >= 6 {
                        let raw: String = c[i..p].iter().collect();
                        cands.push(SensitiveCand {
                            kind: "tax_id", label: "纳税人识别号", masked_preview: mask_edges(&raw, 4, 4),
                            priority: 75, cs: i, ce: p,
                        });
                    }
                }
                i = p; continue;
            }
            i += 1;
        }
    }

    // 6. 密码凭据 secret（仅标值区间，保留键名）
    const SECRET_EN_KWS: &[&str] = &["PASSWORD", "ACCESS_KEY", "API_KEY", "SECRET", "TOKEN"];
    const SECRET_ZH_KWS: &[&str] = &["密码区", "密码"];
    for i in 0..n {
        let mut kw_end = None;
        let prev_word = i > 0 && (c[i - 1].is_ascii_alphanumeric() || c[i - 1] == '_');
        if !prev_word {
            let upper: String = c[i..].iter().take(12).collect::<String>().to_ascii_uppercase();
            for kw in SECRET_EN_KWS {
                if upper.starts_with(kw) {
                    let e = i + kw.len();
                    if !c.get(e).is_some_and(|ch| ch.is_ascii_alphanumeric() || *ch == '_') {
                        kw_end = Some(e); break;
                    }
                }
            }
        }
        if kw_end.is_none() {
            let tail: String = c[i..].iter().take(4).collect();
            for kw in SECRET_ZH_KWS {
                if tail.starts_with(kw) {
                    kw_end = Some(i + kw.chars().count()); break;
                }
            }
        }
        if let Some(mut p) = kw_end {
            while p < n && matches!(c[p], ' ' | '\t') { p += 1; }
            if c.get(p).is_some_and(|ch| matches!(ch, '=' | ':' | '：')) {
                p += 1;
                while p < n && matches!(c[p], ' ' | '\t') { p += 1; }
                if p < n {
                    let (vs, ve) = if matches!(c[p], '"' | '\'') {
                        let q = c[p];
                        let s = p + 1;
                        let mut e = s;
                        while e < n && c[e] != q { e += 1; }
                        (s, e)
                    } else {
                        let s = p;
                        let mut e = s;
                        while e < n && !c[e].is_whitespace() && !matches!(c[e], ',' | ';' | '"' | '\'' | ')' | '）') { e += 1; }
                        (s, e)
                    };
                    if ve > vs && ve - vs >= 6 {
                        let val: String = c[vs..ve].iter().collect();
                        cands.push(SensitiveCand {
                            kind: "secret", label: "密码凭据", masked_preview: mask_edges(&val, 2, 2),
                            priority: 70, cs: vs, ce: ve,
                        });
                    }
                }
            }
        }
    }

    // 7. 内网 IP
    let mut i = 0;
    while i < n {
        if c[i].is_ascii_digit() && !(i > 0 && (c[i - 1].is_ascii_digit() || c[i - 1] == '.')) {
            let mut pos = i;
            let mut octs = [0u32; 4];
            let mut ok = true;
            for (seg, slot) in octs.iter_mut().enumerate() {
                if let Some(e) = scan_digits(&c, pos).filter(|&e| (1..=3).contains(&(e - pos))) {
                    if let Some(v) = parse_u32(&c, pos, e).filter(|&v| v <= 255) {
                        *slot = v; pos = e;
                        if seg < 3 { if c.get(pos) == Some(&'.') { pos += 1; } else { ok = false; break; } }
                    } else { ok = false; break; }
                } else { ok = false; break; }
            }
            if ok && !c.get(pos).is_some_and(|ch| ch.is_ascii_digit() || *ch == '.') {
                let is_priv = octs[0] == 10
                    || (octs[0] == 172 && (16..=31).contains(&octs[1]))
                    || (octs[0] == 192 && octs[1] == 168);
                if is_priv {
                    cands.push(SensitiveCand {
                        kind: "private_ip", label: "内网IP",
                        masked_preview: format!("{}.{}.*.*", octs[0], octs[1]),
                        priority: 65, cs: i, ce: pos,
                    });
                    i = pos; continue;
                }
            }
        }
        i += 1;
    }

    // 8. 邮箱
    for (at, &ch) in c.iter().enumerate() {
        if ch != '@' || at == 0 || at + 3 >= n { continue; }
        let mut ls = at;
        while ls > 0 && (c[ls - 1].is_ascii_alphanumeric() || matches!(c[ls - 1], '.' | '_' | '%' | '+' | '-')) { ls -= 1; }
        while ls < at && c[ls] == '.' { ls += 1; }
        let mut re = at + 1;
        while re < n && (c[re].is_ascii_alphanumeric() || matches!(c[re], '.' | '-')) { re += 1; }
        while re > at + 1 && c[re - 1] == '.' { re -= 1; }
        if ls < at && re > at + 3 {
            let local: String = c[ls..at].iter().collect();
            let domain: String = c[at + 1..re].iter().collect();
            let valid_domain = domain.rsplit_once('.').is_some_and(|(host, tld)| {
                !host.is_empty() && !host.starts_with('.') && !host.ends_with('.')
                    && (2..=12).contains(&tld.len()) && tld.chars().all(|tc| tc.is_ascii_alphabetic())
            });
            if valid_domain {
                let first = local.chars().next().unwrap_or('*');
                cands.push(SensitiveCand {
                    kind: "email", label: "邮箱",
                    masked_preview: format!("{first}***@{domain}"),
                    priority: 60, cs: ls, ce: re,
                });
            }
        }
    }

    // 9. 长订单/交易号 (同行含订单/流水关键词，14-32 位字母数字)
    if has_order_kw {
        let mut i = 0;
        while i < n {
            if c[i].is_ascii_alphanumeric() && !(i > 0 && c[i - 1].is_ascii_alphanumeric()) {
                let mut p = i;
                while p < n && c[p].is_ascii_alphanumeric() { p += 1; }
                let len = p - i;
                if (14..=32).contains(&len) {
                    let dig_cnt = c[i..p].iter().filter(|ch| ch.is_ascii_digit()).count();
                    if dig_cnt >= 6 {
                        let raw: String = c[i..p].iter().collect();
                        cands.push(SensitiveCand {
                            kind: "order_no", label: "订单/交易号", masked_preview: mask_edges(&raw, 4, 4),
                            priority: 50, cs: i, ce: p,
                        });
                    }
                }
                i = p; continue;
            }
            i += 1;
        }
    }

    // 块内去重：按优先级降序、匹配长度降序，若子串高度重合则丢弃低优先者
    cands.sort_by(|a, b| b.priority.cmp(&a.priority).then_with(|| (b.ce - b.cs).cmp(&(a.ce - a.cs))));
    let mut kept: Vec<SensitiveCand> = Vec::new();
    for cand in cands {
        let dup = kept.iter().any(|k| {
            let inter = cand.ce.min(k.ce).saturating_sub(cand.cs.max(k.cs));
            let min_len = (cand.ce - cand.cs).min(k.ce - k.cs).max(1);
            inter * 2 >= min_len
        });
        if !dup { kept.push(cand); }
    }
    kept
}

fn interpolate_sensitive_box(block_index: usize, block: &OcrTextBlock, cand: SensitiveCand) -> SensitiveBox {
    let chars: Vec<char> = block.text.chars().collect();
    let char_start = cand.cs.min(chars.len());
    let char_end = cand.ce.min(chars.len());
    let total_w: f64 = chars.iter().copied().map(char_display_width).sum();
    let (x, w) = if block.w > 0.0 && total_w > 0.0 {
        let prefix_w: f64 = chars[..char_start].iter().copied().map(char_display_width).sum();
        let match_w: f64 = chars[char_start..char_end].iter().copied().map(char_display_width).sum();
        let avg_char_w = block.w / total_w;
        let pad = (avg_char_w * 0.45).max(0.008);
        let x0 = (block.x + block.w * (prefix_w / total_w) - pad).clamp(0.0, 1.0);
        let x1 = (block.x + block.w * ((prefix_w + match_w) / total_w) + pad).clamp(0.0, 1.0);
        (x0, (x1 - x0).max(0.004).min(1.0 - x0))
    } else {
        let x0 = block.x.clamp(0.0, 1.0);
        (x0, block.w.max(0.0).clamp(0.0, 1.0 - x0))
    };
    let y = block.y.clamp(0.0, 1.0);
    let h = block.h.clamp(0.0, 1.0 - y);
    SensitiveBox {
        kind: cand.kind.into(),
        label: cand.label.into(),
        masked_preview: cand.masked_preview,
        x, y, w, h,
        block_index,
        char_start,
        char_end,
    }
}

fn boxes_overlap_heavily(a: &SensitiveBox, b: &SensitiveBox) -> bool {
    let ix = (a.x + a.w).min(b.x + b.w) - a.x.max(b.x);
    let iy = (a.y + a.h).min(b.y + b.h) - a.y.max(b.y);
    if ix <= 0.0 || iy <= 0.0 { return false; }
    let inter = ix * iy;
    let min_area = (a.w * a.h).min(b.w * b.h);
    let union = a.w * a.h + b.w * b.h - inter;
    (min_area > 0.0 && inter / min_area > 0.7) || (union > 0.0 && inter / union > 0.6)
}

pub fn detect_sensitive_boxes(blocks: &[OcrTextBlock]) -> Vec<SensitiveBox> {
    let mut all: Vec<(u8, SensitiveBox)> = Vec::new();
    for (idx, b) in blocks.iter().enumerate() {
        if b.text.trim().is_empty() { continue; }
        let line_ctx = same_line_context(blocks, idx);
        for cand in scan_block_sensitive(&b.text, &line_ctx) {
            let pri = cand.priority;
            all.push((pri, interpolate_sensitive_box(idx, b, cand)));
        }
    }
    all.sort_by(|a, b| b.0.cmp(&a.0));
    let mut result: Vec<SensitiveBox> = Vec::new();
    for (_, bx) in all {
        if !result.iter().any(|existing| boxes_overlap_heavily(existing, &bx)) {
            result.push(bx);
        }
    }
    result.sort_by(|a, b| b.y.total_cmp(&a.y).then_with(|| a.x.total_cmp(&b.x)));
    result
}

fn contains_word_ascii(hay: &str, needle: &str, allow_underscore: bool) -> bool {
    let mut s = 0;
    let is_w = |ch: char| ch.is_ascii_alphanumeric() || (allow_underscore && ch == '_');
    while let Some(rel) = hay[s..].find(needle) {
        let (a, b) = (s + rel, s + rel + needle.len());
        if !hay[..a].chars().next_back().is_some_and(is_w) && !hay[b..].chars().next().is_some_and(is_w) { return true; }
        s = b;
    }
    false
}

fn detect_error_headline(rows: &[LogicalRow]) -> Option<String> {
    let err_row = rows.iter().find(|r| {
        let low = r.text.to_lowercase();
        if ["0 error", "no error", "未发现错误", "无错误"].iter().any(|k| low.contains(k)) { return false; }
        let zh = ["发生错误", "系统崩溃", "编译失败", "构建失败", "运行失败", "连接超时", "请求失败", "无法连接", "未响应", "错误代码", "崩溃日志", "权限被拒绝", "连接被拒绝", "报错", "崩溃", "异常"];
        if zh.iter().any(|k| r.text.contains(k)) { return true; }
        let has_code = ["404", "500", "502", "503", "504"].iter().any(|c| contains_word_ascii(&r.text, c, false));
        if has_code || (r.text.contains("失败") && ["超时", "无法连接", "拒绝", "网关"].iter().any(|k| r.text.contains(k))) { return true; }
        if ["traceback", "fatal", "segmentation fault", "permission denied", "build failed"].iter().any(|p| contains_word_ascii(&low, p, true)) { return true; }
        low.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_')).any(|t| t.ends_with("error") || t.ends_with("exception") || t.ends_with("panic"))
    })?;
    let cand = rows.iter().find(|r| r.max_height >= err_row.max_height * 1.15 && ["失败", "错误", "异常", "Error", "Failed"].iter().any(|k| r.text.contains(k))).unwrap_or(err_row);
    let t = cand.text.trim();
    let low = t.to_ascii_lowercase();
    let mut cleaned = ["fatal", "error", "exception"].iter().find_map(|p| low.starts_with(p).then(|| t[p.len()..].trim_start_matches(|c: char| c == ':' || c == '：' || c.is_whitespace()).trim().to_string())).unwrap_or_else(|| t.into());
    if cleaned.chars().count() < 2 { cleaned = err_row.text.trim().into(); }
    if let Some(sc) = best_scored_title(rows).filter(|s| s.chars().count() >= 4 && cleaned.chars().count() > 24 && ["失败", "错误", "崩溃", "Error"].iter().any(|k| s.contains(k))) {
        return Some(sc);
    }
    Some(cleaned.chars().take(24).collect())
}

fn extract_chat_peer(win: &str, rows: &[LogicalRow], app: &str) -> String {
    if !win.is_empty() && win != app { return win.into(); }
    if let Some(top) = rows.iter().find(|r| {
        let t = r.text.trim();
        let ch: Vec<char> = t.chars().take(5).collect();
        let hhmm = (ch.len() >= 4 && ch[0].is_ascii_digit() && ch[1] == ':' && ch[2].is_ascii_digit() && ch[3].is_ascii_digit())
            || (ch.len() >= 5 && ch[0].is_ascii_digit() && ch[1].is_ascii_digit() && ch[2] == ':' && ch[3].is_ascii_digit() && ch[4].is_ascii_digit());
        (0.78..=0.95).contains(&r.mid_y) && !is_noise_line(t) && t != app && !t.contains("按Enter发送") && !["昨天", "今天", "前天"].iter().any(|p| t.starts_with(p)) && !hhmm
    }) { return top.text.clone(); }
    let f: Vec<LogicalRow> = rows.iter().filter(|r| r.text.trim() != app).cloned().collect();
    best_scored_title(&f).unwrap_or_default()
}

fn extract_code_filename(full: &str) -> Option<String> {
    const EXTS: &[&str] = &["swift", "rs", "py", "ts", "tsx", "js", "jsx", "go", "java", "cpp", "c", "h", "cs", "json", "yaml", "yml", "md", "sh"];
    full.split(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.')))
        .find(|t| t.rsplit_once('.').is_some_and(|(s, e)| !s.is_empty() && EXTS.contains(&e)))
        .map(str::to_string)
}

pub fn best_scored_title(rows: &[LogicalRow]) -> Option<String> {
    if rows.is_empty() { return None; }
    let mut hs: Vec<f64> = rows.iter().map(|r| r.max_height).collect();
    hs.sort_by(f64::total_cmp);
    let med = hs[hs.len() / 2].max(0.01);
    rows.iter().filter_map(|r| {
        let t = r.text.trim();
        if is_noise_line(t) { return None; }
        let mut sc = (r.max_height / med).min(3.0) * 30.0 + r.avg_confidence * 10.0;
        sc += if (0.55..=0.94).contains(&r.mid_y) { 22.0 } else if r.mid_y >= 0.35 { 10.0 } else { 0.0 };
        let cnt = t.chars().count();
        sc += if (3..=24).contains(&cnt) { 18.0 } else if cnt > 45 { -20.0 } else if cnt == 2 { 4.0 } else { 0.0 };
        if t.chars().filter(|c| "，。；！？,.;!?".contains(*c)).count() >= 2 { sc -= 15.0; }
        Some((t.to_string(), sc))
    }).max_by(|a, b| a.1.total_cmp(&b.1)).map(|(t, _)| t)
}

fn contains_ci(h: &str, n: &str) -> bool { n.is_empty() || h.to_lowercase().contains(&n.to_lowercase()) }

pub fn deduplicate_join(first: &str, second: &str) -> String {
    let (a, b) = (first.trim(), second.trim());
    if a.is_empty() { b.into() } else if b.is_empty() || a.eq_ignore_ascii_case(b) || contains_ci(a, b) { a.into() }
    else if contains_ci(b, a) { b.into() } else { format!("{a}_{b}") }
}

fn merge_window_and_ocr_title(win: &str, ocr: Option<&str>, app: &str) -> String {
    let (w, o) = (win.trim(), ocr.unwrap_or("").trim());
    if !w.is_empty() && !o.is_empty() { deduplicate_join(w, o) }
    else if !o.is_empty() { o.into() }
    else if !w.is_empty() { deduplicate_join(app, w) }
    else { String::new() }
}

pub fn clean_spoken_note(raw: Option<&str>) -> Option<String> {
    let mut t = raw?.trim().to_string();
    if t.is_empty() { return None; }
    const FILLERS: &[&str] = &["帮我看一下", "那个啥", "我想说", "看一下", "那个", "就是", "然后", "这个", "其实"];
    for _ in 0..12 {
        let tr = t.trim_start();
        let next = if let Some(ch) = tr.chars().next().filter(|c| matches!(c, '嗯' | '呃' | '啊')) {
            Some(tr.trim_start_matches(ch))
        } else {
            FILLERS.iter().find_map(|f| tr.strip_prefix(f).map(|r| r.trim_start_matches(f)))
        };
        if let Some(rest) = next {
            t = rest.trim_start_matches(|c: char| matches!(c, '，' | ',' | '。' | '.') || c.is_whitespace()).into();
        } else { t = tr.into(); break; }
    }
    let fin = t.trim();
    (!fin.is_empty()).then(|| fin.chars().take(18).collect())
}

// MARK: - 命名格式化器与 Windows 保留字保护

fn collapse_underscores(s: &str) -> String {
    let (mut out, mut prev) = (String::with_capacity(s.len()), false);
    for ch in s.chars() {
        if ch == '_' { if !prev { out.push('_'); } prev = true; }
        else { out.push(ch); prev = false; }
    }
    out
}
fn trim_edges(s: &str) -> String { s.trim_matches(|c: char| matches!(c, '.' | '_' | ' ')).into() }

pub fn sanitize_title(raw: &str, max_chars: usize) -> String {
    let t = raw.trim();
    if t.is_empty() { return String::new(); }
    let mapped: String = t.chars().map(|ch| if matches!(ch, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') || ch.is_control() || ch.is_whitespace() { '_' } else { ch }).collect();
    let clean = trim_edges(&collapse_underscores(&mapped));
    if clean.chars().count() > max_chars { trim_edges(&clean.chars().take(max_chars).collect::<String>()) } else { clean }
}

pub fn is_windows_reserved_stem(stem: &str) -> bool {
    matches!(stem.trim().to_ascii_uppercase().as_str(),
        "CON"|"PRN"|"AUX"|"NUL"|"COM1"|"COM2"|"COM3"|"COM4"|"COM5"|"COM6"|"COM7"|"COM8"|"COM9"|"LPT1"|"LPT2"|"LPT3"|"LPT4"|"LPT5"|"LPT6"|"LPT7"|"LPT8"|"LPT9")
}
pub fn protect_windows_reserved_stem(stem: &str) -> String {
    if is_windows_reserved_stem(stem) { format!("{stem}_file") } else { stem.into() }
}

#[allow(clippy::too_many_arguments)]
pub fn format_suggested_filename(
    display_title: &str, category: &str, content_date: Option<&str>, captured_epoch: u64, tz_offset_secs: Option<i32>,
    confidence: f64, should_rename_override: Option<bool>, original_filename: &str, style: CaptureNamingStyle, source_kind: CaptureSourceKind,
) -> (bool, String) {
    let orig = Path::new(original_filename).file_name().and_then(|s| s.to_str()).unwrap_or(original_filename);
    let ext = Path::new(orig).extension().and_then(|s| s.to_str()).unwrap_or("");
    let title = sanitize_title(display_title, 24);
    if !(should_rename_override.unwrap_or(true) && confidence >= RENAME_CONFIDENCE_THRESHOLD && title.chars().count() >= 2) {
        return (false, orig.into());
    }
    let cat = sanitize_title(category, 8);
    let red_cat = style == CaptureNamingStyle::KindFirst && (cat == source_kind.kind_prefix() || cat == source_kind.default_category());
    let cat_seg = if cat.is_empty() || title.starts_with(&cat) || red_cat { "" } else { cat.as_str() };
    let dt = epoch_to_local_datetime(captured_epoch as i64, tz_offset_secs);
    let date_dash = format!("{:04}-{:02}-{:02}_{:02}{:02}", dt.year, dt.month, dt.day, dt.hour, dt.minute);
    let mut parts = Vec::new();
    match style {
        CaptureNamingStyle::DateFirst => parts.push(date_dash),
        CaptureNamingStyle::KindFirst => { parts.push(source_kind.kind_prefix().into()); parts.push(format!("{:04}{:02}{:02}_{:02}{:02}", dt.year, dt.month, dt.day, dt.hour, dt.minute)); }
        CaptureNamingStyle::ContentDateFirst => {
            let cd = content_date.map(str::trim).filter(|s| !s.is_empty()).map(|s| sanitize_title(&s.replace(' ', "_").replace(':', ""), 24)).filter(|s| !s.is_empty());
            parts.push(cd.unwrap_or(date_dash));
        }
    }
    if !cat_seg.is_empty() { parts.push(cat_seg.into()); }
    parts.push(title);
    let stem = trim_edges(&collapse_underscores(&parts.into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join("_")));
    if stem.is_empty() { return (false, orig.into()); }
    let safe = protect_windows_reserved_stem(&stem);
    (true, if ext.is_empty() { safe } else { format!("{safe}.{ext}") })
}

// MARK: - 单图分析、跨帧视频投票与 JSON 入口

struct SingleFrameInput<'a> {
    blocks: &'a [OcrTextBlock], barcodes: &'a [BarcodeBox], has_qr: bool, stddev: Option<f64>,
    kind: CaptureSourceKind, epoch: u64, tz: Option<i32>, ctx: Option<&'a CaptureContext>,
    spoken: Option<&'a str>, orig: &'a str, style: CaptureNamingStyle,
}

fn build_ocr_text(rows: &[LogicalRow]) -> String {
    rows.iter()
        .map(|r| r.text.trim())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
        .chars()
        .take(2400)
        .collect()
}

fn analyze_single_frame(inp: &SingleFrameInput<'_>) -> CaptureAnalysisResult {
    let note = clean_spoken_note(inp.spoken);
    let content: Vec<OcrTextBlock> = inp.blocks.iter().filter(|b| !is_system_chrome_block(b)).cloned().collect();
    let rows = build_logical_rows(&content);
    let meaningful: Vec<LogicalRow> = rows.iter().filter(|r| !is_noise_line(&r.text)).cloned().collect();
    let content_date = extract_content_date(&rows, inp.epoch, inp.tz);
    let sum_lines: Vec<&str> = meaningful.iter().map(|r| r.text.trim()).filter(|s| !s.is_empty()).take(2).collect();
    let summary_text: String = if !sum_lines.is_empty() { sum_lines.join(" | ").chars().take(80).collect() } else { note.clone().unwrap_or_default() };
    let scene = classify_and_extract_title(&rows, &meaningful, inp.barcodes, inp.has_qr, inp.kind, inp.ctx);
    let (app_name, window_title) = (inp.ctx.and_then(|c| c.app_name.clone()), inp.ctx.and_then(|c| c.window_title.clone()));
    let ocr_text = build_ocr_text(&rows);
    let sensitive_boxes = detect_sensitive_boxes(inp.blocks);
    let amount_cents = extract_amount_cents(&ocr_text, &scene.category);
    let invoice_no = extract_invoice_no(&rows);

    if let Some(note_title) = note.filter(|s| !s.is_empty()) {
        let conf = scene.confidence.max(0.88);
        let (sr, sf) = format_suggested_filename(&note_title, &scene.category, content_date.as_deref(), inp.epoch, inp.tz, conf, None, inp.orig, inp.style, inp.kind);
        return CaptureAnalysisResult {
            summary: if summary_text.is_empty() { note_title.clone() } else { summary_text },
            display_title: note_title, category: scene.category, app_name, window_title, content_date, confidence: conf, should_rename: sr, suggested_filename: sf,
            sensitive_boxes, ocr_text, amount_cents, invoice_no,
        };
    }

    let eff_chars: usize = meaningful.iter().map(|r| r.text.chars().count()).sum();
    if scene.confidence < RENAME_CONFIDENCE_THRESHOLD && eff_chars < 4 && inp.stddev.is_some_and(|s| s < 5.5) {
        let orig = Path::new(inp.orig).file_name().and_then(|s| s.to_str()).unwrap_or(inp.orig).into();
        return CaptureAnalysisResult {
            display_title: String::new(), category: inp.kind.default_category().into(), app_name, window_title, content_date,
            summary: String::new(), confidence: 0.08, should_rename: false, suggested_filename: orig,
            sensitive_boxes, ocr_text, amount_cents: None, invoice_no: None,
        };
    }

    let title = if scene.confidence >= RENAME_CONFIDENCE_THRESHOLD { scene.title.clone() } else { String::new() };
    let (sr, sf) = format_suggested_filename(&title, &scene.category, content_date.as_deref(), inp.epoch, inp.tz, scene.confidence, None, inp.orig, inp.style, inp.kind);
    CaptureAnalysisResult {
        display_title: title, category: scene.category, app_name, window_title, content_date,
        summary: if summary_text.is_empty() { scene.title } else { summary_text },
        confidence: scene.confidence, should_rename: sr, suggested_filename: sf,
        sensitive_boxes, ocr_text, amount_cents, invoice_no,
    }
}

fn parse_context(v: Option<&JsonValue>) -> Option<CaptureContext> {
    let o = v?;
    let (ra, rt) = (o.get("app_name").and_then(JsonValue::as_str), o.get("window_title").and_then(JsonValue::as_str));
    let app = clean_app_name(ra);
    let win = clean_window_title(rt, ra, app.as_deref());
    (app.is_some() || win.is_some()).then_some(CaptureContext { app_name: app, window_title: win })
}

fn parse_blocks(v: Option<&JsonValue>) -> Vec<OcrTextBlock> {
    v.and_then(JsonValue::as_array).map(|arr| arr.iter().map(|it| {
        let text = it.get("text").and_then(JsonValue::as_str).unwrap_or("").to_string();
        OcrTextBlock {
            text, x: it.get("x").and_then(JsonValue::as_f64).unwrap_or(0.0), y: it.get("y").and_then(JsonValue::as_f64).unwrap_or(0.0),
            w: it.get("w").and_then(JsonValue::as_f64).unwrap_or(0.0), h: it.get("h").and_then(JsonValue::as_f64).unwrap_or(0.0),
            confidence: it.get("confidence").and_then(JsonValue::as_f64).unwrap_or(1.0).clamp(0.0, 1.0),
        }
    }).collect()).unwrap_or_default()
}

fn parse_barcodes(v: Option<&JsonValue>) -> Vec<BarcodeBox> {
    v.and_then(JsonValue::as_array).map(|arr| arr.iter().map(|it| BarcodeBox {
        w: it.get("w").and_then(JsonValue::as_f64).unwrap_or(0.0), h: it.get("h").and_then(JsonValue::as_f64).unwrap_or(0.0),
        confidence: it.get("confidence").and_then(JsonValue::as_f64).unwrap_or(1.0),
    }).collect()).unwrap_or_default()
}

fn resolve_epoch(root: &JsonValue, orig: &str, tz: Option<i32>) -> u64 {
    root.get("captured_epoch").and_then(JsonValue::as_u64).filter(|&e| e > 0)
        .or_else(|| parse_date_from_filename(orig, tz)).unwrap_or_else(now_epoch_secs)
}

pub fn analyze_text_layout_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let orig = root.get("original_filename").and_then(JsonValue::as_str).unwrap_or("");
    let kind = CaptureSourceKind::from_hints(orig, root.get("source_kind").and_then(JsonValue::as_str), root.get("mode_hint").and_then(JsonValue::as_str));
    let tz = root.get("tz_offset_secs").and_then(JsonValue::as_i64).map(|v| v as i32);
    let epoch = resolve_epoch(&root, orig, tz);
    let style = CaptureNamingStyle::from_str_or_default(root.get("naming_style").and_then(JsonValue::as_str));
    let ctx = parse_context(root.get("context"));
    let blocks = parse_blocks(root.get("blocks"));
    let barcodes = parse_barcodes(root.get("barcodes"));
    Ok(analyze_single_frame(&SingleFrameInput {
        blocks: &blocks, barcodes: &barcodes, has_qr: root.get("has_qr_code").and_then(JsonValue::as_bool).unwrap_or(false),
        stddev: root.get("image_stats").and_then(|v| v.get("grayscale_stddev")).and_then(JsonValue::as_f64),
        kind, epoch, tz, ctx: ctx.as_ref(), spoken: root.get("spoken_note").and_then(JsonValue::as_str), orig, style,
    }).to_json())
}

pub fn analyze_video_frames_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let orig = root.get("original_filename").and_then(JsonValue::as_str).unwrap_or("");
    let kind = CaptureSourceKind::from_hints(orig, root.get("source_kind").and_then(JsonValue::as_str).or(Some("recording")), root.get("mode_hint").and_then(JsonValue::as_str));
    let tz = root.get("tz_offset_secs").and_then(JsonValue::as_i64).map(|v| v as i32);
    let epoch = resolve_epoch(&root, orig, tz);
    let style = CaptureNamingStyle::from_str_or_default(root.get("naming_style").and_then(JsonValue::as_str));
    let ctx = parse_context(root.get("context"));
    let frames = root.get("frames").and_then(JsonValue::as_array).ok_or("视频分析输入缺少 frames 数组")?;

    let (mut cat_sc, mut title_sc, mut date_sc) = (BTreeMap::<String, f64>::new(), BTreeMap::<String, f64>::new(), BTreeMap::<String, f64>::new());
    let (mut amt_sc, mut inv_sc) = (BTreeMap::<i64, f64>::new(), BTreeMap::<String, f64>::new());
    let (mut best_sum, mut max_conf) = (String::new(), 0.0_f64);
    let (mut ocr_lines, mut seen_lines) = (Vec::<String>::new(), BTreeSet::<String>::new());
    let (mut sens_boxes, mut seen_sens) = (Vec::<SensitiveBox>::new(), BTreeSet::<(String, String)>::new());

    for f in frames {
        let w = f.get("weight").and_then(JsonValue::as_f64).unwrap_or(1.0).max(1.0);
        let (bl, bc) = (parse_blocks(f.get("blocks")), parse_barcodes(f.get("barcodes")));
        let r = analyze_single_frame(&SingleFrameInput {
            blocks: &bl, barcodes: &bc, has_qr: f.get("has_qr_code").and_then(JsonValue::as_bool).unwrap_or(false),
            stddev: f.get("image_stats").and_then(|v| v.get("grayscale_stddev")).and_then(JsonValue::as_f64),
            kind, epoch, tz, ctx: ctx.as_ref(), spoken: None, orig, style,
        });
        max_conf = max_conf.max(r.confidence);
        let cw = if r.category == "截屏" || r.category == "录屏" { w * 0.4 } else { w * r.confidence.max(0.5) };
        *cat_sc.entry(r.category).or_insert(0.0) += cw;
        if !r.display_title.is_empty() && r.confidence >= RENAME_CONFIDENCE_THRESHOLD { *title_sc.entry(r.display_title).or_insert(0.0) += w * r.confidence; }
        if let Some(d) = r.content_date.filter(|s| !s.is_empty()) { *date_sc.entry(d).or_insert(0.0) += w; }
        if let Some(cents) = r.amount_cents { *amt_sc.entry(cents).or_insert(0.0) += w; }
        if let Some(inv) = r.invoice_no.filter(|s| !s.is_empty()) { *inv_sc.entry(inv).or_insert(0.0) += w; }
        if (best_sum.is_empty() && !r.summary.is_empty()) || (r.summary.chars().count() > best_sum.chars().count() && r.confidence >= 0.5) { best_sum = r.summary; }
        for line in r.ocr_text.lines().map(str::trim).filter(|s| !s.is_empty()) {
            if seen_lines.insert(line.to_string()) { ocr_lines.push(line.to_string()); }
        }
        for bx in r.sensitive_boxes {
            let key = (bx.kind.clone(), bx.masked_preview.clone());
            if seen_sens.insert(key) && !sens_boxes.iter().any(|e| boxes_overlap_heavily(e, &bx)) {
                sens_boxes.push(bx);
            }
        }
    }

    let top = |m: &BTreeMap<String, f64>| m.iter().max_by(|a, b| a.1.total_cmp(b.1)).map(|(k, _)| k.clone());
    let mut cat = top(&cat_sc).unwrap_or_else(|| kind.default_category().into());
    if cat == "截屏" { cat = kind.default_category().into(); }
    let mut title = top(&title_sc).unwrap_or_default();
    let date = top(&date_sc);
    let amount_cents = amt_sc.iter().max_by(|a, b| a.1.total_cmp(b.1)).map(|(k, _)| *k);
    let invoice_no = top(&inv_sc);
    let ocr_text: String = ocr_lines.join("\n").chars().take(2400).collect();
    sens_boxes.sort_by(|a, b| b.y.total_cmp(&a.y).then_with(|| a.x.total_cmp(&b.x)));

    if title.is_empty() {
        if let Some(c) = &ctx {
            let (a, w) = (c.app_name.as_deref().unwrap_or("").trim(), c.window_title.as_deref().unwrap_or("").trim());
            if !a.is_empty() && !w.is_empty() { title = deduplicate_join(a, w); max_conf = max_conf.max(0.72); }
            else if !w.is_empty() { title = w.into(); max_conf = max_conf.max(0.62); }
            else if !a.is_empty() { title = a.into(); max_conf = max_conf.max(0.52); }
        }
    }
    if max_conf < RENAME_CONFIDENCE_THRESHOLD || sanitize_title(&title, 24).chars().count() < 2 { title.clear(); }
    let (sr, sf) = format_suggested_filename(&title, &cat, date.as_deref(), epoch, tz, max_conf, None, orig, style, kind);
    Ok(CaptureAnalysisResult {
        summary: if best_sum.is_empty() { title.clone() } else { best_sum },
        display_title: title, category: cat, app_name: ctx.as_ref().and_then(|c| c.app_name.clone()),
        window_title: ctx.as_ref().and_then(|c| c.window_title.clone()), content_date: date,
        confidence: max_conf, should_rename: sr, suggested_filename: sf,
        sensitive_boxes: sens_boxes, ocr_text, amount_cents, invoice_no,
    }.to_json())
}

pub fn format_capture_filename_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let orig = root.get("original_filename").and_then(JsonValue::as_str).ok_or("缺少 original_filename 参数")?;
    let style_raw = root.get("naming_style").and_then(JsonValue::as_str).ok_or("缺少 naming_style 参数")?.trim();
    if !is_valid_naming_style(style_raw) { return Err(format!("不支持的命名风格 \"{style_raw}\"，可选 date_first / kind_first / content_date_first")); }
    let style = CaptureNamingStyle::from_str_or_default(Some(style_raw));
    let kind = CaptureSourceKind::from_hints(orig, root.get("source_kind").and_then(JsonValue::as_str), root.get("mode_hint").and_then(JsonValue::as_str));
    let tz = root.get("tz_offset_secs").and_then(JsonValue::as_i64).map(|v| v as i32);
    let epoch = resolve_epoch(&root, orig, tz);
    let obj = root.get("analysis").unwrap_or(&root);
    let (sr, sf) = format_suggested_filename(
        obj.get("display_title").and_then(JsonValue::as_str).unwrap_or(""),
        obj.get("category").and_then(JsonValue::as_str).unwrap_or_else(|| kind.default_category()),
        obj.get("content_date").and_then(JsonValue::as_str),
        epoch, tz, obj.get("confidence").and_then(JsonValue::as_f64).unwrap_or(1.0),
        obj.get("should_rename").and_then(JsonValue::as_bool), orig, style, kind,
    );
    Ok(format!("{{\"ok\":true,\"should_rename\":{sr},\"suggested_filename\":{}}}", json_str(&sf)))
}
