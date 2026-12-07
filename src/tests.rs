use std::ffi::{CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
#[cfg(target_os = "macos")]
use std::process::{Command, Stdio};
#[cfg(target_os = "macos")]
use std::sync::Arc;
#[cfg(target_os = "macos")]
use std::thread;
#[cfg(target_os = "macos")]
use std::time::Duration;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::analyzer::{
    analyze_text_layout_json, analyze_video_frames_json, clean_spoken_note,
    format_capture_filename_json, format_suggested_filename, parse_date_from_filename,
    sanitize_title, CaptureNamingStyle, CaptureSourceKind,
};
use crate::config::{
    default_dirs_for_platform, default_state_file_for_macos, default_state_file_for_windows,
    AppConfig, CaptureRecord, StateStore,
};
use crate::json::{json_f64, parse_json, JsonValue};
use crate::platform::{datetime_to_epoch_secs, epoch_secs_to_datetime, is_leap_year, DateTimeParts};
use crate::recorder::{CaptureRect, RecorderEngine};
#[cfg(target_os = "macos")]
use crate::recorder::{RecorderPhase, SpawnFn};
use crate::{
    cf_analyze_text_layout_json, cf_analyze_video_frames_json, cf_format_capture_filename_json,
    cf_string_free,
};

fn temp_test_dir(tag: &str) -> PathBuf {
    let ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("controlforge_test_{tag}_{ns}"));
    fs::create_dir_all(&dir).unwrap();
    dir
}

unsafe fn read_and_free_c_str(ptr: *mut std::os::raw::c_char) -> String {
    assert!(!ptr.is_null());
    let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
    cf_string_free(ptr);
    s
}

#[test]
fn json_roundtrip_handles_chinese_and_escapes() {
    let src = r#"{"msg":"你好\"控台\"\n路径：/Users/a\\b","ok":true,"n":42,"arr":[1,false,null,"x"]}"#;
    let parsed = parse_json(src).expect("应成功解析合法 JSON");
    assert_eq!(
        parsed.get("msg").and_then(JsonValue::as_str),
        Some("你好\"控台\"\n路径：/Users/a\\b")
    );
    assert_eq!(parsed.get("ok").and_then(JsonValue::as_bool), Some(true));
    assert_eq!(parsed.get("n").and_then(JsonValue::as_i64), Some(42));
    assert_eq!(
        parsed.get("arr").and_then(JsonValue::as_array).map(|a| a.len()),
        Some(4)
    );
}

#[test]
fn json_supports_floats_scientific_notation_and_guards_non_finite() {
    let src = r#"{"int":42,"neg":-7,"flt":0.955,"neg_flt":-12.5,"sci":1.25e-2,"sci2":3E2}"#;
    let parsed = parse_json(src).expect("应成功解析整数与浮点");
    assert_eq!(parsed.get("int").and_then(JsonValue::as_i64), Some(42));
    assert_eq!(parsed.get("int").and_then(JsonValue::as_f64), Some(42.0));
    assert_eq!(parsed.get("neg").and_then(JsonValue::as_i64), Some(-7));
    assert!((parsed.get("flt").and_then(JsonValue::as_f64).unwrap() - 0.955).abs() < 1e-9);
    assert!((parsed.get("neg_flt").and_then(JsonValue::as_f64).unwrap() + 12.5).abs() < 1e-9);
    assert!((parsed.get("sci").and_then(JsonValue::as_f64).unwrap() - 0.0125).abs() < 1e-9);
    assert!((parsed.get("sci2").and_then(JsonValue::as_f64).unwrap() - 300.0).abs() < 1e-9);

    assert_eq!(json_f64(f64::NAN), "0.0");
    assert_eq!(json_f64(f64::INFINITY), "0.0");
    assert_eq!(json_f64(f64::NEG_INFINITY), "0.0");
    assert_eq!(json_f64(-0.0), "0.0");
    assert_eq!(json_f64(0.90), "0.9");
    assert_eq!(json_f64(12.0), "12.0");
}

