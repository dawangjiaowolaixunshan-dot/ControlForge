use std::collections::BTreeSet;
#[cfg(target_os = "macos")]
use std::ffi::CString;
use std::fs;
#[cfg(target_os = "macos")]
use std::os::raw::c_char;
use std::path::{Path, PathBuf};

use crate::analyzer::sanitize_title;
use crate::config::invoice_dedup_key;
use crate::json::{json_str, parse_json, JsonValue};
use crate::platform::{epoch_to_local_datetime, now_epoch_secs, now_local_timestamp};

#[cfg(target_os = "macos")]
extern "C" {
    fn clonefile(src: *const c_char, dst: *const c_char, flags: u32) -> i32;
}

pub fn fast_copy_or_link(src: &Path, dst: &Path) -> Result<&'static str, String> {
    #[cfg(target_os = "macos")]
    {
        if let (Some(s), Some(d)) = (src.to_str(), dst.to_str()) {
            if let (Ok(cs), Ok(cd)) = (CString::new(s), CString::new(d)) {
                if unsafe { clonefile(cs.as_ptr(), cd.as_ptr(), 0) } == 0 {
                    return Ok("clonefile");
                }
            }
        }
    }
    if fs::hard_link(src, dst).is_ok() {
        return Ok("hard_link");
    }
    fs::copy(src, dst).map_err(|e| format!("复制文件失败({}): {e}", src.display()))?;
    Ok("copy")
}

fn opt_s<'a>(it: &'a JsonValue, k: &str) -> Option<&'a str> {
    it.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty())
}

fn condense_text(raw: &str, max_chars: usize) -> String {
    let joined: String = raw
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" / ");
    let cnt = joined.chars().count();
    if cnt <= max_chars {
        joined
    } else {
        format!("{}…", joined.chars().take(max_chars).collect::<String>())
    }
}

fn format_cents_yuan(cents: i64) -> String {
    let sign = if cents < 0 { "-" } else { "" };
    let abs = cents.unsigned_abs();
    format!("{sign}{}.{:02}", abs / 100, abs % 100)
}

fn csv_escape(s: &str) -> String {
    if s.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", s.replace('"', "\"\""))
    } else {
        s.to_string()
    }
}

fn format_duration(secs: u64) -> String {
    let (h, m, s) = (secs / 3600, (secs % 3600) / 60, secs % 60);
    if h > 0 { format!("{h:02}:{m:02}:{s:02}") } else { format!("{m:02}:{s:02}") }
}

fn unique_dir(base: &Path, folder: &str) -> PathBuf {
    let first = base.join(folder);
    if !first.exists() { return first; }
    for idx in 1..1000 {
        let next = base.join(format!("{folder}_{idx}"));
        if !next.exists() { return next; }
    }
    first
}

fn unique_rename_target(dir: &Path, desired_name: &str, src_path: &Path) -> PathBuf {
    let candidate = dir.join(desired_name);
    if !candidate.exists() || paths_same_ignore_case(&candidate, src_path) { return candidate; }
    let stem = Path::new(desired_name).file_stem().and_then(|s| s.to_str()).unwrap_or("capture");
    let ext = Path::new(desired_name).extension().and_then(|s| s.to_str()).unwrap_or("");
    for idx in 1..1000 {
        let next = if ext.is_empty() { dir.join(format!("{stem}_{idx}")) } else { dir.join(format!("{stem}_{idx}.{ext}")) };
        if !next.exists() { return next; }
    }
    candidate
}

fn paths_same_ignore_case(a: &Path, b: &Path) -> bool {
    a.to_string_lossy().eq_ignore_ascii_case(&b.to_string_lossy())
}

