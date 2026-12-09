mod analyzer;
mod bundle;
mod config;
mod json;
mod mcp;
mod platform;
mod recorder;

#[cfg(test)]
mod tests;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use crate::analyzer::{analyze_text_layout_json, analyze_video_frames_json, format_capture_filename_json};
use crate::bundle::{batch_rename_json, export_basket_json, export_bug_report_json, export_reimbursement_pack_json};
use crate::config::{CaptureRecord, StateStore};
use crate::json::{err_json, json_opt_str, json_str, ok_json, parse_json, JsonValue};
use crate::mcp::{run_cli_json, run_mcp_stdio};
use crate::platform::{
    capture_screenshot, detect_wifi_device, get_dark_mode, get_wifi_status, now_epoch_secs,
    set_dark_mode, set_wifi_enabled, KeepAwakeManager, ScreenshotMode,
};
use crate::recorder::{CaptureRect, RecorderEngine};

struct Runtime {
    recorder: RecorderEngine,
    keep_awake: KeepAwakeManager,
    wifi_device: Option<String>,
}

static RECORD_ID_SEQ: AtomicU64 = AtomicU64::new(1);
fn next_record_id(prefix: &str, ep: u64) -> String {
    let seq = RECORD_ID_SEQ.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}-{ep}-{seq}")
}

static STORE: OnceLock<Mutex<StateStore>> = OnceLock::new();
fn store() -> &'static Mutex<StateStore> {
    STORE.get_or_init(|| Mutex::new(StateStore::load_default()))
}

static RUNTIME: OnceLock<Runtime> = OnceLock::new();
fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| Runtime {
        recorder: RecorderEngine::new(),
        keep_awake: KeepAwakeManager::new(),
        wifi_device: detect_wifi_device(),
    })
}

fn into_c(s: String) -> *mut c_char {
    CString::new(s.replace('\0', " "))
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"message\":\"字符串编码异常\"}").unwrap())
        .into_raw()
}

fn res_c(r: Result<String, String>) -> *mut c_char { into_c(r.unwrap_or_else(|e| err_json(&e))) }

fn opt_c(ptr: *const c_char, trim: bool) -> Result<Option<String>, String> {
    if ptr.is_null() { return Ok(None); }
    let s = unsafe { CStr::from_ptr(ptr).to_str().map_err(|_| "参数不是有效 UTF-8".to_string())? };
    let v = if trim { s.trim() } else { s };
    Ok((!v.is_empty()).then(|| v.into()))
}

fn req_c(ptr: *const c_char, empty_err: &str) -> Result<String, String> {
    opt_c(ptr, true)?.ok_or_else(|| empty_err.into())
}

fn json_endpoint(ptr: *const c_char, empty_err: &str, f: fn(&str) -> Result<String, String>) -> *mut c_char {
    res_c(req_c(ptr, empty_err).and_then(|raw| f(&raw)))
}

#[no_mangle] pub extern "C" fn cf_init() { let _ = store(); let _ = runtime(); }
#[no_mangle] pub extern "C" fn cf_shutdown() { if let Some(rt) = RUNTIME.get() { rt.recorder.shutdown(); rt.keep_awake.shutdown(); } }
#[no_mangle] pub extern "C" fn cf_string_free(ptr: *mut c_char) { if !ptr.is_null() { unsafe { let _ = CString::from_raw(ptr); } } }

#[no_mangle]
pub extern "C" fn cf_get_snapshot() -> *mut c_char {
    let rt = runtime();
    let (rec, keep, wifi, dark) = (rt.recorder.snapshot(true), rt.keep_awake.is_active(), get_wifi_status(rt.wifi_device.as_deref()), get_dark_mode());
    let (cfg, hist) = {
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        (s.config.to_json(), s.history_to_json())
    };
    into_c(format!("{{\"ok\":true,\"recorder\":{},\"keep_awake\":{keep},\"wifi\":{},\"dark_mode\":{dark},\"config\":{cfg},\"history\":{hist}}}", rec.to_json(), wifi.to_json()))
}

#[no_mangle]
pub extern "C" fn cf_get_light_snapshot() -> *mut c_char {
    let rt = runtime();
    let (rec, keep) = (rt.recorder.snapshot(false), rt.keep_awake.is_active());
    let (cfg, hist) = {
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        (s.config.to_json(), s.history_to_json())
    };
    into_c(format!("{{\"ok\":true,\"recorder\":{},\"keep_awake\":{keep},\"config\":{cfg},\"history\":{hist}}}", rec.to_json()))
}