#[test]
fn state_store_persists_config_and_history_atomically() {
    let dir = temp_test_dir("store");
    let state_file = dir.join("state.json");
    let mut store = StateStore::load_from_path(state_file.clone(), &dir);

    store
        .config
        .apply_json_patch(r#"{"auto_copy_screenshot":false,"record_microphone":true}"#)
        .unwrap();
    store.push_record(CaptureRecord {
        id: "shot-1".into(),
        kind: "screenshot".into(),
        mode: "region".into(),
        path: "/tmp/截屏_1.png".into(),
        created_at_epoch: 1700000000,
        size_bytes: 12345,
        duration_secs: None,
        display_title: None,
        content_date: None,
        category: None,
        app_name: None,
        summary: None,
    });

    let reloaded = StateStore::load_from_path(state_file, &dir);
    assert!(!reloaded.config.auto_copy_screenshot);
    assert!(reloaded.config.record_microphone);
    assert_eq!(reloaded.history.len(), 1);
    assert_eq!(reloaded.history[0].path, "/tmp/截屏_1.png");

    let _ = fs::remove_dir_all(&dir);
}

#[cfg(target_os = "macos")]
#[test]
fn recorder_graceful_stop_on_sigint_saves_file_and_resets_idle() {
    let dir = temp_test_dir("graceful");
    let spawner: SpawnFn = Arc::new(|args: &[String]| {
        let out_file = args.last().cloned().unwrap();
        let script = format!(
            "trap 'printf \"FAKE_MOV_DATA\" > \"{}\"; exit 0' INT; while true; do sleep 0.05; done",
            out_file
        );
        Command::new("/bin/sh")
            .args(["-c", &script])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| e.to_string())
    });

    let engine = RecorderEngine::with_custom_spawner(
        spawner,
        Duration::from_millis(2000),
        Duration::from_millis(80),
        false,
    );

    let snap = engine
        .start_fullscreen(dir.to_str().unwrap(), false, false)
        .expect("应成功启动录屏");
    assert_eq!(snap.phase, RecorderPhase::Recording);
    assert!(snap.pid.is_some());

    assert!(engine
        .start_fullscreen(dir.to_str().unwrap(), false, false)
        .is_err());

    let outcome = engine.stop().expect("应成功停止录屏");
    assert!(!outcome.forced_kill, "优雅停止不应触发强杀");
    assert!(outcome.path.is_some());
    assert!(outcome.size_bytes > 0);

    let after = engine.snapshot(false);
    assert_eq!(after.phase, RecorderPhase::Idle);
    assert!(after.pid.is_none());

    let _ = fs::remove_dir_all(&dir);
}