fn safe_rename(src: &Path, dst: &Path) -> Result<(), String> {
    if src == dst { return Ok(()); }
    if paths_same_ignore_case(src, dst) {
        let tmp = src.with_extension(format!("cf_tmp_{}", now_epoch_secs()));
        fs::rename(src, &tmp).map_err(|e| format!("临时中转改名失败: {e}"))?;
        if let Err(e) = fs::rename(&tmp, dst) {
            let _ = fs::rename(&tmp, src);
            return Err(format!("最终改名失败: {e}"));
        }
        return Ok(());
    }
    fs::rename(src, dst).map_err(|e| format!("改名失败: {e}"))
}

/// 跨平台同构 AI Agent 素材篮打包引擎（macOS & Windows 共享，100% 同构 manifest.json 与 素材清单.md）
pub fn export_basket_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let base_dir = root.get("base_dir").and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()).ok_or("导出根目录不能为空")?;
    let safe_redact = root.get("safe_redact").and_then(JsonValue::as_bool).unwrap_or(false);
    let items = root.get("items").and_then(JsonValue::as_array).ok_or("缺少 items 列表")?;
    let valid: Vec<&JsonValue> = items.iter().filter(|it| {
        let src_ok = opt_s(it, "source_path").is_some_and(|p| Path::new(p).exists());
        let red_ok = safe_redact && opt_s(it, "redacted_path").is_some_and(|p| Path::new(p).exists());
        src_ok || red_ok
    }).collect();
    if valid.is_empty() { return Err("素材篮中的原始文件已不存在，请重新加入有效截图或录屏".into()); }

    let bundle_dir = unique_dir(Path::new(base_dir), &format!("Agent素材包_{}", now_local_timestamp()));
    fs::create_dir_all(&bundle_dir).map_err(|e| format!("创建素材包目录失败: {e}"))?;
    let manifest_path = bundle_dir.join("manifest.json");
    let markdown_path = bundle_dir.join("素材清单.md");
    let bundle_str = bundle_dir.to_string_lossy().to_string();

    let mut md = vec![
        "# 控台 AI Agent 素材清单".into(), String::new(),
        format!("- 素材包目录：`{bundle_str}`"),
        format!("- 共包含素材：`{}` 项{}", valid.len(), if safe_redact { "（已启用隐私脱敏优先）" } else { "" }),
        String::new(), "## 按序素材清单".into(), String::new(),
    ];
    let mut prompt = vec![
        "以下是由「控台（ControlForge）」采集并按顺序整理的真实屏幕素材（含截图、口播批注与录屏），请结合下列文件路径与说明协助处理我的任务（例如剪辑演示短视频、撰写图文教程、整理需求文档或排查问题）：".into(),
        String::new(),
        format!("素材包目录：{bundle_str}"),
        format!("结构化清单：{}", manifest_path.to_string_lossy()),
        String::new(),
    ];
    let mut entries = Vec::with_capacity(valid.len());
    let (mut cnt_clone, mut cnt_hard, mut cnt_copy) = (0usize, 0usize, 0usize);
    let mut storyboard_seq = 0usize;

    for (idx, it) in valid.iter().enumerate() {
        let redacted_hit = if safe_redact {
            opt_s(it, "redacted_path").filter(|p| Path::new(p).exists())
        } else { None };
        let src_str = redacted_hit.or_else(|| opt_s(it, "source_path")).unwrap_or("");
        let src = Path::new(src_str);
        let kind = it.get("kind").and_then(JsonValue::as_str).unwrap_or("screenshot");
        let tag = match kind { "recording" => "录屏", "annotated" => "口播批注", _ => "截屏" };
        let default_ext = if kind == "recording" { if cfg!(target_os = "windows") { "mp4" } else { "mov" } } else { "png" };
        let ext = src.extension().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or(default_ext);
        let stem = src.file_stem().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("asset");
        let dest_name = format!("{:02}_{tag}_{stem}.{ext}", idx + 1);
        let dest = bundle_dir.join(&dest_name);
        match fast_copy_or_link(src, &dest)? {
            "clonefile" => cnt_clone += 1,
            "hard_link" => cnt_hard += 1,
            _ => cnt_copy += 1,
        }
        let dest_str = dest.to_string_lossy().to_string();

        let dur = it.get("duration_secs").and_then(JsonValue::as_u64);
        let dur_txt = dur.map(|d| format!("（时长 {}）", format_duration(d))).unwrap_or_default();
        let redact_tag = if redacted_hit.is_some() { " [已脱敏]" } else { "" };
        let note = opt_s(it, "note").unwrap_or("");
        let note_suf = if note.is_empty() { String::new() } else { format!(" ｜ 说明：{note}") };

        // 故事板拼图复用
        let mut sb_dest_str: Option<String> = None;
        if let Some(sb_src) = opt_s(it, "storyboard_path").filter(|p| Path::new(p).exists()) {
            let kf_dir = bundle_dir.join("keyframes");
            fs::create_dir_all(&kf_dir).map_err(|e| format!("创建 keyframes 目录失败: {e}"))?;
            storyboard_seq += 1;
            let sb_ext = Path::new(sb_src).extension().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("png");
            let sb_name = format!("{:02}_故事板.{sb_ext}", storyboard_seq);
            let sb_dest = kf_dir.join(&sb_name);
            let _ = fast_copy_or_link(Path::new(sb_src), &sb_dest)?;
            sb_dest_str = Some(sb_dest.to_string_lossy().to_string());
        }

        let timeline_short = opt_s(it, "keyframe_timeline").map(|t| condense_text(t, 400));
        let ocr_short = opt_s(it, "ocr_text").map(|t| condense_text(t, 360));

        let meta_pairs = [
            ("分类", opt_s(it, "category")), ("主题", opt_s(it, "display_title")),
            ("内容日期", opt_s(it, "content_date")), ("拍摄时间", opt_s(it, "captured_at")),
            ("来源应用", opt_s(it, "app_name")), ("摘要", opt_s(it, "summary")),
        ];
        let meta: Vec<String> = meta_pairs.iter().filter_map(|(k, v)| v.map(|val| format!("{k}：{val}"))).collect();

        md.push(format!("{}. **[{tag}]**{redact_tag} `{dest_name}`{dur_txt}{note_suf}", idx + 1));
        md.push(format!("   - 路径：`{dest_str}`"));
        if !meta.is_empty() { md.push(format!("   - 离线分析：{}", meta.join(" ｜ "))); }
        if let Some(ref sb) = sb_dest_str { md.push(format!("   - 故事板拼图：`{sb}`")); }
        if let Some(ref tl) = timeline_short { md.push(format!("   - 关键帧时间线：{tl}")); }
        if let Some(ref ocr) = ocr_short { md.push(format!("   - OCR 文本：{ocr}")); }

        prompt.push(format!("{}. [{tag}]{redact_tag} {dest_str}{dur_txt}{note_suf}", idx + 1));
        if let Some(ref sb) = sb_dest_str { prompt.push(format!("   故事板：{sb}")); }

        let mut fields = vec![
            format!("\"order\":{}", idx + 1), format!("\"kind\":{}", json_str(kind)),
            format!("\"label\":{}", json_str(tag)), format!("\"file_name\":{}", json_str(&dest_name)),
            format!("\"path\":{}", json_str(&dest_str)), format!("\"note\":{}", json_str(note)),
            format!("\"redacted\":{}", redacted_hit.is_some()),
        ];
        if let Some(d) = dur { fields.push(format!("\"duration_secs\":{d}")); }
        for (k, v) in [
            ("display_title", opt_s(it, "display_title")), ("category", opt_s(it, "category")),
            ("content_date", opt_s(it, "content_date")), ("captured_at", opt_s(it, "captured_at")),
            ("app_name", opt_s(it, "app_name")), ("summary", opt_s(it, "summary")),
        ] {
            if let Some(val) = v { fields.push(format!("\"{k}\":{}", json_str(val))); }
        }
        if let Some(ref sb) = sb_dest_str { fields.push(format!("\"storyboard_path\":{}", json_str(sb))); }
        if let Some(ref tl) = timeline_short { fields.push(format!("\"keyframe_timeline\":{}", json_str(tl))); }
        if let Some(ref ocr) = ocr_short { fields.push(format!("\"ocr_text\":{}", json_str(ocr))); }
        entries.push(format!("{{{}}}", fields.join(",")));
    }

    let dt = epoch_to_local_datetime(now_epoch_secs() as i64, None);
    let created_at = format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}", dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second);
    let manifest_json = format!(
        "{{\"generator\":\"ControlForge\",\"version\":{},\"created_at\":{},\"bundle_dir\":{},\"safe_redact\":{safe_redact},\"items\":[{}]}}",
        json_str(env!("CARGO_PKG_VERSION")), json_str(&created_at), json_str(&bundle_str), entries.join(",")
    );
    fs::write(&manifest_path, manifest_json.as_bytes()).map_err(|e| format!("写入 manifest.json 失败: {e}"))?;
    fs::write(&markdown_path, md.join("\n").as_bytes()).map_err(|e| format!("写入素材清单.md 失败: {e}"))?;

    let prompt_text = prompt.join("\n");
    Ok(format!(
        "{{\"ok\":true,\"bundle_dir\":{},\"manifest_path\":{},\"markdown_path\":{},\"prompt_text\":{},\"item_count\":{},\"link_modes\":{{\"clonefile\":{cnt_clone},\"hard_link\":{cnt_hard},\"copy\":{cnt_copy}}}}}",
        json_str(&bundle_str), json_str(&manifest_path.to_string_lossy()),
        json_str(&markdown_path.to_string_lossy()), json_str(&prompt_text), valid.len()
    ))
}