#[no_mangle]
pub extern "C" fn cf_start_recording_fullscreen(with_mic: bool, show_clicks: bool) -> *mut c_char {
    let rt = runtime();
    let dir = store().lock().unwrap_or_else(|e| e.into_inner()).config.recording_dir.clone();
    res_c(rt.recorder.start_fullscreen(&dir, with_mic, show_clicks).map(|s| ok_json("全屏录屏已开始", &format!("\"recorder\":{}", s.to_json()))))
}

#[no_mangle]
pub extern "C" fn cf_start_recording_fullscreen_display(display_index: u32, with_mic: bool, show_clicks: bool) -> *mut c_char {
    let rt = runtime();
    let dir = store().lock().unwrap_or_else(|e| e.into_inner()).config.recording_dir.clone();
    res_c(rt.recorder.start_fullscreen_on_display(display_index, &dir, with_mic, show_clicks).map(|s| ok_json("全屏录屏已开始", &format!("\"recorder\":{}", s.to_json()))))
}

#[no_mangle]
pub extern "C" fn cf_start_recording_region(x: i32, y: i32, width: i32, height: i32, with_mic: bool, show_clicks: bool) -> *mut c_char {
    let rt = runtime();
    let dir = store().lock().unwrap_or_else(|e| e.into_inner()).config.recording_dir.clone();
    res_c(rt.recorder.start_region(CaptureRect { x, y, width, height }, &dir, with_mic, show_clicks).map(|s| ok_json("选区录屏已开始", &format!("\"recorder\":{}", s.to_json()))))
}

#[no_mangle]
pub extern "C" fn cf_stop_recording() -> *mut c_char {
    let rt = runtime();
    res_c(rt.recorder.stop().map(|out| {
        if let Some(ref path) = out.path {
            let ep = now_epoch_secs();
            let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
            s.sync_from_disk_if_changed();
            s.push_record(CaptureRecord {
                id: next_record_id("rec", ep), kind: "recording".into(), mode: out.mode.clone(), path: path.clone(),
                created_at_epoch: ep, size_bytes: out.size_bytes, duration_secs: Some(out.duration_secs),
                display_title: None, content_date: None, category: None, app_name: None, summary: None,
                ocr_text: None, amount_cents: None, invoice_no: None, sensitive_count: None,
                storyboard_path: None, keyframe_timeline: None,
            });
        }
        let msg = if out.forced_kill { "录屏超时已强制终止并复位" } else if out.path.is_some() { "录屏已停止并保存" } else { "录屏已停止（未检测到有效文件）" };
        ok_json(msg, &format!("\"path\":{},\"size_bytes\":{},\"duration_secs\":{},\"forced_kill\":{}", json_opt_str(out.path.as_deref()), out.size_bytes, out.duration_secs, out.forced_kill))
    }))
}

#[no_mangle]
pub extern "C" fn cf_emergency_reset_recording() -> *mut c_char {
    let (own, ext) = runtime().recorder.emergency_reset(true);
    let msg = match (own, ext) {
        (true, n) if n > 0 => format!("已强制终止本控台录屏并清理 {n} 个系统残留录屏进程，全部已复位"),
        (true, 0) => "已强制终止本控台录屏并复位状态".into(),
        (false, n) if n > 0 => format!("已强制清理 {n} 个苹果系统卡死录屏进程，状态已复位"),
        _ => "当前没有卡死的录屏进程，状态已确认处于空闲".into(),
    };
    into_c(ok_json(&msg, &format!("\"killed_own\":{own},\"killed_external\":{ext}")))
}

#[no_mangle]
pub extern "C" fn cf_take_screenshot(mode: i32) -> *mut c_char {
    let parsed = match ScreenshotMode::from_code(mode) { Ok(m) => m, Err(e) => return into_c(err_json(&e)) };
    let (dir, auto_copy) = {
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        (s.config.screenshot_dir.clone(), s.config.auto_copy_screenshot)
    };
    res_c(capture_screenshot(parsed, &dir).map(|out| {
        if out.cancelled { return ok_json("已取消截屏", &format!("\"cancelled\":true,\"path\":null,\"auto_copy\":{auto_copy}")); }
        if let Some(ref path) = out.path {
            let ep = now_epoch_secs();
            let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
            s.sync_from_disk_if_changed();
            s.push_record(CaptureRecord {
                id: next_record_id("shot", ep), kind: "screenshot".into(), mode: out.mode.clone(), path: path.clone(),
                created_at_epoch: ep, size_bytes: out.size_bytes, duration_secs: None,
                display_title: None, content_date: None, category: None, app_name: None, summary: None,
                ocr_text: None, amount_cents: None, invoice_no: None, sensitive_count: None,
                storyboard_path: None, keyframe_timeline: None,
            });
        }
        ok_json("极速截屏已完成", &format!("\"cancelled\":false,\"path\":{},\"size_bytes\":{},\"auto_copy\":{auto_copy},\"mode\":{}", json_opt_str(out.path.as_deref()), out.size_bytes, json_str(&out.mode)))
    }))
}