#[cfg(target_os = "macos")]
#[test]
fn recorder_detects_unexpected_crash_and_never_stays_stuck() {
    let dir = temp_test_dir("crash");
    let spawner: SpawnFn = Arc::new(|_args: &[String]| {
        Command::new("/bin/sh")
            .args(["-c", "sleep 0.2; echo '模拟权限中断' >&2; exit 2"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| e.to_string())
    });

    let engine = RecorderEngine::with_custom_spawner(
        spawner,
        Duration::from_millis(1000),
        Duration::from_millis(40),
        false,
    );

    let snap = engine
        .start_region(
            CaptureRect {
                x: 100,
                y: 100,
                width: 400,
                height: 300,
            },
            dir.to_str().unwrap(),
            true,
            false,
        )
        .expect("应短暂启动成功");
    assert_eq!(snap.phase, RecorderPhase::Recording);

    thread::sleep(Duration::from_millis(320));
    engine.poll_now();

    let after = engine.snapshot(false);
    assert_eq!(after.phase, RecorderPhase::Error);
    assert!(after.pid.is_none());
    assert!(
        after
            .last_error
            .as_deref()
            .unwrap_or("")
            .contains("模拟权限中断"),
        "应带出底层错误原因"
    );

    let (_own, _ext) = engine.emergency_reset(false);
    let reset = engine.snapshot(false);
    assert_eq!(reset.phase, RecorderPhase::Idle);

    let _ = fs::remove_dir_all(&dir);
}

#[cfg(target_os = "macos")]
#[test]
fn recorder_force_kills_hung_process_that_ignores_sigint() {
    let dir = temp_test_dir("hung");
    let spawner: SpawnFn = Arc::new(|_args: &[String]| {
        Command::new("/bin/sh")
            .args(["-c", "trap '' INT TERM; while true; do sleep 0.2; done"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| e.to_string())
    });

    let engine = RecorderEngine::with_custom_spawner(
        spawner,
        Duration::from_millis(300),
        Duration::from_millis(40),
        false,
    );

    engine
        .start_fullscreen(dir.to_str().unwrap(), false, false)
        .expect("应启动卡死模拟进程");

    let outcome = engine.stop().expect("卡死进程也必须能被强制停下");
    assert!(outcome.forced_kill, "忽略信号的卡死进程应触发强制终结");
    assert_eq!(engine.snapshot(false).phase, RecorderPhase::Idle);

    let _ = fs::remove_dir_all(&dir);
}

#[cfg(not(target_os = "macos"))]
#[test]
fn recorder_stub_returns_idle_and_clean_errors() {
    let engine = RecorderEngine::new();
    let snap = engine.snapshot(true);
    assert_eq!(snap.phase.as_str(), "idle");
    assert!(engine.start_fullscreen("C:\\temp", false, false).is_err());
    assert!(engine.stop().is_err());
    assert_eq!(engine.emergency_reset(true), (false, 0));
}

#[test]
fn region_rect_rejects_tiny_selection() {
    let dir = temp_test_dir("tiny");
    let engine = RecorderEngine::new();
    let res = engine.start_region(
        CaptureRect {
            x: 0,
            y: 0,
            width: 5,
            height: 5,
        },
        dir.to_str().unwrap(),
        false,
        false,
    );
    assert!(res.is_err());
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn state_store_loads_legacy_json_with_defaults() {
    let dir = temp_test_dir("legacy_json");
    let state_file = dir.join("state.json");
    let legacy = r#"{"config":{"screenshot_dir":"/tmp/shots","recording_dir":"/tmp/recs","auto_copy_screenshot":false,"record_microphone":true,"record_system_audio":false,"show_clicks_in_recording":true},"history":[{"id":"shot-old","kind":"screenshot","mode":"region","path":"/tmp/shots/old.png","created_at_epoch":1700000100,"size_bytes":4096,"duration_secs":null}]}"#;
    fs::write(&state_file, legacy.as_bytes()).unwrap();

    let store = StateStore::load_from_path(state_file, &dir);
    assert!(!store.config.auto_copy_screenshot);
    assert!(store.config.record_microphone);
    assert!(store.config.show_clicks_in_recording);
    assert!(store.config.auto_analyze_capture);
    assert!(store.config.rename_analyzed_files);
    assert_eq!(store.config.naming_style, "date_first");

    assert_eq!(store.history.len(), 1);
    let rec = &store.history[0];
    assert_eq!(rec.path, "/tmp/shots/old.png");
    assert_eq!(rec.display_title, None);
    assert_eq!(rec.content_date, None);
    assert_eq!(rec.category, None);
    assert_eq!(rec.app_name, None);
    assert_eq!(rec.summary, None);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn state_store_patches_analysis_config_and_updates_metadata() {
    let dir = temp_test_dir("meta_update");
    let state_file = dir.join("state.json");
    let mut store = StateStore::load_from_path(state_file.clone(), &dir);

    assert!(store
        .config
        .apply_json_patch(r#"{"naming_style":"unknown_style"}"#)
        .is_err());

    store
        .config
        .apply_json_patch(
            r#"{"auto_analyze_capture":false,"rename_analyzed_files":false,"naming_style":"content_date_first"}"#,
        )
        .unwrap();
    assert!(!store.config.auto_analyze_capture);
    assert!(!store.config.rename_analyzed_files);
    assert_eq!(store.config.naming_style, "content_date_first");

    let old_path = dir.join("截屏_20261207_131200.png");
    let new_path = dir.join("2026-12-01_发票_京东办公用品_328元.png");
    let old_str = old_path.to_string_lossy().to_string();
    let new_str = new_path.to_string_lossy().to_string();

    store.push_record(CaptureRecord {
        id: "shot-2".into(),
        kind: "screenshot".into(),
        mode: "region".into(),
        path: old_str.clone(),
        created_at_epoch: 1796620320,
        size_bytes: 1024,
        duration_secs: None,
        display_title: None,
        content_date: None,
        category: None,
        app_name: None,
        summary: None,
    });

    let updated = store
        .update_record_metadata(
            &old_str,
            Some(&new_str),
            Some(2048),
            Some("京东办公用品_328元".into()),
            Some("2026-12-01".into()),
            Some("发票".into()),
            Some("Chrome".into()),
            Some("电子发票 价税合计 328.00元".into()),
        )
        .unwrap();
    assert!(updated);

    let not_found = store
        .update_record_metadata("/tmp/not_exists.png", None, None, None, None, None, None, None)
        .unwrap();
    assert!(!not_found);

    let reloaded = StateStore::load_from_path(state_file, &dir);
    assert!(!reloaded.config.auto_analyze_capture);
    assert!(!reloaded.config.rename_analyzed_files);
    assert_eq!(reloaded.config.naming_style, "content_date_first");
    assert_eq!(reloaded.history.len(), 1);
    let item = &reloaded.history[0];
    assert_eq!(item.path, new_str);
    assert_eq!(item.size_bytes, 2048);
    assert_eq!(item.display_title.as_deref(), Some("京东办公用品_328元"));
    assert_eq!(item.content_date.as_deref(), Some("2026-12-01"));
    assert_eq!(item.category.as_deref(), Some("发票"));
    assert_eq!(item.app_name.as_deref(), Some("Chrome"));
    assert_eq!(item.summary.as_deref(), Some("电子发票 价税合计 328.00元"));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn calendar_conversion_handles_leap_years_and_roundtrips() {
    assert!(is_leap_year(2000));
    assert!(is_leap_year(2024));
    assert!(!is_leap_year(1900));
    assert!(!is_leap_year(2026));

    // 2024-02-29 23:59:59 UTC+8 -> UTC 2024-02-29 15:59:59
    let dt = DateTimeParts {
        year: 2024,
        month: 2,
        day: 29,
        hour: 23,
        minute: 59,
        second: 59,
    };
    let epoch = datetime_to_epoch_secs(dt, 28_800).expect("闰年 2 月 29 日应有效");
    let back = epoch_secs_to_datetime(epoch, 28_800);
    assert_eq!(back, dt);

    // 非闰年 2 月 29 日必须拒绝
    let invalid = DateTimeParts {
        year: 2025,
        month: 2,
        day: 29,
        hour: 12,
        minute: 0,
        second: 0,
    };
    assert!(datetime_to_epoch_secs(invalid, 0).is_none());

    // 验证 2026-12-07 14:30:00 UTC+8 与 epoch_secs_to_datetime 往返
    let dt2 = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 14,
        minute: 30,
        second: 0,
    };
    let ep2 = datetime_to_epoch_secs(dt2, 28_800).unwrap();
    assert_eq!(epoch_secs_to_datetime(ep2, 28_800), dt2);
}

#[test]
fn platform_default_paths_match_macos_and_windows_contracts() {
    let win_home = Path::new("C:/Users/tester");
    let win_local = Path::new("C:/Users/tester/AppData/Local");
    let (win_shots, win_recs) = default_dirs_for_platform(win_home, true);
    assert!(win_shots.ends_with("Pictures/ControlForge") || win_shots.ends_with(r"Pictures\ControlForge"));
    assert!(win_recs.ends_with("Videos/ControlForge") || win_recs.ends_with(r"Videos\ControlForge"));

    let win_cfg = AppConfig::default_for_platform(win_home, true);
    assert_eq!(win_cfg.screenshot_dir, win_shots);
    assert_eq!(win_cfg.recording_dir, win_recs);

    let win_state = default_state_file_for_windows(Some(win_local), win_home);
    assert_eq!(win_state, win_local.join("ControlForge").join("state.json"));
    let win_state_fallback = default_state_file_for_windows(None, win_home);
    assert_eq!(win_state_fallback, win_home.join("ControlForge").join("state.json"));

    let mac_home = Path::new("/Users/tester");
    let (mac_shots, mac_recs) = default_dirs_for_platform(mac_home, false);
    assert_eq!(
        mac_shots,
        mac_home.join("Pictures").join("ControlForge").to_string_lossy()
    );
    assert_eq!(
        mac_recs,
        mac_home.join("Movies").join("ControlForge").to_string_lossy()
    );
    assert_eq!(
        default_state_file_for_macos(mac_home),
        mac_home
            .join("Library")
            .join("Application Support")
            .join("ControlForge")
            .join("state.json")
    );
}

#[test]
fn analyzer_recognizes_invoice_ignoring_top_status_bar_clock() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 14,
        minute: 30,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap();

    let input = format!(
        r#"{{
            "source_kind": "screenshot",
            "original_filename": "截屏_20261207_143012.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "naming_style": "date_first",
            "context": {{ "app_name": "chrome.exe", "window_title": "电子发票报销单 - Google Chrome" }},
            "blocks": [
                {{ "text": "14:30", "x": 0.90, "y": 0.97, "w": 0.06, "h": 0.02, "confidence": 0.99 }},
                {{ "text": "89%", "x": 0.82, "y": 0.97, "w": 0.04, "h": 0.02, "confidence": 0.99 }},
                {{ "text": "浙江增值税电子普通发票", "x": 0.31, "y": 0.84, "w": 0.38, "h": 0.045, "confidence": 0.96 }},
                {{ "text": "开票日期：2026年11月28日", "x": 0.62, "y": 0.77, "w": 0.25, "h": 0.025, "confidence": 0.94 }},
                {{ "text": "名称：阿里云计算有限公司", "x": 0.14, "y": 0.34, "w": 0.30, "h": 0.024, "confidence": 0.92 }},
                {{ "text": "价税合计（小写）¥1,280.00", "x": 0.64, "y": 0.39, "w": 0.22, "h": 0.026, "confidence": 0.95 }}
            ]
        }}"#
    );

    let out = analyze_text_layout_json(&input).unwrap();
    let parsed = parse_json(&out).unwrap();
    assert_eq!(parsed.get("ok").and_then(JsonValue::as_bool), Some(true));
    assert_eq!(parsed.get("category").and_then(JsonValue::as_str), Some("发票"));
    assert_eq!(parsed.get("display_title").and_then(JsonValue::as_str), Some("阿里云_1280元"));
    assert_eq!(parsed.get("content_date").and_then(JsonValue::as_str), Some("2026-11-28"));
    assert_eq!(parsed.get("app_name").and_then(JsonValue::as_str), Some("Chrome"));
    assert_eq!(parsed.get("should_rename").and_then(JsonValue::as_bool), Some(true));
    assert_eq!(
        parsed.get("suggested_filename").and_then(JsonValue::as_str),
        Some("2026-12-07_1430_发票_阿里云_1280元.png")
    );
}

#[test]
fn analyzer_recognizes_payment_and_order_scenes() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 9,
        minute: 15,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap();

    let payment_input = format!(
        r#"{{
            "original_filename": "shot.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "naming_style": "content_date_first",
            "blocks": [
                {{ "text": "付款成功", "x": 0.4, "y": 0.8, "w": 0.2, "h": 0.05, "confidence": 0.95 }},
                {{ "text": "收款方：星巴克咖啡有限公司", "x": 0.2, "y": 0.6, "w": 0.5, "h": 0.03, "confidence": 0.94 }},
                {{ "text": "付款时间：2026-12-05 18:20", "x": 0.2, "y": 0.5, "w": 0.5, "h": 0.03, "confidence": 0.94 }},
                {{ "text": "实付金额：¥36.50", "x": 0.2, "y": 0.4, "w": 0.4, "h": 0.03, "confidence": 0.95 }}
            ]
        }}"#
    );
    let pay_out = parse_json(&analyze_text_layout_json(&payment_input).unwrap()).unwrap();
    assert_eq!(pay_out.get("category").and_then(JsonValue::as_str), Some("付款"));
    assert_eq!(pay_out.get("display_title").and_then(JsonValue::as_str), Some("星巴克_36.50元"));
    assert_eq!(pay_out.get("content_date").and_then(JsonValue::as_str), Some("2026-12-05 18:20"));
    assert_eq!(
        pay_out.get("suggested_filename").and_then(JsonValue::as_str),
        Some("2026-12-05_1820_付款_星巴克_36.50元.png")
    );

    let order_input = format!(
        r#"{{
            "original_filename": "order.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "blocks": [
                {{ "text": "京东订单详情", "x": 0.2, "y": 0.85, "w": 0.4, "h": 0.04, "confidence": 0.95 }},
                {{ "text": "商品名称：机械键盘青轴", "x": 0.2, "y": 0.65, "w": 0.5, "h": 0.03, "confidence": 0.92 }},
                {{ "text": "下单时间：2026年12月01日 11:05", "x": 0.2, "y": 0.55, "w": 0.5, "h": 0.03, "confidence": 0.93 }},
                {{ "text": "实付款：¥299.00", "x": 0.2, "y": 0.45, "w": 0.3, "h": 0.03, "confidence": 0.96 }}
            ]
        }}"#
    );
    let ord_out = parse_json(&analyze_text_layout_json(&order_input).unwrap()).unwrap();
    assert_eq!(ord_out.get("category").and_then(JsonValue::as_str), Some("订单"));
    assert_eq!(ord_out.get("display_title").and_then(JsonValue::as_str), Some("京东_机械键盘青轴_299元"));
    assert_eq!(ord_out.get("content_date").and_then(JsonValue::as_str), Some("2026-12-01 11:05"));
}