/// 一键归档报销凭证包（含 UTF-8 BOM 明细 CSV 与重复校验汇总）
pub fn export_reimbursement_pack_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let base_dir = opt_s(&root, "base_dir").ok_or("导出根目录不能为空")?;
    let title = opt_s(&root, "title").unwrap_or("报销凭证");
    let items = root.get("items").and_then(JsonValue::as_array).ok_or("缺少 items 列表")?;
    let mut valid: Vec<&JsonValue> = items.iter()
        .filter(|it| opt_s(it, "source_path").is_some_and(|p| Path::new(p).exists()))
        .collect();
    if valid.is_empty() { return Err("没有可导出的有效报销凭证文件".into()); }

    valid.sort_by(|a, b| {
        let da = opt_s(a, "content_date").or_else(|| opt_s(a, "captured_at")).unwrap_or("9999-99-99");
        let db = opt_s(b, "content_date").or_else(|| opt_s(b, "captured_at")).unwrap_or("9999-99-99");
        da.cmp(db)
    });

    let bundle_dir = unique_dir(Path::new(base_dir), &format!("报销凭证包_{}", now_local_timestamp()));
    fs::create_dir_all(&bundle_dir).map_err(|e| format!("创建报销凭证目录失败: {e}"))?;

    let mut csv_lines = vec!["\u{FEFF}序号,日期,分类,标题摘要,金额(元),发票或单号,重复校验,归档文件名".to_string()];
    let mut md_lines = vec![
        format!("# {title} 报销汇总"),
        String::new(),
        format!("- 归档目录：`{}`", bundle_dir.to_string_lossy()),
        String::new(),
    ];

    let mut seen_keys = BTreeSet::<String>::new();
    let mut unique_count = 0usize;
    let mut duplicate_count = 0usize;
    let mut total_amount_cents: i64 = 0;
    let mut table_rows = vec![
        "| 序号 | 日期 | 分类 | 标题摘要 | 金额(元) | 发票或单号 | 重复校验 | 归档文件 |".to_string(),
        "| --- | --- | --- | --- | --- | --- | --- | --- |".to_string(),
    ];

    for (idx, it) in valid.iter().enumerate() {
        let src_str = opt_s(it, "source_path").unwrap_or("");
        let src = Path::new(src_str);
        let content_date = opt_s(it, "content_date");
        let date = content_date.or_else(|| opt_s(it, "captured_at")).unwrap_or("未标注日期");
        let category = opt_s(it, "category").unwrap_or("发票");
        let display_title = opt_s(it, "display_title");
        let summary = opt_s(it, "summary");
        let subj = display_title.or(summary).unwrap_or("凭证");
        let amount_cents = it.get("amount_cents").and_then(JsonValue::as_i64);
        let invoice_no = opt_s(it, "invoice_no");

        let dedup_key = invoice_dedup_key(invoice_no, content_date, display_title, summary, amount_cents);
        let is_dup = dedup_key.as_ref().is_some_and(|k| !seen_keys.insert(k.clone()));
        let dup_label = if is_dup {
            duplicate_count += 1;
            "重复"
        } else {
            unique_count += 1;
            if let Some(c) = amount_cents { total_amount_cents = total_amount_cents.saturating_add(c); }
            "正常"
        };

        let ext = src.extension().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("png");
        let safe_date = sanitize_title(date, 16);
        let safe_subj = sanitize_title(subj, 20);
        let fname = format!(
            "{:02}_{}_{}.{ext}",
            idx + 1,
            if safe_date.is_empty() { "日期未知" } else { &safe_date },
            if safe_subj.is_empty() { "凭证" } else { &safe_subj }
        );
        let dest = bundle_dir.join(&fname);
        let _ = fast_copy_or_link(src, &dest)?;

        let amt_str = amount_cents.map(format_cents_yuan).unwrap_or_default();
        let no_str = invoice_no.unwrap_or("");
        csv_lines.push(format!(
            "{},{},{},{},{},{},{},{}",
            idx + 1,
            csv_escape(date),
            csv_escape(category),
            csv_escape(subj),
            csv_escape(&amt_str),
            csv_escape(no_str),
            csv_escape(dup_label),
            csv_escape(&fname),
        ));
        table_rows.push(format!(
            "| {} | {} | {} | {} | {} | {} | {} | `{}` |",
            idx + 1, date, category, subj,
            if amt_str.is_empty() { "-" } else { &amt_str },
            if no_str.is_empty() { "-" } else { no_str },
            dup_label, fname
        ));
    }

    md_lines.push(format!("- 凭证总数：`{}` 张（有效唯一 `{unique_count}` 张，重复 `{duplicate_count}` 张）", valid.len()));
    md_lines.push(format!("- 去重后报销合计：**{} 元**", format_cents_yuan(total_amount_cents)));
    md_lines.push(String::new());
    md_lines.extend(table_rows);

    let csv_path = bundle_dir.join("报销明细表.csv");
    let summary_path = bundle_dir.join("报销汇总.md");
    fs::write(&csv_path, csv_lines.join("\n").as_bytes()).map_err(|e| format!("写入报销明细表失败: {e}"))?;
    fs::write(&summary_path, md_lines.join("\n").as_bytes()).map_err(|e| format!("写入报销汇总失败: {e}"))?;

    Ok(format!(
        "{{\"ok\":true,\"bundle_dir\":{},\"csv_path\":{},\"summary_path\":{},\"item_count\":{},\"unique_count\":{unique_count},\"duplicate_count\":{duplicate_count},\"total_amount_cents\":{total_amount_cents}}}",
        json_str(&bundle_dir.to_string_lossy()),
        json_str(&csv_path.to_string_lossy()),
        json_str(&summary_path.to_string_lossy()),
        valid.len(),
    ))
}

