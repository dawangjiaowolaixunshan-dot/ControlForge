mod analyzer;
mod config;
mod json;
mod platform;
mod recorder;

#[cfg(test)]
mod tests;

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Mutex, OnceLock};

use crate::analyzer::{
    analyze_text_layout_json, analyze_video_frames_json, format_capture_filename_json,
};
use crate::config::{CaptureRecord, StateStore};
use crate::json::{err_json, json_opt_str, json_str, ok_json};
use crate::platform::{
    capture_screenshot, detect_wifi_device, get_dark_mode, get_wifi_status, now_epoch_secs,
    set_dark_mode, set_wifi_enabled, KeepAwakeManager, ScreenshotMode,
};
use crate::recorder::{CaptureRect, RecorderEngine};

struct Runtime {
    store: Mutex<StateStore>,
    recorder: RecorderEngine,
    keep_awake: KeepAwakeManager,
    wifi_device: Option<String>,
}

impl Runtime {
    fn new() -> Self {
        Self {
            store: Mutex::new(StateStore::load_default()),
            recorder: RecorderEngine::new(),
            keep_awake: KeepAwakeManager::new(),
            wifi_device: detect_wifi_device(),
        }
    }
}

static RUNTIME: OnceLock<Runtime> = OnceLock::new();

fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(Runtime::new)
}

fn into_c_string(s: String) -> *mut c_char {
    let clean = s.replace('\0', " ");
    CString::new(clean)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"message\":\"字符串编码异常\"}").unwrap())
        .into_raw()
}

#[no_mangle]
pub extern "C" fn cf_init() {
    let _ = runtime();
}

#[no_mangle]
pub extern "C" fn cf_shutdown() {
    if let Some(rt) = RUNTIME.get() {
        rt.recorder.shutdown();
        rt.keep_awake.shutdown();
    }
}

#[no_mangle]
pub extern "C" fn cf_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[no_mangle]
pub extern "C" fn cf_get_snapshot() -> *mut c_char {
    let rt = runtime();
    let rec = rt.recorder.snapshot(true);
    let keep_awake = rt.keep_awake.is_active();
    let wifi = get_wifi_status(rt.wifi_device.as_deref());
    let dark_mode = get_dark_mode();
    let (config_json, history_json) = {
        let store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
        (store.config.to_json(), store.history_to_json())
    };

    let payload = format!(
        "{{\"ok\":true,\"recorder\":{},\"keep_awake\":{},\"wifi\":{},\"dark_mode\":{},\"config\":{},\"history\":{}}}",
        rec.to_json(),
        keep_awake,
        wifi.to_json(),
        dark_mode,
        config_json,
        history_json,
    );
    into_c_string(payload)
}

#[no_mangle]
pub extern "C" fn cf_get_light_snapshot() -> *mut c_char {
    let rt = runtime();
    let rec = rt.recorder.snapshot(false);
    let keep_awake = rt.keep_awake.is_active();
    let (config_json, history_json) = {
        let store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
        (store.config.to_json(), store.history_to_json())
    };
    let payload = format!(
        "{{\"ok\":true,\"recorder\":{},\"keep_awake\":{},\"config\":{},\"history\":{}}}",
        rec.to_json(),
        keep_awake,
        config_json,
        history_json,
    );
    into_c_string(payload)
}