#[test]
fn analyzer_detects_error_headline_and_masks_version_resolution_ip_and_copyright() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 16,
        minute: 10,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap();

    // 包含 504 网关超时报错、版本号 v1.2.3、分辨率 1920x1080、IP 192.168.1.1、长数字与降权词 Copyright 2021
    let input = format!(
        r#"{{
            "original_filename": "err.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "blocks": [
                {{ "text": "系统部署失败：504 网关超时", "x": 0.1, "y": 0.80, "w": 0.6, "h": 0.05, "confidence": 0.96 }},
                {{ "text": "版本 v2.4.18 分辨率 1920x1080 节点 192.168.1.25 流水 202612019999", "x": 0.1, "y": 0.65, "w": 0.8, "h": 0.025, "confidence": 0.92 }},
                {{ "text": "Copyright 2021-05-01 Example Inc. 成立于 2018-03-12", "x": 0.1, "y": 0.20, "w": 0.7, "h": 0.02, "confidence": 0.90 }}
            ]
        }}"#
    );
    let parsed = parse_json(&analyze_text_layout_json(&input).unwrap()).unwrap();
    assert_eq!(parsed.get("category").and_then(JsonValue::as_str), Some("报错"));
    assert_eq!(
        parsed.get("display_title").and_then(JsonValue::as_str),
        Some("系统部署失败：504 网关超时")
    );
    // Copyright / 成立于日期被降权过滤，不应被当作内容日期
    assert_eq!(parsed.get("content_date"), Some(&JsonValue::Null));

    // "0 errors" 不应误判为报错
    let clean_input = format!(
        r#"{{
            "original_filename": "ok.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "context": {{ "app_name": "Code.exe", "window_title": "analyzer.rs - Visual Studio Code" }},
            "blocks": [
                {{ "text": "Build succeeded with 0 errors", "x": 0.1, "y": 0.75, "w": 0.5, "h": 0.03, "confidence": 0.95 }},
                {{ "text": "pub fn analyze_text_layout_json", "x": 0.1, "y": 0.60, "w": 0.5, "h": 0.03, "confidence": 0.95 }}
            ]
        }}"#
    );
    let clean_parsed = parse_json(&analyze_text_layout_json(&clean_input).unwrap()).unwrap();
    assert_eq!(clean_parsed.get("category").and_then(JsonValue::as_str), Some("代码"));
    assert_eq!(
        clean_parsed.get("display_title").and_then(JsonValue::as_str),
        Some("VSCode_analyzer.rs")
    );
}