/// 一键生成 Bug 复现单（含隐私脱敏优先、报错时间线与核心 OCR 文本）
pub fn export_bug_report_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let base_dir = opt_s(&root, "base_dir").ok_or("导出根目录不能为空")?;
    let title = opt_s(&root, "title").unwrap_or("问题复现单");
    let safe_redact = root.get("safe_redact").and_then(JsonValue::as_bool).unwrap_or(true);
    let items = root.get("items").and_then(JsonValue::as_array).ok_or("缺少 items 列表")?;
    let valid: Vec<&JsonValue> = items.iter().filter(|it| {
        let src_ok = opt_s(it, "source_path").is_some_and(|p| Path::new(p).exists());
        let red_ok = safe_redact && opt_s(it, "redacted_path").is_some_and(|p| Path::new(p).exists());
        src_ok || red_ok
    }).collect();
    if valid.is_empty() { return Err("没有可用于生成 Bug 复现单的有效素材".into()); }

    let bundle_dir = unique_dir(Path::new(base_dir), &format!("Bug复现单_{}", now_local_timestamp()));
    fs::create_dir_all(&bundle_dir).map_err(|e| format!("创建 Bug 复现单目录失败: {e}"))?;

    let mut apps = BTreeSet::<String>::new();
    let mut timeline_lines = Vec::<String>::new();
    let mut ocr_sections = Vec::<String>::new();
    let mut attachment_lines = Vec::<String>::new();
    let mut sb_seq = 0usize;

    for (idx, it) in valid.iter().enumerate() {
        let red_hit = if safe_redact {
            opt_s(it, "redacted_path").filter(|p| Path::new(p).exists())
        } else { None };
        let src_str = red_hit.or_else(|| opt_s(it, "source_path")).unwrap_or("");
        let src = Path::new(src_str);
        let kind = it.get("kind").and_then(JsonValue::as_str).unwrap_or("screenshot");
        let tag = match kind { "recording" => "录屏", "annotated" => "口播批注", _ => "截屏" };
        let ext = src.extension().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("png");
        let stem = src.file_stem().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("evidence");
        let dest_name = format!("{:02}_{tag}_{stem}.{ext}", idx + 1);
        let dest = bundle_dir.join(&dest_name);
        let _ = fast_copy_or_link(src, &dest)?;
        let dest_str = dest.to_string_lossy().to_string();

        if let Some(app) = opt_s(it, "app_name") { apps.insert(app.to_string()); }
        let ts = opt_s(it, "captured_at").or_else(|| opt_s(it, "content_date")).unwrap_or("未记录时间");
        let subj = opt_s(it, "display_title").or_else(|| opt_s(it, "summary")).or_else(|| opt_s(it, "note")).unwrap_or(&dest_name);
        let redact_flag = if red_hit.is_some() { " [已脱敏]" } else { "" };

        timeline_lines.push(format!("{}. **[{ts}]** {subj}{redact_flag}（`{dest_name}`）", idx + 1));
        if let Some(kf) = opt_s(it, "keyframe_timeline") {
            timeline_lines.push(format!("   - 视频关键帧时间线：{}", condense_text(kf, 400)));
        }
        attachment_lines.push(format!("- `{dest_str}`{redact_flag}"));

        if let Some(sb_src) = opt_s(it, "storyboard_path").filter(|p| Path::new(p).exists()) {
            let kf_dir = bundle_dir.join("keyframes");
            fs::create_dir_all(&kf_dir).map_err(|e| format!("创建 keyframes 目录失败: {e}"))?;
            sb_seq += 1;
            let sb_ext = Path::new(sb_src).extension().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("png");
            let sb_dest = kf_dir.join(format!("{:02}_故事板.{sb_ext}", sb_seq));
            let _ = fast_copy_or_link(Path::new(sb_src), &sb_dest)?;
            attachment_lines.push(format!("- 故事板：`{}`", sb_dest.to_string_lossy()));
        }

        if let Some(ocr) = opt_s(it, "ocr_text") {
            ocr_sections.push(format!("### 证据 {}：{subj}\n```\n{}\n```", idx + 1, ocr.chars().take(1200).collect::<String>()));
        }
    }

    let dt = epoch_to_local_datetime(now_epoch_secs() as i64, None);
    let created_at = format!("{:04}-{:02}-{:02} {:02}:{:02}:{:02}", dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second);
    let app_list = if apps.is_empty() { "未识别".into() } else { apps.into_iter().collect::<Vec<_>>().join("、") };

    let mut md = vec![
        format!("# Bug 复现单：{title}"),
        String::new(),
        format!("- 生成时间：{created_at}"),
        format!("- 涉及应用：{app_list}"),
        format!("- 隐私脱敏模式：{}", if safe_redact { "已开启（优先附带脱敏图）" } else { "关闭" }),
        String::new(),
        "## 复现与报错时间线".into(),
        String::new(),
    ];
    md.extend(timeline_lines);
    md.push(String::new());
    md.push("## 附图与录屏附件".into());
    md.push(String::new());
    md.extend(attachment_lines);
    if !ocr_sections.is_empty() {
        md.push(String::new());
        md.push("## 核心 OCR 报错文本".into());
        md.push(String::new());
        md.extend(ocr_sections);
    }

    let markdown = md.join("\n");
    let report_path = bundle_dir.join("Bug复现单.md");
    fs::write(&report_path, markdown.as_bytes()).map_err(|e| format!("写入 Bug复现单.md 失败: {e}"))?;

    Ok(format!(
        "{{\"ok\":true,\"bundle_dir\":{},\"report_path\":{},\"markdown\":{},\"item_count\":{}}}",
        json_str(&bundle_dir.to_string_lossy()),
        json_str(&report_path.to_string_lossy()),
        json_str(&markdown),
        valid.len(),
    ))
}