#[no_mangle]
pub extern "C" fn cf_take_temp_region_screenshot() -> *mut c_char {
    let dir = std::env::temp_dir().join("ControlForgeTemp").to_string_lossy().to_string();
    res_c(capture_screenshot(ScreenshotMode::Region, &dir).map(|out| {
        if out.cancelled { ok_json("已取消选区", "\"cancelled\":true,\"path\":null") }
        else { ok_json("临时选区已捕获", &format!("\"cancelled\":false,\"path\":{},\"size_bytes\":{}", json_opt_str(out.path.as_deref()), out.size_bytes)) }
    }))
}

#[no_mangle]
pub extern "C" fn cf_register_capture_record(kind: *const c_char, mode: *const c_char, path: *const c_char, duration_secs: i64) -> *mut c_char {
    let r = (|| -> Result<String, String> {
        let (k, m, p) = (req_c(kind, "记录参数为空")?, req_c(mode, "记录参数为空")?, req_c(path, "记录参数为空")?);
        let size = std::fs::metadata(&p).map(|m| m.len()).unwrap_or(0);
        let ep = now_epoch_secs();
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        s.push_record(CaptureRecord {
            id: next_record_id("ext", ep), kind: k, mode: m, path: p.clone(), created_at_epoch: ep, size_bytes: size,
            duration_secs: (duration_secs >= 0).then_some(duration_secs as u64),
            display_title: None, content_date: None, category: None, app_name: None, summary: None,
            ocr_text: None, amount_cents: None, invoice_no: None, sensitive_count: None,
            storyboard_path: None, keyframe_timeline: None,
        });
        Ok(ok_json("已写入最近记录", &format!("\"path\":{},\"size_bytes\":{size}", json_str(&p))))
    })();
    res_c(r)
}

#[no_mangle]
pub extern "C" fn cf_remove_history_item(path: *const c_char, delete_file: bool) -> *mut c_char {
    res_c(opt_c(path, false).and_then(|p| {
        let p = p.ok_or("路径为空")?;
        if delete_file { let _ = std::fs::remove_file(&p); }
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        let removed = s.remove_record_by_path(&p);
        Ok(ok_json(if delete_file { "已删除文件并移除记录" } else { "已从最近记录移除" }, &format!("\"removed\":{removed}")))
    }))
}

#[no_mangle]
pub extern "C" fn cf_set_keep_awake(enabled: bool) -> *mut c_char {
    res_c(runtime().keep_awake.set_enabled(enabled).map(|a| ok_json(if a { "已开启防息屏休眠" } else { "已关闭防息屏休眠" }, &format!("\"keep_awake\":{a}"))))
}

#[no_mangle]
pub extern "C" fn cf_set_wifi_enabled(enabled: bool) -> *mut c_char {
    res_c(set_wifi_enabled(runtime().wifi_device.as_deref(), enabled).map(|st| ok_json(if st.powered_on { "无线网络已开启" } else { "无线网络已关闭" }, &format!("\"wifi\":{}", st.to_json()))))
}

#[no_mangle]
pub extern "C" fn cf_set_dark_mode(enabled: bool) -> *mut c_char {
    res_c(set_dark_mode(enabled).map(|d| ok_json(if d { "已切换为深色外观" } else { "已切换为浅色外观" }, &format!("\"dark_mode\":{d}"))))
}

#[no_mangle]
pub extern "C" fn cf_update_config(config_json: *const c_char) -> *mut c_char {
    res_c(req_c(config_json, "配置参数为空").and_then(|raw| {
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        s.config.apply_json_patch(&raw)?;
        s.save()?;
        Ok(ok_json("配置已保存", &format!("\"config\":{}", s.config.to_json())))
    }))
}

#[no_mangle]
pub extern "C" fn cf_clear_history() -> *mut c_char {
    let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
    s.sync_from_disk_if_changed();
    s.clear_history();
    into_c(ok_json("最近记录已清空", ""))
}

#[no_mangle]
pub extern "C" fn cf_update_capture_metadata(
    old_path: *const c_char, new_path: *const c_char, display_title: *const c_char,
    content_date: *const c_char, category: *const c_char, app_name: *const c_char, summary: *const c_char,
) -> *mut c_char {
    let r = (|| -> Result<String, String> {
        let old = opt_c(old_path, false)?.ok_or("原文件路径参数为空")?;
        let new_p = opt_c(new_path, false)?;
        let target = new_p.as_deref().unwrap_or(&old);
        let size = std::fs::metadata(target).ok().map(|m| m.len()).filter(|&n| n > 0);
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        let updated = s.update_record_metadata(
            &old, new_p.as_deref(), size, opt_c(display_title, true)?, opt_c(content_date, true)?,
            opt_c(category, true)?, opt_c(app_name, true)?, opt_c(summary, true)?,
        )?;
        Ok(ok_json(if updated { "记录元数据已更新" } else { "未找到对应记录，已跳过更新" }, &format!("\"updated\":{updated},\"path\":{}", json_str(target))))
    })();
    res_c(r)
}