#[test]
fn analyzer_recognizes_chat_table_qrcode_and_dedups_window_title() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 10,
        minute: 5,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap();

    // 聊天：上下文窗口名与 app 名相同（(3) 微信），应从顶部行找对方名
    let chat_in = format!(
        r#"{{
            "original_filename": "chat.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "context": {{ "app_name": "WeChat.exe", "window_title": "(3) 微信" }},
            "blocks": [
                {{ "text": "产品技术交流群", "x": 0.3, "y": 0.86, "w": 0.3, "h": 0.03, "confidence": 0.94 }},
                {{ "text": "10:02", "x": 0.45, "y": 0.72, "w": 0.08, "h": 0.02, "confidence": 0.95 }},
                {{ "text": "今天下午三点发版对齐", "x": 0.25, "y": 0.60, "w": 0.4, "h": 0.03, "confidence": 0.92 }}
            ]
        }}"#
    );
    let chat_out = parse_json(&analyze_text_layout_json(&chat_in).unwrap()).unwrap();
    assert_eq!(chat_out.get("category").and_then(JsonValue::as_str), Some("聊天"));
    assert_eq!(chat_out.get("display_title").and_then(JsonValue::as_str), Some("微信_产品技术交流群"));

    // 表格
    let table_in = format!(
        r#"{{
            "original_filename": "sheet.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "context": {{ "app_name": "EXCEL.EXE", "window_title": "Q4研发预算汇总 - Excel" }},
            "blocks": [
                {{ "text": "部门月度统计明细", "x": 0.2, "y": 0.8, "w": 0.4, "h": 0.04, "confidence": 0.92 }}
            ]
        }}"#
    );
    let table_out = parse_json(&analyze_text_layout_json(&table_in).unwrap()).unwrap();
    assert_eq!(table_out.get("category").and_then(JsonValue::as_str), Some("表格"));
    assert_eq!(
        table_out.get("display_title").and_then(JsonValue::as_str),
        Some("Q4研发预算汇总_部门月度统计明细")
    );

    // 二维码（标签含“码”直接保留；不含“码”自动加“二维码_”前缀）
    let qr_in = format!(
        r#"{{
            "original_filename": "qr.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "has_qr_code": true,
            "blocks": [
                {{ "text": "扫码加入内测群", "x": 0.3, "y": 0.22, "w": 0.4, "h": 0.04, "confidence": 0.92 }}
            ]
        }}"#
    );
    let qr_out = parse_json(&analyze_text_layout_json(&qr_in).unwrap()).unwrap();
    assert_eq!(qr_out.get("category").and_then(JsonValue::as_str), Some("二维码"));
    assert_eq!(
        qr_out.get("display_title").and_then(JsonValue::as_str),
        Some("扫码加入内测群")
    );

    let qr_in2 = format!(
        r#"{{
            "original_filename": "qr2.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "has_qr_code": true,
            "blocks": [
                {{ "text": "产品内测交流群", "x": 0.3, "y": 0.22, "w": 0.4, "h": 0.04, "confidence": 0.92 }}
            ]
        }}"#
    );
    let qr_out2 = parse_json(&analyze_text_layout_json(&qr_in2).unwrap()).unwrap();
    assert_eq!(qr_out2.get("category").and_then(JsonValue::as_str), Some("二维码"));
    assert_eq!(
        qr_out2.get("display_title").and_then(JsonValue::as_str),
        Some("二维码_产品内测交流群")
    );

    // 网页：避免 Chrome_Chrome
    let web_in = format!(
        r#"{{
            "original_filename": "web.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "context": {{ "app_name": "Google Chrome", "window_title": "Google Chrome" }},
            "blocks": [
                {{ "text": "控台项目文档中心", "x": 0.2, "y": 0.8, "w": 0.4, "h": 0.04, "confidence": 0.93 }}
            ]
        }}"#
    );
    let web_out = parse_json(&analyze_text_layout_json(&web_in).unwrap()).unwrap();
    assert_eq!(web_out.get("category").and_then(JsonValue::as_str), Some("网页"));
    assert_eq!(web_out.get("display_title").and_then(JsonValue::as_str), Some("控台项目文档中心"));
}