/// 跨平台安全防重名改名与一键逆序撤销引擎
pub fn batch_rename_json(input_json: &str) -> Result<String, String> {
    let root = parse_json(input_json)?;
    let mode = root.get("mode").and_then(JsonValue::as_str).unwrap_or("rename");
    let pairs = root.get("pairs").and_then(JsonValue::as_array).ok_or("缺少 pairs 列表")?;
    let mut applied = Vec::new();
    let mut errors = Vec::new();

    if mode == "undo" {
        for pair in pairs.iter().rev() {
            let orig = pair.get("from").and_then(JsonValue::as_str).unwrap_or("");
            let curr = pair.get("to").and_then(JsonValue::as_str).unwrap_or("");
            let (curr_p, orig_p) = (Path::new(curr), Path::new(orig));
            if !curr_p.exists() { errors.push(format!("文件已不存在: {curr}")); continue; }
            if orig_p.exists() && !paths_same_ignore_case(curr_p, orig_p) {
                errors.push(format!("原路径已有其他文件: {orig}")); continue;
            }
            match safe_rename(curr_p, orig_p) {
                Ok(()) => applied.push(format!("{{\"from\":{},\"to\":{}}}", json_str(curr), json_str(orig))),
                Err(e) => errors.push(e),
            }
        }
    } else {
        for pair in pairs {
            let from = pair.get("from").and_then(JsonValue::as_str).unwrap_or("");
            let to = pair.get("to").and_then(JsonValue::as_str).unwrap_or("");
            let src = Path::new(from);
            if !src.exists() { errors.push(format!("源文件不存在: {from}")); continue; }
            let dst_raw = Path::new(to);
            let dir = dst_raw.parent().filter(|p| !p.as_os_str().is_empty()).or_else(|| src.parent()).unwrap_or_else(|| Path::new("."));
            let desired_name = dst_raw.file_name().and_then(|s| s.to_str()).unwrap_or(to);
            let final_dst = unique_rename_target(dir, desired_name, src);
            match safe_rename(src, &final_dst) {
                Ok(()) => applied.push(format!("{{\"from\":{},\"to\":{}}}", json_str(from), json_str(&final_dst.to_string_lossy()))),
                Err(e) => errors.push(e),
            }
        }
    }

    Ok(format!(
        "{{\"ok\":true,\"succeeded\":{},\"failed\":{},\"applied\":[{}],\"errors\":[{}]}}",
        applied.len(), errors.len(), applied.join(","),
        errors.iter().map(|e| json_str(e)).collect::<Vec<_>>().join(",")
    ))
}
