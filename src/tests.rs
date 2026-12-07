use std::fs;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::config::{CaptureRecord, StateStore};
use crate::json::{parse_json, JsonValue};
use crate::recorder::{CaptureRect, RecorderEngine, RecorderPhase, SpawnFn};

fn temp_test_dir(tag: &str) -> PathBuf {
    let ns = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("controlforge_test_{tag}_{ns}"));
    fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn json_roundtrip_handles_chinese_and_escapes() {
    let src = r#"{"msg":"你好\"控台\"\n路径：/Users/a\\b","ok":true,"n":42,"arr":[1,false,null,"x"]}"#;
    let parsed = parse_json(src).expect("应成功解析合法 JSON");
    assert_eq!(parsed.get("msg").and_then(JsonValue::as_str), Some("你好\"控台\"\n路径：/Users/a\\b"));
    assert_eq!(parsed.get("ok").and_then(JsonValue::as_bool), Some(true));
    assert_eq!(parsed.get("n").and_then(JsonValue::as_i64), Some(42));
    assert_eq!(parsed.get("arr").and_then(JsonValue::as_array).map(|a| a.len()), Some(4));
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

#[test]
fn recorder_graceful_stop_on_sigint_saves_file_and_resets_idle() {
    let dir = temp_test_dir("graceful");
    let spawner: SpawnFn = Arc::new(|args: &[String]| {
        let out_file = args.last().cloned().unwrap();
        // 模拟真实的录屏进程：收到 SIGINT 后写入完整视频字节再正常退出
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

    // 防止重入：录制中再次启动应明确拒绝
    assert!(engine.start_fullscreen(dir.to_str().unwrap(), false, false).is_err());

    let outcome = engine.stop().expect("应成功停止录屏");
    assert!(!outcome.forced_kill, "优雅停止不应触发强杀");
    assert!(outcome.path.is_some());
    assert!(outcome.size_bytes > 0);

    let after = engine.snapshot(false);
    assert_eq!(after.phase, RecorderPhase::Idle);
    assert!(after.pid.is_none());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn recorder_detects_unexpected_crash_and_never_stays_stuck() {
    let dir = temp_test_dir("crash");
    let spawner: SpawnFn = Arc::new(|_args: &[String]| {
        // 模拟录屏进程在启动 200ms 后异常崩溃且没写文件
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

    // 急救复位后立即可回归空闲并再次启动
    let (_own, _ext) = engine.emergency_reset(false);
    let reset = engine.snapshot(false);
    assert_eq!(reset.phase, RecorderPhase::Idle);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn recorder_force_kills_hung_process_that_ignores_sigint() {
    let dir = temp_test_dir("hung");
    let spawner: SpawnFn = Arc::new(|_args: &[String]| {
        // 模拟彻底卡死、无视 SIGINT 和 SIGTERM 的僵尸录屏进程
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