#[test]
fn analyzer_spoken_note_overrides_title_while_keeping_scene_date_and_blank_guard_works() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 15,
        minute: 0,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap();

    assert_eq!(
        clean_spoken_note(Some("嗯那个就是帮我看一下这个接口超时问题怎么排查呀谢谢")),
        Some("接口超时问题怎么排查呀谢谢".chars().take(18).collect())
    );

    let voice_in = format!(
        r#"{{
            "source_kind": "voice_annotated",
            "original_filename": "口播_20261207_150000.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "naming_style": "kind_first",
            "spoken_note": "嗯，那个，控台主面板配置说明请核对一下",
            "blocks": [
                {{ "text": "浙江增值税电子普通发票", "x": 0.2, "y": 0.82, "w": 0.4, "h": 0.04, "confidence": 0.95 }},
                {{ "text": "开票日期：2026年11月20日", "x": 0.2, "y": 0.72, "w": 0.4, "h": 0.03, "confidence": 0.95 }}
            ]
        }}"#
    );
    let voice_out = parse_json(&analyze_text_layout_json(&voice_in).unwrap()).unwrap();
    assert_eq!(voice_out.get("category").and_then(JsonValue::as_str), Some("发票"));
    assert_eq!(voice_out.get("content_date").and_then(JsonValue::as_str), Some("2026-11-20"));
    assert_eq!(
        voice_out.get("display_title").and_then(JsonValue::as_str),
        Some("控台主面板配置说明请核对一下")
    );
    assert_eq!(
        voice_out.get("suggested_filename").and_then(JsonValue::as_str),
        Some("口播_20261207_1500_发票_控台主面板配置说明请核对一下.png")
    );

    // 纯白空白低信息图保护
    let blank_in = format!(
        r#"{{
            "original_filename": "截屏_20261207_150000.png",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "image_stats": {{ "width": 800, "height": 600, "grayscale_stddev": 1.2 }},
            "blocks": [
                {{ "text": "确定", "x": 0.5, "y": 0.5, "w": 0.1, "h": 0.03, "confidence": 0.8 }}
            ]
        }}"#
    );
    let blank_out = parse_json(&analyze_text_layout_json(&blank_in).unwrap()).unwrap();
    assert_eq!(blank_out.get("should_rename").and_then(JsonValue::as_bool), Some(false));
    assert_eq!(
        blank_out.get("suggested_filename").and_then(JsonValue::as_str),
        Some("截屏_20261207_150000.png")
    );
}