#[no_mangle] pub extern "C" fn cf_analyze_text_layout_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "分析输入 JSON 为空", analyze_text_layout_json) }
#[no_mangle] pub extern "C" fn cf_analyze_video_frames_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "视频帧分析输入 JSON 为空", analyze_video_frames_json) }
#[no_mangle] pub extern "C" fn cf_format_capture_filename_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "命名格式化输入 JSON 为空", format_capture_filename_json) }
#[no_mangle] pub extern "C" fn cf_export_basket_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "素材篮输入 JSON 为空", export_basket_json) }
#[no_mangle] pub extern "C" fn cf_batch_rename_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "批量改名输入 JSON 为空", batch_rename_json) }
#[no_mangle] pub extern "C" fn cf_export_reimbursement_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "报销打包输入 JSON 为空", export_reimbursement_pack_json) }
#[no_mangle] pub extern "C" fn cf_export_bug_report_json(j: *const c_char) -> *mut c_char { json_endpoint(j, "Bug复现单输入 JSON 为空", export_bug_report_json) }

#[no_mangle]
pub extern "C" fn cf_search_history_json(query_json: *const c_char) -> *mut c_char {
    res_c(req_c(query_json, "检索参数 JSON 为空").and_then(|raw| {
        let root = parse_json(&raw)?;
        let opt = |k: &str| root.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        let q = opt("query").unwrap_or_default();
        let cat = opt("category");
        let month = opt("month");
        let kind = opt("kind");
        let limit = root.get("limit").and_then(JsonValue::as_u64).map(|n| usize::try_from(n).unwrap_or(usize::MAX)).unwrap_or(0);
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        Ok(s.search_history(&q, cat.as_deref(), month.as_deref(), kind.as_deref(), limit))
    }))
}

#[no_mangle]
pub extern "C" fn cf_get_basket_json() -> *mut c_char {
    let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
    s.sync_from_disk_if_changed();
    into_c(format!("{{\"ok\":true,\"count\":{},\"items\":{}}}", s.basket.len(), s.basket_to_json()))
}

#[no_mangle]
pub extern "C" fn cf_save_basket_json(basket_json: *const c_char) -> *mut c_char {
    res_c(req_c(basket_json, "素材篮 JSON 为空").and_then(|raw| {
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        s.replace_basket_from_json(&raw)?;
        Ok(ok_json("素材篮已保存", &format!("\"count\":{}", s.basket.len())))
    }))
}

#[no_mangle]
pub extern "C" fn cf_update_capture_metadata_json(payload_json: *const c_char) -> *mut c_char {
    res_c(req_c(payload_json, "元数据更新 JSON 为空").and_then(|raw| {
        let root = parse_json(&raw)?;
        let opt = |k: &str| root.get(k).and_then(JsonValue::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
        let old = opt("old_path").ok_or("缺少 old_path 参数")?;
        let new_p = opt("new_path");
        let target = new_p.as_deref().unwrap_or(&old);
        let size = std::fs::metadata(target).ok().map(|m| m.len()).filter(|&n| n > 0);
        let mut s = store().lock().unwrap_or_else(|e| e.into_inner());
        s.sync_from_disk_if_changed();
        let updated = s.update_record_metadata_ext(
            &old,
            new_p.as_deref(),
            size,
            opt("display_title"),
            opt("content_date"),
            opt("category"),
            opt("app_name"),
            opt("summary"),
            opt("ocr_text"),
            root.get("amount_cents").and_then(JsonValue::as_i64),
            opt("invoice_no"),
            root.get("sensitive_count").and_then(JsonValue::as_u64).map(|n| n as u32),
            opt("storyboard_path"),
            opt("keyframe_timeline"),
            true,
        )?;
        Ok(ok_json(
            if updated { "记录扩展元数据已更新" } else { "未找到对应记录，已跳过更新" },
            &format!("\"updated\":{updated},\"path\":{}", json_str(target)),
        ))
    }))
}

#[no_mangle]
pub extern "C" fn cf_run_mcp_stdio() -> i32 {
    run_mcp_stdio(store())
}

#[no_mangle]
pub extern "C" fn cf_run_cli_json(args_json: *const c_char) -> *mut c_char {
    res_c(req_c(args_json, "CLI 参数 JSON 为空").and_then(|raw| run_cli_json(store(), &raw)))
}