#[no_mangle]
pub extern "C" fn cf_start_recording_fullscreen(with_mic: bool, show_clicks: bool) -> *mut c_char {
    let rt = runtime();
    let dir = {
        let store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
        store.config.recording_dir.clone()
    };
    match rt.recorder.start_fullscreen(&dir, with_mic, show_clicks) {
        Ok(snap) => into_c_string(ok_json(
            "全屏录屏已开始",
            &format!("\"recorder\":{}", snap.to_json()),
        )),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_start_recording_region(
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    with_mic: bool,
    show_clicks: bool,
) -> *mut c_char {
    let rt = runtime();
    let dir = {
        let store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
        store.config.recording_dir.clone()
    };
    let rect = CaptureRect {
        x,
        y,
        width,
        height,
    };
    match rt.recorder.start_region(rect, &dir, with_mic, show_clicks) {
        Ok(snap) => into_c_string(ok_json(
            "选区录屏已开始",
            &format!("\"recorder\":{}", snap.to_json()),
        )),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_stop_recording() -> *mut c_char {
    let rt = runtime();
    match rt.recorder.stop() {
        Ok(outcome) => {
            if let Some(ref path) = outcome.path {
                let mut store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
                let epoch = now_epoch_secs();
                store.push_record(CaptureRecord {
                    id: format!("rec-{epoch}"),
                    kind: "recording".to_string(),
                    mode: outcome.mode.clone(),
                    path: path.clone(),
                    created_at_epoch: epoch,
                    size_bytes: outcome.size_bytes,
                    duration_secs: Some(outcome.duration_secs),
                    display_title: None,
                    content_date: None,
                    category: None,
                    app_name: None,
                    summary: None,
                });
            }
            let msg = if outcome.forced_kill {
                "录屏超时已强制终止并复位"
            } else if outcome.path.is_some() {
                "录屏已停止并保存"
            } else {
                "录屏已停止（未检测到有效文件）"
            };
            let extra = format!(
                "\"path\":{},\"size_bytes\":{},\"duration_secs\":{},\"forced_kill\":{}",
                json_opt_str(outcome.path.as_deref()),
                outcome.size_bytes,
                outcome.duration_secs,
                outcome.forced_kill
            );
            into_c_string(ok_json(msg, &extra))
        }
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_emergency_reset_recording() -> *mut c_char {
    let rt = runtime();
    let (killed_own, killed_ext) = rt.recorder.emergency_reset(true);
    let msg = match (killed_own, killed_ext) {
        (true, n) if n > 0 => format!("已强制终止本控台录屏并清理 {n} 个系统残留录屏进程，全部已复位"),
        (true, 0) => "已强制终止本控台录屏并复位状态".to_string(),
        (false, n) if n > 0 => format!("已强制清理 {n} 个苹果系统卡死录屏进程，状态已复位"),
        _ => "当前没有卡死的录屏进程，状态已确认处于空闲".to_string(),
    };
    let extra = format!(
        "\"killed_own\":{},\"killed_external\":{}",
        killed_own, killed_ext
    );
    into_c_string(ok_json(&msg, &extra))
}

#[no_mangle]
pub extern "C" fn cf_take_screenshot(mode: i32) -> *mut c_char {
    let rt = runtime();
    let parsed_mode = match ScreenshotMode::from_code(mode) {
        Ok(m) => m,
        Err(err) => return into_c_string(err_json(&err)),
    };
    let (dir, auto_copy) = {
        let store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
        (
            store.config.screenshot_dir.clone(),
            store.config.auto_copy_screenshot,
        )
    };

    match capture_screenshot(parsed_mode, &dir) {
        Ok(outcome) => {
            if outcome.cancelled {
                let extra = format!(
                    "\"cancelled\":true,\"path\":null,\"auto_copy\":{}",
                    auto_copy
                );
                return into_c_string(ok_json("已取消截屏", &extra));
            }
            if let Some(ref path) = outcome.path {
                let mut store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
                let epoch = now_epoch_secs();
                store.push_record(CaptureRecord {
                    id: format!("shot-{epoch}"),
                    kind: "screenshot".to_string(),
                    mode: outcome.mode.clone(),
                    path: path.clone(),
                    created_at_epoch: epoch,
                    size_bytes: outcome.size_bytes,
                    duration_secs: None,
                    display_title: None,
                    content_date: None,
                    category: None,
                    app_name: None,
                    summary: None,
                });
            }
            let extra = format!(
                "\"cancelled\":false,\"path\":{},\"size_bytes\":{},\"auto_copy\":{},\"mode\":{}",
                json_opt_str(outcome.path.as_deref()),
                outcome.size_bytes,
                auto_copy,
                json_str(&outcome.mode),
            );
            into_c_string(ok_json("极速截屏已完成", &extra))
        }
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_take_temp_region_screenshot() -> *mut c_char {
    let temp_dir = std::env::temp_dir().join("ControlForgeTemp");
    let dir_str = temp_dir.to_string_lossy().to_string();
    match capture_screenshot(ScreenshotMode::Region, &dir_str) {
        Ok(outcome) => {
            if outcome.cancelled {
                return into_c_string(ok_json("已取消选区", "\"cancelled\":true,\"path\":null"));
            }
            let extra = format!(
                "\"cancelled\":false,\"path\":{},\"size_bytes\":{}",
                json_opt_str(outcome.path.as_deref()),
                outcome.size_bytes,
            );
            into_c_string(ok_json("临时选区已捕获", &extra))
        }
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_register_capture_record(
    kind: *const c_char,
    mode: *const c_char,
    path: *const c_char,
    duration_secs: i64,
) -> *mut c_char {
    if kind.is_null() || mode.is_null() || path.is_null() {
        return into_c_string(err_json("记录参数为空"));
    }
    let (kind_str, mode_str, path_str) = unsafe {
        let Ok(k) = CStr::from_ptr(kind).to_str() else {
            return into_c_string(err_json("类型编码无效"));
        };
        let Ok(m) = CStr::from_ptr(mode).to_str() else {
            return into_c_string(err_json("模式编码无效"));
        };
        let Ok(p) = CStr::from_ptr(path).to_str() else {
            return into_c_string(err_json("路径编码无效"));
        };
        (k.to_string(), m.to_string(), p.to_string())
    };
    let size_bytes = std::fs::metadata(&path_str).map(|m| m.len()).unwrap_or(0);
    let rt = runtime();
    let mut store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
    let epoch = now_epoch_secs();
    store.push_record(CaptureRecord {
        id: format!("ext-{epoch}"),
        kind: kind_str,
        mode: mode_str,
        path: path_str.clone(),
        created_at_epoch: epoch,
        size_bytes,
        duration_secs: if duration_secs >= 0 {
            Some(duration_secs as u64)
        } else {
            None
        },
        display_title: None,
        content_date: None,
        category: None,
        app_name: None,
        summary: None,
    });
    into_c_string(ok_json(
        "已写入最近记录",
        &format!("\"path\":{},\"size_bytes\":{}", json_str(&path_str), size_bytes),
    ))
}

#[no_mangle]
pub extern "C" fn cf_set_keep_awake(enabled: bool) -> *mut c_char {
    let rt = runtime();
    match rt.keep_awake.set_enabled(enabled) {
        Ok(active) => into_c_string(ok_json(
            if active { "已开启防息屏休眠" } else { "已关闭防息屏休眠" },
            &format!("\"keep_awake\":{active}"),
        )),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_set_wifi_enabled(enabled: bool) -> *mut c_char {
    let rt = runtime();
    match set_wifi_enabled(rt.wifi_device.as_deref(), enabled) {
        Ok(status) => into_c_string(ok_json(
            if status.powered_on {
                "无线网络已开启"
            } else {
                "无线网络已关闭"
            },
            &format!("\"wifi\":{}", status.to_json()),
        )),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_set_dark_mode(enabled: bool) -> *mut c_char {
    match set_dark_mode(enabled) {
        Ok(is_dark) => into_c_string(ok_json(
            if is_dark { "已切换为深色外观" } else { "已切换为浅色外观" },
            &format!("\"dark_mode\":{is_dark}"),
        )),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_update_config(config_json: *const c_char) -> *mut c_char {
    if config_json.is_null() {
        return into_c_string(err_json("配置参数为空"));
    }
    let raw = unsafe {
        match CStr::from_ptr(config_json).to_str() {
            Ok(s) => s,
            Err(_) => return into_c_string(err_json("配置参数不是有效 UTF-8")),
        }
    };
    let rt = runtime();
    let mut store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
    if let Err(err) = store.config.apply_json_patch(raw) {
        return into_c_string(err_json(&err));
    }
    if let Err(err) = store.save() {
        return into_c_string(err_json(&err));
    }
    into_c_string(ok_json(
        "配置已保存",
        &format!("\"config\":{}", store.config.to_json()),
    ))
}

#[no_mangle]
pub extern "C" fn cf_clear_history() -> *mut c_char {
    let rt = runtime();
    let mut store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
    store.clear_history();
    into_c_string(ok_json("最近记录已清空", ""))
}

fn read_opt_c_str(ptr: *const c_char, trim_whitespace: bool) -> Result<Option<String>, String> {
    if ptr.is_null() {
        return Ok(None);
    }
    let raw = unsafe {
        CStr::from_ptr(ptr)
            .to_str()
            .map_err(|_| "参数不是有效 UTF-8".to_string())?
    };
    let candidate = if trim_whitespace { raw.trim() } else { raw };
    if candidate.is_empty() {
        Ok(None)
    } else {
        Ok(Some(candidate.to_string()))
    }
}

#[no_mangle]
pub extern "C" fn cf_update_capture_metadata(
    old_path: *const c_char,
    new_path: *const c_char,
    display_title: *const c_char,
    content_date: *const c_char,
    category: *const c_char,
    app_name: *const c_char,
    summary: *const c_char,
) -> *mut c_char {
    let old_path_str = match read_opt_c_str(old_path, false) {
        Ok(Some(s)) => s,
        Ok(None) => return into_c_string(err_json("原文件路径参数为空")),
        Err(err) => return into_c_string(err_json(&err)),
    };
    let new_path_opt = match read_opt_c_str(new_path, false) {
        Ok(v) => v,
        Err(err) => return into_c_string(err_json(&err)),
    };
    let display_title_opt = match read_opt_c_str(display_title, true) {
        Ok(v) => v,
        Err(err) => return into_c_string(err_json(&err)),
    };
    let content_date_opt = match read_opt_c_str(content_date, true) {
        Ok(v) => v,
        Err(err) => return into_c_string(err_json(&err)),
    };
    let category_opt = match read_opt_c_str(category, true) {
        Ok(v) => v,
        Err(err) => return into_c_string(err_json(&err)),
    };
    let app_name_opt = match read_opt_c_str(app_name, true) {
        Ok(v) => v,
        Err(err) => return into_c_string(err_json(&err)),
    };
    let summary_opt = match read_opt_c_str(summary, true) {
        Ok(v) => v,
        Err(err) => return into_c_string(err_json(&err)),
    };

    let target_path = new_path_opt.as_deref().unwrap_or(&old_path_str);
    let size_bytes = std::fs::metadata(target_path)
        .ok()
        .map(|m| m.len())
        .filter(|&len| len > 0);

    let rt = runtime();
    let mut store = rt.store.lock().unwrap_or_else(|e| e.into_inner());
    match store.update_record_metadata(
        &old_path_str,
        new_path_opt.as_deref(),
        size_bytes,
        display_title_opt,
        content_date_opt,
        category_opt,
        app_name_opt,
        summary_opt,
    ) {
        Ok(updated) => into_c_string(ok_json(
            if updated { "记录元数据已更新" } else { "未找到对应记录，已跳过更新" },
            &format!("\"updated\":{},\"path\":{}", updated, json_str(target_path)),
        )),
        Err(err) => into_c_string(err_json(&err)),
    }
}

fn read_required_c_json(ptr: *const c_char, empty_err: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(empty_err.to_string());
    }
    let s = unsafe {
        CStr::from_ptr(ptr)
            .to_str()
            .map_err(|_| "输入 JSON 不是有效 UTF-8".to_string())?
    };
    if s.trim().is_empty() {
        return Err(empty_err.to_string());
    }
    Ok(s.to_string())
}

#[no_mangle]
pub extern "C" fn cf_analyze_text_layout_json(input_json: *const c_char) -> *mut c_char {
    let raw = match read_required_c_json(input_json, "分析输入 JSON 为空") {
        Ok(s) => s,
        Err(err) => return into_c_string(err_json(&err)),
    };
    match analyze_text_layout_json(&raw) {
        Ok(out) => into_c_string(out),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_analyze_video_frames_json(input_json: *const c_char) -> *mut c_char {
    let raw = match read_required_c_json(input_json, "视频帧分析输入 JSON 为空") {
        Ok(s) => s,
        Err(err) => return into_c_string(err_json(&err)),
    };
    match analyze_video_frames_json(&raw) {
        Ok(out) => into_c_string(out),
        Err(err) => into_c_string(err_json(&err)),
    }
}

#[no_mangle]
pub extern "C" fn cf_format_capture_filename_json(input_json: *const c_char) -> *mut c_char {
    let raw = match read_required_c_json(input_json, "命名格式化输入 JSON 为空") {
        Ok(s) => s,
        Err(err) => return into_c_string(err_json(&err)),
    };
    match format_capture_filename_json(&raw) {
        Ok(out) => into_c_string(out),
        Err(err) => into_c_string(err_json(&err)),
    }
}