#[test]
fn analyzer_video_frame_voting_and_context_fallback() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 18,
        minute: 45,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap();

    // 帧投票：第 1 帧权重 3（代码），第 2 帧权重 1（网页）
    let video_in = format!(
        r#"{{
            "source_kind": "sysaudio_recording",
            "original_filename": "内录_20261207_184500.mp4",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "naming_style": "kind_first",
            "context": {{ "app_name": "Code.exe", "window_title": "项目演示" }},
            "frames": [
                {{
                    "weight": 3,
                    "blocks": [
                        {{ "text": "pub fn run_demo()", "x": 0.1, "y": 0.7, "w": 0.4, "h": 0.03, "confidence": 0.92 }},
                        {{ "text": "发布于 2026-12-06", "x": 0.1, "y": 0.6, "w": 0.3, "h": 0.025, "confidence": 0.90 }}
                    ]
                }},
                {{
                    "weight": 1,
                    "blocks": [
                        {{ "text": "https://example.com/docs", "x": 0.1, "y": 0.8, "w": 0.4, "h": 0.03, "confidence": 0.90 }}
                    ]
                }}
            ]
        }}"#
    );
    let out = parse_json(&analyze_video_frames_json(&video_in).unwrap()).unwrap();
    assert_eq!(out.get("category").and_then(JsonValue::as_str), Some("代码"));
    assert_eq!(out.get("display_title").and_then(JsonValue::as_str), Some("VSCode_项目演示"));
    assert_eq!(out.get("content_date").and_then(JsonValue::as_str), Some("2026-12-06"));
    assert_eq!(
        out.get("suggested_filename").and_then(JsonValue::as_str),
        Some("内录_20261207_1845_代码_VSCode_项目演示.mp4")
    );

    // 帧全部无字时，使用 context 兜底且 kind_first 去除重复的“录屏”分类段
    let fallback_in = format!(
        r#"{{
            "source_kind": "sysaudio_recording",
            "original_filename": "内录_20261207_184500.mov",
            "captured_epoch": {ep},
            "tz_offset_secs": 28800,
            "naming_style": "kind_first",
            "context": {{ "app_name": "", "window_title": "项目演示" }},
            "frames": [
                {{ "weight": 2, "blocks": [] }}
            ]
        }}"#
    );
    let fb_out = parse_json(&analyze_video_frames_json(&fallback_in).unwrap()).unwrap();
    assert_eq!(fb_out.get("category").and_then(JsonValue::as_str), Some("录屏"));
    assert_eq!(
        fb_out.get("suggested_filename").and_then(JsonValue::as_str),
        Some("内录_20261207_1845_项目演示.mov")
    );
}

#[test]
fn naming_formatter_handles_three_styles_dedup_unicode_and_windows_reserved_names() {
    let dt = DateTimeParts {
        year: 2026,
        month: 12,
        day: 7,
        hour: 14,
        minute: 30,
        second: 0,
    };
    let ep = datetime_to_epoch_secs(dt, 28_800).unwrap() as u64;

    // 1. Unicode 多字节按字符安全截断，绝不切半个中文字符，非法符号替换与合并
    let dirty = "控台/主面板:测试*名称?包含<非法>符号与超长二十四个中文字符一二三四五六七八九十";
    let clean = sanitize_title(dirty, 24);
    assert_eq!(clean.chars().count(), 24);
    assert!(!clean.contains(['/', ':', '*', '?', '<', '>']));

    // 2. kind_first 去除与 kind_prefix 或 default_category 重复的默认分类段
    let (_, kind_shot) = format_suggested_filename(
        "控台主面板",
        "截屏",
        None,
        ep,
        Some(28_800),
        0.80,
        None,
        "shot.png",
        CaptureNamingStyle::KindFirst,
        CaptureSourceKind::Screenshot,
    );
    assert_eq!(kind_shot, "截屏_20261207_1430_控台主面板.png");

    let (_, kind_voice) = format_suggested_filename(
        "控台主面板",
        "截屏",
        None,
        ep,
        Some(28_800),
        0.90,
        None,
        "口播_1.png",
        CaptureNamingStyle::KindFirst,
        CaptureSourceKind::VoiceAnnotated,
    );
    assert_eq!(kind_voice, "口播_20261207_1430_控台主面板.png");

    let (_, kind_sysaudio) = format_suggested_filename(
        "项目演示",
        "录屏",
        None,
        ep,
        Some(28_800),
        0.80,
        None,
        "内录_1.mov",
        CaptureNamingStyle::KindFirst,
        CaptureSourceKind::SysaudioRecording,
    );
    assert_eq!(kind_sysaudio, "内录_20261207_1430_项目演示.mov");

    // 3. Windows 保留设备名保护（通过 format_capture_filename_json 与直接 helper 验证）
    let (_, protected) = format_suggested_filename(
        "con",
        "",
        Some("CON"),
        ep,
        Some(28_800),
        0.9,
        None,
        "shot.png",
        CaptureNamingStyle::ContentDateFirst,
        CaptureSourceKind::Screenshot,
    );
    assert_eq!(protected, "CON_con.png");
    assert_eq!(
        crate::analyzer::protect_windows_reserved_stem("CON"),
        "CON_file"
    );
    assert_eq!(
        crate::analyzer::protect_windows_reserved_stem("com1"),
        "com1_file"
    );
    assert_eq!(
        crate::analyzer::protect_windows_reserved_stem("lpt9"),
        "lpt9_file"
    );

    // 4. format_capture_filename_json 切换 3 种风格
    for (style, expected) in [
        ("date_first", "2026-12-07_1430_发票_阿里云_398元.png"),
        ("kind_first", "截屏_20261207_1430_发票_阿里云_398元.png"),
        ("content_date_first", "2026-11-28_发票_阿里云_398元.png"),
    ] {
        let req = format!(
            r#"{{
                "original_filename": "截屏_20261207_143012.png",
                "captured_epoch": {ep},
                "tz_offset_secs": 28800,
                "naming_style": "{style}",
                "analysis": {{
                    "display_title": "阿里云_398元",
                    "category": "发票",
                    "content_date": "2026-11-28",
                    "confidence": 0.90
                }}
            }}"#
        );
        let res = parse_json(&format_capture_filename_json(&req).unwrap()).unwrap();
        assert_eq!(res.get("suggested_filename").and_then(JsonValue::as_str), Some(expected));
    }

    // 5. 文件名时间戳解析
    let parsed_ep = parse_date_from_filename("截屏_20261207_143012.png", Some(28_800)).unwrap();
    let parsed_dt = epoch_secs_to_datetime(parsed_ep as i64, 28_800);
    assert_eq!(
        parsed_dt,
        DateTimeParts {
            year: 2026,
            month: 12,
            day: 7,
            hour: 14,
            minute: 30,
            second: 12
        }
    );
    let parsed_ep2 = parse_date_from_filename("2026-11-28 09.05.png", Some(28_800)).unwrap();
    assert_eq!(
        epoch_secs_to_datetime(parsed_ep2 as i64, 28_800),
        DateTimeParts {
            year: 2026,
            month: 11,
            day: 28,
            hour: 9,
            minute: 5,
            second: 0
        }
    );
}

