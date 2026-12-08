use std::fs;
use std::path::{Path, PathBuf};

use crate::json::{json_str, parse_json, JsonValue};
use crate::platform::{epoch_to_local_datetime, now_epoch_secs, now_local_timestamp};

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
    let items = root.get("items").and_then(JsonValue::as_array).ok_or("缺少 items 列表")?;
    let valid: Vec<&JsonValue> = items.iter().filter(|it| {
        it.get("source_path").and_then(JsonValue::as_str).is_some_and(|p| !p.trim().is_empty() && Path::new(p).exists())
    }).collect();
    if valid.is_empty() { return Err("素材篮中的原始文件已不存在，请重新加入有效截图或录屏".into()); }

    let bundle_dir = unique_dir(Path::new(base_dir), &format!("Agent素材包_{}", now_local_timestamp()));
    fs::create_dir_all(&bundle_dir).map_err(|e| format!("创建素材包目录失败: {e}"))?;
    let manifest_path = bundle_dir.join("manifest.json");
    let markdown_path = bundle_dir.join("素材清单.md");
    let bundle_str = bundle_dir.to_string_lossy().to_string();

    let mut md = vec![
        "# 控台 AI Agent 素材清单".into(), String::new(),
        format!("- 素材包目录：`{bundle_str}`"), format!("- 共包含素材：`{}` 项", valid.len()),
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
    fn opt_s<'a>(it: &'a JsonValue, k: &str) -> Option<&'a str> { it.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()) }
    let opt = opt_s;

    for (idx, it) in valid.iter().enumerate() {
        let src_str = it.get("source_path").and_then(JsonValue::as_str).unwrap_or("");
        let src = Path::new(src_str);
        let kind = it.get("kind").and_then(JsonValue::as_str).unwrap_or("screenshot");
        let tag = match kind { "recording" => "录屏", "annotated" => "口播批注", _ => "截屏" };
        let default_ext = if kind == "recording" { if cfg!(target_os = "windows") { "mp4" } else { "mov" } } else { "png" };
        let ext = src.extension().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or(default_ext);
        let stem = src.file_stem().and_then(|s| s.to_str()).filter(|s| !s.is_empty()).unwrap_or("asset");
        let dest_name = format!("{:02}_{tag}_{stem}.{ext}", idx + 1);
        let dest = bundle_dir.join(&dest_name);
        fs::copy(src, &dest).map_err(|e| format!("复制素材失败({src_str}): {e}"))?;
        let dest_str = dest.to_string_lossy().to_string();

        let dur = it.get("duration_secs").and_then(JsonValue::as_u64);
        let dur_txt = dur.map(|d| format!("（时长 {}）", format_duration(d))).unwrap_or_default();
        let note = opt(it, "note").unwrap_or("");
        let note_suf = if note.is_empty() { String::new() } else { format!(" ｜ 说明：{note}") };

        let meta_pairs = [
            ("分类", opt(it, "category")), ("主题", opt(it, "display_title")),
            ("内容日期", opt(it, "content_date")), ("拍摄时间", opt(it, "captured_at")),
            ("来源应用", opt(it, "app_name")), ("摘要", opt(it, "summary")),
        ];
        let meta: Vec<String> = meta_pairs.iter().filter_map(|(k, v)| v.map(|val| format!("{k}：{val}"))).collect();

        md.push(format!("{}. **[{tag}]** `{dest_name}`{dur_txt}{note_suf}", idx + 1));
        md.push(format!("   - 路径：`{dest_str}`"));
        if !meta.is_empty() { md.push(format!("   - 离线分析：{}", meta.join(" ｜ "))); }
        prompt.push(format!("{}. [{tag}] {dest_str}{dur_txt}{note_suf}", idx + 1));

        let mut fields = vec![
            format!("\"order\":{}", idx + 1), format!("\"kind\":{}", json_str(kind)),
            format!("\"label\":{}", json_str(tag)), format!("\"file_name\":{}", json_str(&dest_name)),
            format!("\"path\":{}", json_str(&dest_str)), format!("\"note\":{}", json_str(note)),
        ];
        if let Some(d) = dur { fields.push(format!("\"duration_secs\":{d}")); }
        for (k, v) in [
            ("display_title", opt(it, "display_title")), ("category", opt(it, "category")),
            ("content_date", opt(it, "content_date")), ("captured_at", opt(it, "captured_at")),
            ("app_name", opt(it, "app_name")), ("summary", opt(it, "summary")),
        ] {
            if let Some(val) = v { fields.push(format!("\"{k}\":{}", json_str(val))); }
        }
        entries.push(format!("{{{}}}", fields.join(",")));
    }

    let dt = epoch_to_local_datetime(now_epoch_secs() as i64, None);
    let created_at = format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}", dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second);
    let manifest_json = format!(
        "{{\"generator\":\"ControlForge\",\"version\":\"0.4.0\",\"created_at\":{},\"bundle_dir\":{},\"items\":[{}]}}",
        json_str(&created_at), json_str(&bundle_str), entries.join(",")
    );
    fs::write(&manifest_path, manifest_json.as_bytes()).map_err(|e| format!("写入 manifest.json 失败: {e}"))?;
    fs::write(&markdown_path, md.join("\n").as_bytes()).map_err(|e| format!("写入素材清单.md 失败: {e}"))?;

    let prompt_text = prompt.join("\n");
    Ok(format!(
        "{{\"ok\":true,\"bundle_dir\":{},\"manifest_path\":{},\"markdown_path\":{},\"prompt_text\":{},\"item_count\":{}}}",
        json_str(&bundle_str), json_str(&manifest_path.to_string_lossy()),
        json_str(&markdown_path.to_string_lossy()), json_str(&prompt_text), valid.len()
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