#[test]
fn c_abi_analyzer_endpoints_roundtrip_and_handle_null_or_invalid_json() {
    unsafe {
        // 空指针保护
        let null_res = parse_json(&read_and_free_c_str(cf_analyze_text_layout_json(std::ptr::null()))).unwrap();
        assert_eq!(null_res.get("ok").and_then(JsonValue::as_bool), Some(false));

        let null_vid = parse_json(&read_and_free_c_str(cf_analyze_video_frames_json(std::ptr::null()))).unwrap();
        assert_eq!(null_vid.get("ok").and_then(JsonValue::as_bool), Some(false));

        let null_fmt = parse_json(&read_and_free_c_str(cf_format_capture_filename_json(std::ptr::null()))).unwrap();
        assert_eq!(null_fmt.get("ok").and_then(JsonValue::as_bool), Some(false));

        // 非法 JSON 保护
        let bad = CString::new("{invalid_json").unwrap();
        let bad_res = parse_json(&read_and_free_c_str(cf_analyze_text_layout_json(bad.as_ptr()))).unwrap();
        assert_eq!(bad_res.get("ok").and_then(JsonValue::as_bool), Some(false));

        // 正常往返调用 3 个新 C ABI
        let layout_req = CString::new(
            r#"{"original_filename":"20261207_143000.png","tz_offset_secs":28800,"blocks":[{"text":"系统部署失败：504 网关超时","x":0.1,"y":0.8,"w":0.6,"h":0.05,"confidence":0.95}]}"#,
        )
        .unwrap();
        let layout_res = parse_json(&read_and_free_c_str(cf_analyze_text_layout_json(layout_req.as_ptr()))).unwrap();
        assert_eq!(layout_res.get("ok").and_then(JsonValue::as_bool), Some(true));
        assert_eq!(layout_res.get("category").and_then(JsonValue::as_str), Some("报错"));

        let vid_req = CString::new(
            r#"{"original_filename":"rec_20261207_143000.mp4","tz_offset_secs":28800,"frames":[{"weight":2,"blocks":[{"text":"付款成功","x":0.3,"y":0.8,"w":0.2,"h":0.04,"confidence":0.95},{"text":"实付金额：¥88.00","x":0.3,"y":0.5,"w":0.3,"h":0.03,"confidence":0.95}]}]}"#,
        )
        .unwrap();
        let vid_res = parse_json(&read_and_free_c_str(cf_analyze_video_frames_json(vid_req.as_ptr()))).unwrap();
        assert_eq!(vid_res.get("ok").and_then(JsonValue::as_bool), Some(true));
        assert_eq!(vid_res.get("category").and_then(JsonValue::as_str), Some("付款"));

        let fmt_req = CString::new(
            r#"{"original_filename":"20261207_143000.png","tz_offset_secs":28800,"naming_style":"kind_first","display_title":"网关超时","category":"报错","confidence":0.86}"#,
        )
        .unwrap();
        let fmt_res = parse_json(&read_and_free_c_str(cf_format_capture_filename_json(fmt_req.as_ptr()))).unwrap();
        assert_eq!(fmt_res.get("ok").and_then(JsonValue::as_bool), Some(true));
        assert_eq!(
            fmt_res.get("suggested_filename").and_then(JsonValue::as_str),
            Some("截屏_20261207_1430_报错_网关超时.png")
        );
    }
}
