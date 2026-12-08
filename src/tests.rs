use std::ffi::{CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
#[cfg(target_os = "macos")] use std::process::{Command, Stdio};
#[cfg(target_os = "macos")] use std::sync::Arc;
#[cfg(target_os = "macos")] use std::thread;
#[cfg(target_os = "macos")] use std::time::Duration;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::analyzer::{
    analyze_text_layout_json, analyze_video_frames_json, build_logical_rows, clean_spoken_note,
    detect_sensitive_boxes, format_capture_filename_json, format_suggested_filename,
    parse_date_from_filename, protect_windows_reserved_stem, sanitize_title, CaptureNamingStyle,
    CaptureSourceKind, OcrTextBlock,
};
use crate::bundle::{
    batch_rename_json, export_basket_json, export_bug_report_json, export_reimbursement_pack_json,
    fast_copy_or_link,
};
use crate::config::{
    default_dirs_for_platform, default_state_file_for_macos, default_state_file_for_windows,
    AppConfig, BasketItem, CaptureRecord, StateStore,
};
use crate::json::{json_f64, parse_json, JsonValue};
use crate::mcp::{handle_mcp_request, run_cli_json};
use crate::platform::{datetime_to_epoch_secs, epoch_secs_to_datetime, is_leap_year, DateTimeParts};
use crate::recorder::{CaptureRect, RecorderEngine};
#[cfg(target_os = "macos")] use crate::recorder::{RecorderPhase, SpawnFn};
use crate::{
    cf_analyze_text_layout_json, cf_analyze_video_frames_json, cf_batch_rename_json,
    cf_export_basket_json, cf_export_bug_report_json, cf_export_reimbursement_json,
    cf_format_capture_filename_json, cf_get_basket_json, cf_run_cli_json, cf_save_basket_json,
    cf_search_history_json, cf_string_free, cf_update_capture_metadata_json,
};

fn temp_dir(tag: &str) -> PathBuf {
    let ns = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let dir = std::env::temp_dir().join(format!("controlforge_test_{tag}_{ns}"));
    fs::create_dir_all(&dir).unwrap();
    dir
}
fn ep(y: i32, mo: u32, d: u32, h: u32, m: u32) -> i64 {
    datetime_to_epoch_secs(DateTimeParts { year: y, month: mo, day: d, hour: h, minute: m, second: 0 }, 28_800).unwrap()
}
unsafe fn read_free(ptr: *mut std::os::raw::c_char) -> String {
    assert!(!ptr.is_null());
    let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
    cf_string_free(ptr);
    s
}
fn str_of<'a>(v: &'a JsonValue, k: &str) -> Option<&'a str> { v.get(k).and_then(JsonValue::as_str) }

#[test]
fn json_roundtrip_and_float_guards() {
    let p = parse_json(r#"{"msg":"你好\"控台\"\n路径：/Users/a\\b","ok":true,"n":42,"arr":[1,false,null,"x"]}"#).unwrap();
    assert_eq!(str_of(&p, "msg"), Some("你好\"控台\"\n路径：/Users/a\\b"));
    assert_eq!(p.get("ok").and_then(JsonValue::as_bool), Some(true));
    assert_eq!(p.get("n").and_then(JsonValue::as_i64), Some(42));
    assert_eq!(p.get("arr").and_then(JsonValue::as_array).map(|a| a.len()), Some(4));

    let f = parse_json(r#"{"int":42,"neg":-7,"flt":0.955,"neg_flt":-12.5,"sci":1.25e-2,"sci2":3E2}"#).unwrap();
    assert!((f.get("flt").unwrap().as_f64().unwrap() - 0.955).abs() < 1e-9);
    assert!((f.get("sci").unwrap().as_f64().unwrap() - 0.0125).abs() < 1e-9);
    assert!((f.get("sci2").unwrap().as_f64().unwrap() - 300.0).abs() < 1e-9);
    for (v, exp) in [(f64::NAN, "0.0"), (f64::INFINITY, "0.0"), (f64::NEG_INFINITY, "0.0"), (-0.0, "0.0"), (0.90, "0.9"), (12.0, "12.0")] {
        assert_eq!(json_f64(v), exp);
    }
}

#[test]
fn state_store_persistence_legacy_and_metadata() {
    let dir = temp_dir("store");
    let sf = dir.join("state.json");
    let mut store = StateStore::load_from_path(sf.clone(), &dir);
    assert!(store.config.apply_json_patch(r#"{"naming_style":"unknown_style"}"#).is_err());
    store.config.apply_json_patch(r#"{"auto_copy_screenshot":false,"record_microphone":true,"auto_analyze_capture":false,"rename_analyzed_files":false,"naming_style":"content_date_first","recording_preset":"high"}"#).unwrap();
    let old = dir.join("截屏_20261207_131200.png").to_string_lossy().to_string();
    let new_p = dir.join("2026-12-01_发票_京东_328元.png").to_string_lossy().to_string();
    store.push_record(CaptureRecord {
        id: "shot-1".into(), kind: "screenshot".into(), mode: "region".into(), path: old.clone(),
        created_at_epoch: 1796620320, size_bytes: 1024, duration_secs: None,
        display_title: None, content_date: None, category: None, app_name: None, summary: None,
        ocr_text: None, amount_cents: None, invoice_no: None, sensitive_count: None,
        storyboard_path: None, keyframe_timeline: None,
    });
    assert!(store.update_record_metadata(&old, Some(&new_p), Some(2048), Some("京东_328元".into()), Some("2026-12-01".into()), Some("发票".into()), Some("Chrome".into()), Some("电子发票".into())).unwrap());
    assert!(!store.update_record_metadata("/tmp/missing.png", None, None, None, None, None, None, None).unwrap());
    let re = StateStore::load_from_path(sf, &dir);
    assert!(!re.config.auto_copy_screenshot && re.config.record_microphone && re.config.naming_style == "content_date_first" && re.config.recording_preset == "high");
    assert_eq!(re.history[0].path, new_p);
    assert_eq!(re.history[0].display_title.as_deref(), Some("京东_328元"));

    // 旧版 state.json 兼容
    let lf = dir.join("legacy.json");
    fs::write(&lf, r#"{"config":{"screenshot_dir":"/tmp/s","recording_dir":"/tmp/r","auto_copy_screenshot":false},"history":[{"id":"old","kind":"screenshot","mode":"region","path":"/tmp/s/a.png","created_at_epoch":1700000100,"size_bytes":4096,"duration_secs":null}]}"#).unwrap();
    let legacy = StateStore::load_from_path(lf, &dir);
    assert!(!legacy.config.auto_copy_screenshot && legacy.config.auto_analyze_capture && legacy.config.naming_style == "date_first" && legacy.config.recording_preset == "balanced");
    let _ = fs::remove_dir_all(&dir);
}

#[cfg(target_os = "macos")]
#[test]
fn recorder_lifecycle_graceful_crash_and_hung() {
    let dir = temp_dir("rec");
    let ds = dir.to_str().unwrap();
    // 1. 优雅停录
    let sp1: SpawnFn = Arc::new(|args| {
        let out = args.last().cloned().unwrap();
        Command::new("/bin/sh").args(["-c", &format!("trap 'printf \"FAKE\" > \"{out}\"; exit 0' INT; while true; do sleep 0.05; done")])
            .stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(|e| e.to_string())
    });
    let e1 = RecorderEngine::with_custom_spawner(sp1, Duration::from_millis(2000), Duration::from_millis(80), false);
    assert_eq!(e1.start_fullscreen(ds, false, false).unwrap().phase, RecorderPhase::Recording);
    assert!(e1.start_fullscreen(ds, false, false).is_err());
    let out = e1.stop().unwrap();
    assert!(!out.forced_kill && out.path.is_some() && out.size_bytes > 0);
    assert_eq!(e1.snapshot(false).phase, RecorderPhase::Idle);

    // 2. 意外崩溃防假死
    let sp2: SpawnFn = Arc::new(|_| Command::new("/bin/sh").args(["-c", "sleep 0.2; echo '模拟权限中断' >&2; exit 2"]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(|e| e.to_string()));
    let e2 = RecorderEngine::with_custom_spawner(sp2, Duration::from_millis(1000), Duration::from_millis(40), false);
    e2.start_region(CaptureRect { x: 100, y: 100, width: 400, height: 300 }, ds, true, false).unwrap();
    thread::sleep(Duration::from_millis(320)); e2.poll_now();
    let after = e2.snapshot(false);
    assert_eq!(after.phase, RecorderPhase::Error);
    assert!(after.last_error.as_deref().unwrap_or("").contains("模拟权限中断"));
    e2.emergency_reset(false);
    assert_eq!(e2.snapshot(false).phase, RecorderPhase::Idle);

    // 3. 忽略信号卡死强杀
    let sp3: SpawnFn = Arc::new(|_| Command::new("/bin/sh").args(["-c", "trap '' INT TERM; while true; do sleep 0.2; done"]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(|e| e.to_string()));
    let e3 = RecorderEngine::with_custom_spawner(sp3, Duration::from_millis(300), Duration::from_millis(40), false);
    e3.start_fullscreen(ds, false, false).unwrap();
    assert!(e3.stop().unwrap().forced_kill);
    assert_eq!(e3.snapshot(false).phase, RecorderPhase::Idle);
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn region_calendar_and_platform_contracts() {
    let dir = temp_dir("misc");
    assert!(RecorderEngine::new().start_region(CaptureRect { x: 0, y: 0, width: 5, height: 5 }, dir.to_str().unwrap(), false, false).is_err());
    assert!(is_leap_year(2000) && is_leap_year(2024) && !is_leap_year(1900) && !is_leap_year(2026));
    let dt = DateTimeParts { year: 2024, month: 2, day: 29, hour: 23, minute: 59, second: 59 };
    assert_eq!(epoch_secs_to_datetime(datetime_to_epoch_secs(dt, 28_800).unwrap(), 28_800), dt);
    assert!(datetime_to_epoch_secs(DateTimeParts { year: 2025, month: 2, day: 29, hour: 12, minute: 0, second: 0 }, 0).is_none());

    let (wh, wl) = (Path::new("C:/Users/tester"), Path::new("C:/Users/tester/AppData/Local"));
    let (ws, wr) = default_dirs_for_platform(wh, true);
    assert!(ws.ends_with("Pictures/ControlForge") || ws.ends_with(r"Pictures\ControlForge"));
    assert!(wr.ends_with("Videos/ControlForge") || wr.ends_with(r"Videos\ControlForge"));
    assert_eq!(AppConfig::default_for_platform(wh, true).screenshot_dir, ws);
    assert_eq!(default_state_file_for_windows(Some(wl), wh), wl.join("ControlForge").join("state.json"));
    let mh = Path::new("/Users/tester");
    assert_eq!(default_state_file_for_macos(mh), mh.join("Library").join("Application Support").join("ControlForge").join("state.json"));
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn analyzer_all_scenes_masks_and_spoken_note() {
    let e = ep(2026, 12, 7, 14, 30);
    // 发票 + 过滤顶栏时钟电量
    let inv = parse_json(&analyze_text_layout_json(&format!(r#"{{"source_kind":"screenshot","original_filename":"截屏_20261207_143012.png","captured_epoch":{e},"tz_offset_secs":28800,"naming_style":"date_first","context":{{"app_name":"chrome.exe","window_title":"电子发票报销单 - Google Chrome"}},"blocks":[{{"text":"14:30","x":0.9,"y":0.97,"w":0.06,"h":0.02,"confidence":0.99}},{{"text":"89%","x":0.82,"y":0.97,"w":0.04,"h":0.02,"confidence":0.99}},{{"text":"浙江增值税电子普通发票","x":0.31,"y":0.84,"w":0.38,"h":0.045,"confidence":0.96}},{{"text":"开票日期：2026年11月28日","x":0.62,"y":0.77,"w":0.25,"h":0.025,"confidence":0.94}},{{"text":"名称：阿里云计算有限公司","x":0.14,"y":0.34,"w":0.3,"h":0.024,"confidence":0.92}},{{"text":"价税合计（小写）¥1,280.00","x":0.64,"y":0.39,"w":0.22,"h":0.026,"confidence":0.95}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&inv, "category"), str_of(&inv, "display_title"), str_of(&inv, "content_date"), str_of(&inv, "app_name"), str_of(&inv, "suggested_filename")),
        (Some("发票"), Some("阿里云_1280元"), Some("2026-11-28"), Some("Chrome"), Some("2026-12-07_1430_发票_阿里云_1280元.png")));

    // 付款 + 订单
    let pay = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"shot.png","captured_epoch":{e},"tz_offset_secs":28800,"naming_style":"content_date_first","blocks":[{{"text":"付款成功","x":0.4,"y":0.8,"w":0.2,"h":0.05}},{{"text":"收款方：星巴克咖啡有限公司","x":0.2,"y":0.6,"w":0.5,"h":0.03}},{{"text":"付款时间：2026-12-05 18:20","x":0.2,"y":0.5,"w":0.5,"h":0.03}},{{"text":"实付金额：¥36.50","x":0.2,"y":0.4,"w":0.4,"h":0.03}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&pay, "category"), str_of(&pay, "display_title"), str_of(&pay, "suggested_filename")), (Some("付款"), Some("星巴克_36.50元"), Some("2026-12-05_1820_付款_星巴克_36.50元.png")));
    let ord = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"order.png","captured_epoch":{e},"tz_offset_secs":28800,"blocks":[{{"text":"京东订单详情","x":0.2,"y":0.85,"w":0.4,"h":0.04}},{{"text":"商品名称：机械键盘青轴","x":0.2,"y":0.65,"w":0.5,"h":0.03}},{{"text":"下单时间：2026年12月01日 11:05","x":0.2,"y":0.55,"w":0.5,"h":0.03}},{{"text":"实付款：¥299.00","x":0.2,"y":0.45,"w":0.3,"h":0.03}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&ord, "category"), str_of(&ord, "display_title"), str_of(&ord, "content_date")), (Some("订单"), Some("京东_机械键盘青轴_299元"), Some("2026-12-01 11:05")));

    // 报错 + 掩码 + "0 errors" 排除
    let err = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"err.png","captured_epoch":{e},"tz_offset_secs":28800,"blocks":[{{"text":"系统部署失败：504 网关超时","x":0.1,"y":0.8,"w":0.6,"h":0.05}},{{"text":"版本 v2.4.18 分辨率 1920x1080 节点 192.168.1.25 流水 202612019999","x":0.1,"y":0.65,"w":0.8,"h":0.025}},{{"text":"Copyright 2021-05-01 Example Inc. 成立于 2018-03-12","x":0.1,"y":0.2,"w":0.7,"h":0.02}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&err, "category"), str_of(&err, "display_title"), err.get("content_date")), (Some("报错"), Some("系统部署失败：504 网关超时"), Some(&JsonValue::Null)));
    let code = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"ok.png","captured_epoch":{e},"tz_offset_secs":28800,"context":{{"app_name":"Code.exe","window_title":"analyzer.rs - Visual Studio Code"}},"blocks":[{{"text":"Build succeeded with 0 errors","x":0.1,"y":0.75,"w":0.5,"h":0.03}},{{"text":"pub fn analyze_text_layout_json","x":0.1,"y":0.6,"w":0.5,"h":0.03}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&code, "category"), str_of(&code, "display_title")), (Some("代码"), Some("VSCode_analyzer.rs")));

    // 聊天 / 表格 / 二维码 / 网页去重
    let chat = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"chat.png","captured_epoch":{e},"tz_offset_secs":28800,"context":{{"app_name":"WeChat.exe","window_title":"(3) 微信"}},"blocks":[{{"text":"产品技术交流群","x":0.3,"y":0.86,"w":0.3,"h":0.03}},{{"text":"10:02","x":0.45,"y":0.72,"w":0.08,"h":0.02}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&chat, "category"), str_of(&chat, "display_title")), (Some("聊天"), Some("微信_产品技术交流群")));
    let tbl = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"s.png","captured_epoch":{e},"tz_offset_secs":28800,"context":{{"app_name":"EXCEL.EXE","window_title":"Q4研发预算汇总 - Excel"}},"blocks":[{{"text":"部门月度统计明细","x":0.2,"y":0.8,"w":0.4,"h":0.04}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&tbl, "category"), str_of(&tbl, "display_title")), (Some("表格"), Some("Q4研发预算汇总_部门月度统计明细")));
    let qr1 = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"q.png","captured_epoch":{e},"has_qr_code":true,"blocks":[{{"text":"扫码加入内测群","x":0.3,"y":0.22,"w":0.4,"h":0.04}}]}}"#)).unwrap()).unwrap();
    let qr2 = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"q2.png","captured_epoch":{e},"has_qr_code":true,"blocks":[{{"text":"产品内测交流群","x":0.3,"y":0.22,"w":0.4,"h":0.04}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&qr1, "display_title"), str_of(&qr2, "display_title")), (Some("扫码加入内测群"), Some("二维码_产品内测交流群")));
    let web = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"w.png","captured_epoch":{e},"context":{{"app_name":"Google Chrome","window_title":"Google Chrome"}},"blocks":[{{"text":"控台项目文档中心","x":0.2,"y":0.8,"w":0.4,"h":0.04}}]}}"#)).unwrap()).unwrap();
    assert_eq!((str_of(&web, "category"), str_of(&web, "display_title")), (Some("网页"), Some("控台项目文档中心")));

    // 口播去口头禅 + 纯白低信息图保护
    assert_eq!(clean_spoken_note(Some("嗯那个就是帮我看一下这个接口超时问题怎么排查呀谢谢")), Some("接口超时问题怎么排查呀谢谢".chars().take(18).collect()));
    let voice = parse_json(&analyze_text_layout_json(&format!(r#"{{"source_kind":"voice_annotated","original_filename":"口播_20261207_150000.png","captured_epoch":{},"tz_offset_secs":28800,"naming_style":"kind_first","spoken_note":"嗯，那个，控台主面板配置说明请核对一下","blocks":[{{"text":"浙江增值税电子普通发票","x":0.2,"y":0.82,"w":0.4,"h":0.04}},{{"text":"开票日期：2026年11月20日","x":0.2,"y":0.72,"w":0.4,"h":0.03}}]}}"#, ep(2026, 12, 7, 15, 0))).unwrap()).unwrap();
    assert_eq!(str_of(&voice, "suggested_filename"), Some("口播_20261207_1500_发票_控台主面板配置说明请核对一下.png"));
    let blank = parse_json(&analyze_text_layout_json(&format!(r#"{{"original_filename":"截屏_20261207_150000.png","captured_epoch":{e},"image_stats":{{"grayscale_stddev":1.2}},"blocks":[{{"text":"确定","x":0.5,"y":0.5,"w":0.1,"h":0.03}}]}}"#)).unwrap()).unwrap();
    assert_eq!(blank.get("should_rename").and_then(JsonValue::as_bool), Some(false));
}

#[test]
fn analyzer_video_voting_naming_and_c_abi() {
    let e = ep(2026, 12, 7, 18, 45);
    let vid = parse_json(&analyze_video_frames_json(&format!(r#"{{"source_kind":"sysaudio_recording","original_filename":"内录_20261207_184500.mp4","captured_epoch":{e},"tz_offset_secs":28800,"naming_style":"kind_first","context":{{"app_name":"Code.exe","window_title":"项目演示"}},"frames":[{{"weight":3,"blocks":[{{"text":"pub fn run_demo()","x":0.1,"y":0.7,"w":0.4,"h":0.03}},{{"text":"发布于 2026-12-06","x":0.1,"y":0.6,"w":0.3,"h":0.025}}]}},{{"weight":1,"blocks":[{{"text":"https://example.com/docs","x":0.1,"y":0.8,"w":0.4,"h":0.03}}]}}]}}"#)).unwrap()).unwrap();
    assert_eq!(str_of(&vid, "suggested_filename"), Some("内录_20261207_1845_代码_VSCode_项目演示.mp4"));
    let fb = parse_json(&analyze_video_frames_json(&format!(r#"{{"source_kind":"sysaudio_recording","original_filename":"内录_20261207_184500.mov","captured_epoch":{e},"tz_offset_secs":28800,"naming_style":"kind_first","context":{{"app_name":"","window_title":"项目演示"}},"frames":[{{"weight":2,"blocks":[]}}]}}"#)).unwrap()).unwrap();
    assert_eq!(str_of(&fb, "suggested_filename"), Some("内录_20261207_1845_项目演示.mov"));

    // 命名规范、Unicode 截断、Windows 保留名、文件名时间戳解析
    let clean = sanitize_title("控台/主面板:测试*名称?包含<非法>符号与超长二十四个中文字符一二三四五六七八九十", 24);
    assert_eq!(clean.chars().count(), 24);
    assert_eq!(format_suggested_filename("控台主面板", "截屏", None, ep(2026, 12, 7, 14, 30) as u64, Some(28_800), 0.8, None, "shot.png", CaptureNamingStyle::KindFirst, CaptureSourceKind::Screenshot).1, "截屏_20261207_1430_控台主面板.png");
    assert_eq!((protect_windows_reserved_stem("CON"), protect_windows_reserved_stem("com1"), protect_windows_reserved_stem("lpt9")), ("CON_file".into(), "com1_file".into(), "lpt9_file".into()));
    for (style, exp) in [("date_first", "2026-12-07_1430_发票_阿里云_398元.png"), ("kind_first", "截屏_20261207_1430_发票_阿里云_398元.png"), ("content_date_first", "2026-11-28_发票_阿里云_398元.png")] {
        let req = format!(r#"{{"original_filename":"截屏_20261207_143012.png","captured_epoch":{},"tz_offset_secs":28800,"naming_style":"{style}","analysis":{{"display_title":"阿里云_398元","category":"发票","content_date":"2026-11-28","confidence":0.9}}}}"#, ep(2026, 12, 7, 14, 30));
        assert_eq!(str_of(&parse_json(&format_capture_filename_json(&req).unwrap()).unwrap(), "suggested_filename"), Some(exp));
    }
    assert_eq!(epoch_secs_to_datetime(parse_date_from_filename("截屏_20261207_143012.png", Some(28_800)).unwrap() as i64, 28_800), DateTimeParts { year: 2026, month: 12, day: 7, hour: 14, minute: 30, second: 12 });
    assert_eq!(epoch_secs_to_datetime(parse_date_from_filename("2026-11-28 09.05.png", Some(28_800)).unwrap() as i64, 28_800), DateTimeParts { year: 2026, month: 11, day: 28, hour: 9, minute: 5, second: 0 });

    // C ABI 往返与空指针/坏 JSON 保护
    unsafe {
        for ptr in [cf_analyze_text_layout_json(std::ptr::null()), cf_analyze_video_frames_json(std::ptr::null()), cf_format_capture_filename_json(std::ptr::null()), cf_export_basket_json(std::ptr::null()), cf_batch_rename_json(std::ptr::null())] {
            assert_eq!(parse_json(&read_free(ptr)).unwrap().get("ok").and_then(JsonValue::as_bool), Some(false));
        }
        let bad = CString::new("{bad").unwrap();
        assert_eq!(parse_json(&read_free(cf_analyze_text_layout_json(bad.as_ptr()))).unwrap().get("ok").and_then(JsonValue::as_bool), Some(false));
        let ok_req = CString::new(r#"{"original_filename":"20261207_143000.png","tz_offset_secs":28800,"blocks":[{"text":"系统部署失败：504 网关超时","x":0.1,"y":0.8,"w":0.6,"h":0.05}]}"#).unwrap();
        assert_eq!(str_of(&parse_json(&read_free(cf_analyze_text_layout_json(ok_req.as_ptr()))).unwrap(), "category"), Some("报错"));
    }
}

#[test]
fn shared_basket_export_and_batch_rename_undo() {
    let dir = temp_dir("bundle");
    let f1 = dir.join("shot_a.png");
    let f2 = dir.join("rec_b.mov");
    fs::write(&f1, b"PNGDATA").unwrap();
    fs::write(&f2, b"MOVDATA").unwrap();

    // 1. 跨平台素材篮导出
    let req = format!(
        r#"{{"base_dir":{},"items":[{{"source_path":{},"kind":"screenshot","note":"关键报错","category":"报错","display_title":"网关超时"}},{{"source_path":{},"kind":"recording","duration_secs":15}}]}}"#,
        crate::json::json_str(&dir.to_string_lossy()), crate::json::json_str(&f1.to_string_lossy()), crate::json::json_str(&f2.to_string_lossy())
    );
    let out = parse_json(&export_basket_json(&req).unwrap()).unwrap();
    assert_eq!(out.get("item_count").and_then(JsonValue::as_u64), Some(2));
    assert!(Path::new(str_of(&out, "manifest_path").unwrap()).exists());
    assert!(Path::new(str_of(&out, "markdown_path").unwrap()).exists());
    assert!(str_of(&out, "prompt_text").unwrap().contains("关键报错"));

    // 2. 防重名批量改名与一键逆序撤销
    let target = dir.join("2026-12-07_发票_阿里云.png");
    let rn_req = format!(r#"{{"mode":"rename","pairs":[{{"from":{},"to":{}}}]}}"#, crate::json::json_str(&f1.to_string_lossy()), crate::json::json_str(&target.to_string_lossy()));
    let rn = parse_json(&batch_rename_json(&rn_req).unwrap()).unwrap();
    assert_eq!(rn.get("succeeded").and_then(JsonValue::as_u64), Some(1));
    assert!(!f1.exists() && target.exists());

    let undo_req = format!(r#"{{"mode":"undo","pairs":[{{"from":{},"to":{}}}]}}"#, crate::json::json_str(&f1.to_string_lossy()), crate::json::json_str(&target.to_string_lossy()));
    let un = parse_json(&batch_rename_json(&undo_req).unwrap()).unwrap();
    assert_eq!(un.get("succeeded").and_then(JsonValue::as_u64), Some(1));
    assert!(f1.exists() && !target.exists());
    let _ = fs::remove_dir_all(&dir);
}

fn make_record(id: &str, path: &str, epoch: u64) -> CaptureRecord {
    CaptureRecord {
        id: id.into(), kind: "screenshot".into(), mode: "region".into(), path: path.into(),
        created_at_epoch: epoch, size_bytes: 512, duration_secs: None,
        display_title: None, content_date: None, category: None, app_name: None, summary: None,
        ocr_text: None, amount_cents: None, invoice_no: None, sensitive_count: None,
        storyboard_path: None, keyframe_timeline: None,
    }
}

#[cfg(target_os = "macos")]
#[test]
fn recorder_condvar_watchdog_and_display_index() {
    let dir = temp_dir("rec_v6");
    let ds = dir.to_str().unwrap();
    let captured_args = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let cap_clone = Arc::clone(&captured_args);

    let sp: SpawnFn = Arc::new(move |args| {
        *cap_clone.lock().unwrap() = args.to_vec();
        let out = args.last().cloned().unwrap();
        Command::new("/bin/sh")
            .args(["-c", &format!("sleep 0.15; printf 'DONE' > \"{out}\"; exit 0")])
            .stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped())
            .spawn().map_err(|e| e.to_string())
    });

    // 开启 Condvar 看门狗，验证自动巡检收尾与关闭零卡死
    let eng = RecorderEngine::with_custom_spawner(sp, Duration::from_millis(800), Duration::from_millis(40), true);
    assert_eq!(eng.start_fullscreen_on_display(2, ds, false, false).unwrap().phase, RecorderPhase::Recording);
    {
        let args = captured_args.lock().unwrap();
        assert!(args.windows(2).any(|w| w == ["-D", "2"]));
    }
    thread::sleep(Duration::from_millis(450));
    let snap = eng.snapshot(false);
    assert_eq!(snap.phase, RecorderPhase::Idle);
    assert!(snap.last_finished_path.is_some());
    eng.shutdown();

    // display_index == 0 回落为 1
    let captured_args2 = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let cap2 = Arc::clone(&captured_args2);
    let sp2: SpawnFn = Arc::new(move |args| {
        *cap2.lock().unwrap() = args.to_vec();
        Command::new("/bin/sh").args(["-c", "sleep 0.2"]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(|e| e.to_string())
    });
    let eng2 = RecorderEngine::with_custom_spawner(sp2, Duration::from_millis(300), Duration::from_millis(30), true);
    let _ = eng2.start_fullscreen_on_display(0, ds, false, false).unwrap();
    assert!(captured_args2.lock().unwrap().windows(2).any(|w| w == ["-D", "1"]));
    eng2.shutdown();
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn analyzer_columns_sensitive_boxes_and_finance_fields() {
    // 1. 分栏 w 拆分：左右两栏间隔 > 2.2 * h 时必须拆行，相邻近词则合并
    let row_blocks = vec![
        OcrTextBlock { text: "左栏联系人".into(), x: 0.05, y: 0.80, w: 0.12, h: 0.03, confidence: 0.98 },
        OcrTextBlock { text: "张三".into(), x: 0.18, y: 0.80, w: 0.05, h: 0.03, confidence: 0.98 },
        OcrTextBlock { text: "右栏聊天正文内容".into(), x: 0.45, y: 0.80, w: 0.30, h: 0.03, confidence: 0.98 },
    ];
    let rows = build_logical_rows(&row_blocks);
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].text, "左栏联系人 张三");
    assert_eq!(rows[1].text, "右栏聊天正文内容");

    // 2. 9 类敏感信息检测 + 字符宽权重子串插值 + 仅标 secret 值区间
    let sens_blocks = vec![
        OcrTextBlock { text: "联系手机：138 1234 5678 非手机号138123456789".into(), x: 0.1, y: 0.90, w: 0.8, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "身份证：11010119900307123X".into(), x: 0.1, y: 0.82, w: 0.6, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "卡号 6222 0202 0001 2348 错卡 6222020200012349".into(), x: 0.1, y: 0.74, w: 0.8, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "纳税人识别号：91330100MA27ABCD12".into(), x: 0.1, y: 0.66, w: 0.7, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "KEY: sk-proj-abcdefghijklmnop1234".into(), x: 0.1, y: 0.58, w: 0.7, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "PASSWORD=MySuperSecret99".into(), x: 0.1, y: 0.50, w: 0.6, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "内网 192.168.10.25 公网 8.8.8.8".into(), x: 0.1, y: 0.42, w: 0.6, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "邮箱：alice.chen@example.com".into(), x: 0.1, y: 0.34, w: 0.6, h: 0.03, confidence: 0.99 },
        OcrTextBlock { text: "订单号：ORD2026120800001234".into(), x: 0.1, y: 0.26, w: 0.6, h: 0.03, confidence: 0.99 },
    ];
    let boxes = detect_sensitive_boxes(&sens_blocks);
    let kinds: Vec<&str> = boxes.iter().map(|b| b.kind.as_str()).collect();
    for expected in ["phone", "id_card", "bank_card", "tax_id", "api_key", "secret", "private_ip", "email", "order_no"] {
        assert!(kinds.contains(&expected), "缺少敏感类型: {expected}, 实际: {kinds:?}");
    }
    // 验证排除了 12 位纯数字误报为手机 & 公网 IP & Luhn 错卡
    assert_eq!(boxes.iter().filter(|b| b.kind == "phone").count(), 1);
    assert_eq!(boxes.iter().filter(|b| b.kind == "bank_card").count(), 1);
    assert_eq!(boxes.iter().filter(|b| b.kind == "private_ip").count(), 1);
    // 验证 PASSWORD=MySuperSecret99 仅标值区间（x 明显大于 block.x 0.1）
    let sec_box = boxes.iter().find(|b| b.kind == "secret").unwrap();
    assert!(sec_box.x > 0.1 + 0.15, "secret 框应跳过键名，实际 x={}", sec_box.x);
    // 验证按 y 降序排列
    assert!(boxes.windows(2).all(|w| w[0].y >= w[1].y));

    // 3. 金额(分) + 发票号 + ocr_text + 视频帧聚合
    let e = ep(2026, 12, 8, 10, 0);
    let inv_json = analyze_text_layout_json(&format!(
        r#"{{"original_filename":"shot.png","captured_epoch":{e},"blocks":[
            {{"text":"浙江增值税电子普通发票","x":0.3,"y":0.85,"w":0.4,"h":0.04}},
            {{"text":"发票号码：24332000001234567890","x":0.6,"y":0.78,"w":0.3,"h":0.03}},
            {{"text":"价税合计（小写）¥1,280.50","x":0.6,"y":0.35,"w":0.3,"h":0.03}}
        ]}}"#
    )).unwrap();
    let inv = parse_json(&inv_json).unwrap();
    assert_eq!(inv.get("amount_cents").and_then(JsonValue::as_i64), Some(128050));
    assert_eq!(str_of(&inv, "invoice_no"), Some("24332000001234567890"));
    assert!(str_of(&inv, "ocr_text").unwrap().contains("发票号码"));

    let vid_json = analyze_video_frames_json(&format!(
        r#"{{"original_filename":"rec.mov","captured_epoch":{e},"frames":[
            {{"weight":2,"blocks":[{{"text":"电子发票","x":0.2,"y":0.8,"w":0.3,"h":0.04}},{{"text":"发票号码：887766554433","x":0.2,"y":0.7,"w":0.4,"h":0.03}},{{"text":"价税合计 ¥36.50","x":0.2,"y":0.6,"w":0.3,"h":0.03}},{{"text":"邮箱：ops@demo.io","x":0.2,"y":0.5,"w":0.4,"h":0.03}}]}}
        ]}}"#
    )).unwrap();
    let vid = parse_json(&vid_json).unwrap();
    assert_eq!(vid.get("amount_cents").and_then(JsonValue::as_i64), Some(3650));
    assert_eq!(str_of(&vid, "invoice_no"), Some("887766554433"));
    assert_eq!(vid.get("sensitive_boxes").and_then(JsonValue::as_array).map(|a| a.len()), Some(1));
}

#[test]
fn config_5000_index_basket_and_search_dedup() {
    let dir = temp_dir("cfg_v6");
    let sf = dir.join("state.json");
    let mut store = StateStore::load_from_path(sf.clone(), &dir);

    // 1. 突破 30 条上限，写入 45 条
    for idx in 1..=45u64 {
        let mut rec = make_record(&format!("id-{idx}"), &format!("/tmp/cap_{idx}.png"), 1_796_000_000 + idx);
        rec.display_title = Some(format!("项目记录_{idx}"));
        rec.category = Some(if idx % 3 == 0 { "报错" } else { "代码" }.into());
        rec.content_date = Some("2026-12-08".into());
        rec.ocr_text = Some(format!("OCR 内容第 {idx} 条 网关日志"));
        store.push_record(rec);
    }
    assert_eq!(store.history.len(), 30);
    assert_eq!(store.full_history.len(), 45);
    assert!(dir.join("history_index.jsonl").exists());

    // 2. 发票重复校验 + 跨 30 条更新元数据
    let mut inv1 = make_record("inv-1", "/tmp/inv1.png", 1_796_100_001);
    inv1.category = Some("发票".into());
    inv1.display_title = Some("阿里云发票".into());
    inv1.content_date = Some("2026-12-01".into());
    inv1.amount_cents = Some(128050);
    inv1.invoice_no = Some("INV202612010001".into());
    store.push_record(inv1);

    let mut inv2 = make_record("inv-2", "/tmp/inv2.png", 1_796_100_002);
    inv2.category = Some("发票".into());
    inv2.display_title = Some("阿里云发票重复截图".into());
    inv2.content_date = Some("2026-12-01".into());
    inv2.amount_cents = Some(128050);
    inv2.invoice_no = Some("INV202612010001".into());
    store.push_record(inv2);

    let mut inv3 = make_record("inv-3", "/tmp/inv3.png", 1_796_100_003);
    inv3.category = Some("付款".into());
    inv3.display_title = Some("星巴克咖啡".into());
    inv3.content_date = Some("2026-12-05".into());
    inv3.amount_cents = Some(3650);
    store.push_record(inv3);

    // 3. BasketItem 持久化
    store.basket.push(BasketItem {
        id: "b1".into(), source_path: "/tmp/inv1.png".into(), kind: "screenshot".into(),
        note: "差旅凭证".into(), duration_secs: None, display_title: Some("阿里云".into()),
        category: Some("发票".into()), content_date: Some("2026-12-01".into()),
        captured_at: None, app_name: Some("Chrome".into()), summary: None,
        ocr_text: Some("价税合计 1280.50".into()), redacted_path: None,
        storyboard_path: None, keyframe_timeline: None,
    });
    store.save().unwrap();

    // 重新从磁盘加载验证 48 条全量索引与篮子完整恢复
    let reloaded = StateStore::load_from_path(sf, &dir);
    assert_eq!(reloaded.history.len(), 30);
    assert_eq!(reloaded.full_history.len(), 48);
    assert_eq!(reloaded.basket.len(), 1);
    assert_eq!(reloaded.basket[0].note, "差旅凭证");

    // 4. 多关键词 AND 检索 + 按月过滤 + 发票去重统计
    let s1 = parse_json(&reloaded.search_history("项目记录_5 网关", Some("代码"), Some("2026-12"), None, 10)).unwrap();
    assert_eq!(s1.get("matched_count").and_then(JsonValue::as_u64), Some(1));

    let s2 = parse_json(&reloaded.search_history("", None, Some("2026-12"), None, 50)).unwrap();
    assert_eq!(s2.get("invoice_count").and_then(JsonValue::as_u64), Some(3));
    assert_eq!(s2.get("duplicate_invoice_count").and_then(JsonValue::as_u64), Some(1));
    assert_eq!(s2.get("total_amount_cents").and_then(JsonValue::as_i64), Some(128050 + 3650));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn bundle_fast_link_storyboard_reimbursement_and_bug_report() {
    let dir = temp_dir("bundle_v6");
    let raw_img = dir.join("raw.png");
    let red_img = dir.join("raw_redacted.png");
    let sb_img = dir.join("storyboard.png");
    let rec_mov = dir.join("bug.mov");
    fs::write(&raw_img, b"RAW_SECRET_PNG").unwrap();
    fs::write(&red_img, b"REDACTED_PNG").unwrap();
    fs::write(&sb_img, b"STORYBOARD_PNG").unwrap();
    fs::write(&rec_mov, b"VIDEO_BYTES").unwrap();

    // 1. fast_copy_or_link
    let link_dst = dir.join("fast_copy.png");
    let mode = fast_copy_or_link(&raw_img, &link_dst).unwrap();
    assert!(matches!(mode, "clonefile" | "hard_link" | "copy"));
    assert_eq!(fs::read(&link_dst).unwrap(), b"RAW_SECRET_PNG");

    // 2. export_basket_json: safe_redact + storyboard + timeline + ocr_text
    let basket_req = format!(
        r#"{{"base_dir":{},"safe_redact":true,"items":[{{"source_path":{},"redacted_path":{},"storyboard_path":{},"kind":"recording","duration_secs":42,"app_name":"VSCode","display_title":"网关超时","ocr_text":"504 Gateway Timeout","keyframe_timeline":"00:05 点击提交 -> 00:12 报错 504"}}]}}"#,
        crate::json::json_str(&dir.to_string_lossy()),
        crate::json::json_str(&raw_img.to_string_lossy()),
        crate::json::json_str(&red_img.to_string_lossy()),
        crate::json::json_str(&sb_img.to_string_lossy()),
    );
    let b_out = parse_json(&export_basket_json(&basket_req).unwrap()).unwrap();
    let b_dir = Path::new(str_of(&b_out, "bundle_dir").unwrap());
    assert!(b_dir.join("keyframes").join("01_故事板.png").exists());
    let manifest_txt = fs::read_to_string(str_of(&b_out, "manifest_path").unwrap()).unwrap();
    assert!(manifest_txt.contains(env!("CARGO_PKG_VERSION")));
    assert!(manifest_txt.contains("504 Gateway Timeout"));
    assert!(b_out.get("link_modes").is_some());

    // 3. export_reimbursement_pack_json: 日期排序 + UTF-8 BOM + 重复校验
    let reimb_req = format!(
        r#"{{"base_dir":{},"title":"2026-12差旅报销","items":[
            {{"source_path":{},"content_date":"2026-12-05","category":"付款","display_title":"星巴克","amount_cents":3650}},
            {{"source_path":{},"content_date":"2026-12-01","category":"发票","display_title":"阿里云","amount_cents":128050,"invoice_no":"INV-001"}},
            {{"source_path":{},"content_date":"2026-12-01","category":"发票","display_title":"阿里云重复","amount_cents":128050,"invoice_no":"INV-001"}}
        ]}}"#,
        crate::json::json_str(&dir.to_string_lossy()),
        crate::json::json_str(&raw_img.to_string_lossy()),
        crate::json::json_str(&red_img.to_string_lossy()),
        crate::json::json_str(&raw_img.to_string_lossy()),
    );
    let r_out = parse_json(&export_reimbursement_pack_json(&reimb_req).unwrap()).unwrap();
    assert_eq!(r_out.get("item_count").and_then(JsonValue::as_u64), Some(3));
    assert_eq!(r_out.get("unique_count").and_then(JsonValue::as_u64), Some(2));
    assert_eq!(r_out.get("duplicate_count").and_then(JsonValue::as_u64), Some(1));
    assert_eq!(r_out.get("total_amount_cents").and_then(JsonValue::as_i64), Some(131700));
    let csv_bytes = fs::read(str_of(&r_out, "csv_path").unwrap()).unwrap();
    assert!(csv_bytes.starts_with(&[0xEF, 0xBB, 0xBF]));

    // 4. export_bug_report_json
    let bug_req = format!(
        r#"{{"base_dir":{},"title":"登录超时排查","safe_redact":true,"items":[{{"source_path":{},"redacted_path":{},"storyboard_path":{},"kind":"recording","app_name":"Chrome","captured_at":"2026-12-08 11:20","ocr_text":"Error: 504 Gateway Timeout","keyframe_timeline":"00:02 点击登录 -> 00:08 504报错"}}]}}"#,
        crate::json::json_str(&dir.to_string_lossy()),
        crate::json::json_str(&rec_mov.to_string_lossy()),
        crate::json::json_str(&red_img.to_string_lossy()),
        crate::json::json_str(&sb_img.to_string_lossy()),
    );
    let bug_out = parse_json(&export_bug_report_json(&bug_req).unwrap()).unwrap();
    assert_eq!(bug_out.get("item_count").and_then(JsonValue::as_u64), Some(1));
    assert!(Path::new(str_of(&bug_out, "report_path").unwrap()).exists());
    assert!(str_of(&bug_out, "markdown").unwrap().contains("504 Gateway Timeout"));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn mcp_jsonrpc_cli_and_new_c_abi() {
    let dir = temp_dir("mcp_v6");
    let shot = dir.join("demo.png");
    fs::write(&shot, b"PNG_BYTES").unwrap();

    let sf = dir.join("state.json");
    let mut store = StateStore::load_from_path(sf, &dir);
    let mut rec = make_record("r1", &shot.to_string_lossy(), 1_796_800_000);
    rec.category = Some("发票".into());
    rec.display_title = Some("腾讯云服务器".into());
    rec.content_date = Some("2026-12-08".into());
    rec.amount_cents = Some(9900);
    rec.invoice_no = Some("TX2026120801".into());
    store.push_record(rec);
    store.basket.push(BasketItem {
        id: "b1".into(), source_path: shot.to_string_lossy().into(), kind: "screenshot".into(),
        note: "核心报错截图".into(), duration_secs: None, display_title: Some("腾讯云".into()),
        category: Some("发票".into()), content_date: Some("2026-12-08".into()),
        captured_at: None, app_name: Some("Chrome".into()), summary: None,
        ocr_text: Some("Error 502 Bad Gateway".into()), redacted_path: None,
        storyboard_path: None, keyframe_timeline: None,
    });
    let store_mtx = std::sync::Mutex::new(store);

    // 1. MCP initialize / notifications / ping / tools/list / tools/call / resources
    let init_resp = parse_json(&handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#).unwrap()).unwrap();
    assert_eq!(str_of(init_resp.get("result").unwrap(), "protocolVersion"), Some("2024-11-05"));
    assert!(handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).is_none());
    assert!(handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#).is_some());

    let tools_resp = parse_json(&handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#).unwrap()).unwrap();
    let tools = tools_resp.get("result").unwrap().get("tools").unwrap().as_array().unwrap();
    assert_eq!(tools.len(), 6);

    let call_latest = parse_json(&handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_latest_capture","arguments":{}}}"#).unwrap()).unwrap();
    assert!(call_latest.get("result").unwrap().get("content").unwrap().as_array().unwrap()[0].get("text").unwrap().as_str().unwrap().contains("腾讯云服务器"));

    let res_list = parse_json(&handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":5,"method":"resources/list"}"#).unwrap()).unwrap();
    assert_eq!(res_list.get("result").unwrap().get("resources").unwrap().as_array().unwrap().len(), 2);

    let res_read = parse_json(&handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":6,"method":"resources/read","params":{"uri":"controlforge://basket"}}"#).unwrap()).unwrap();
    assert!(res_read.get("result").unwrap().get("contents").unwrap().as_array().unwrap()[0].get("text").unwrap().as_str().unwrap().contains("核心报错截图"));

    let parse_err = parse_json(&handle_mcp_request(&store_mtx, "{bad_json").unwrap()).unwrap();
    assert_eq!(parse_err.get("error").unwrap().get("code").and_then(JsonValue::as_i64), Some(-32700));

    let method_err = parse_json(&handle_mcp_request(&store_mtx, r#"{"jsonrpc":"2.0","id":7,"method":"unknown/op"}"#).unwrap()).unwrap();
    assert_eq!(method_err.get("error").unwrap().get("code").and_then(JsonValue::as_i64), Some(-32601));

    // 2. CLI 子命令
    let cli_inv = parse_json(&run_cli_json(&store_mtx, r#"{"argv":["invoices","--month","2026-12"]}"#).unwrap()).unwrap();
    assert_eq!(cli_inv.get("total_amount_cents").and_then(JsonValue::as_i64), Some(9900));

    let cli_cfg = parse_json(&run_cli_json(&store_mtx, r#"{"command":"mcp-config","binary_path":"/usr/local/bin/controlforge"}"#).unwrap()).unwrap();
    assert!(str_of(&cli_cfg, "mcp_config_json").unwrap().contains("--mcp"));

    let cli_bug = parse_json(&run_cli_json(&store_mtx, &format!(r#"{{"command":"bug-report","base_dir":{},"title":"CLI测试单"}}"#, crate::json::json_str(&dir.to_string_lossy()))).unwrap()).unwrap();
    assert_eq!(cli_bug.get("item_count").and_then(JsonValue::as_u64), Some(1));

    // 3. 新增 C ABI 端点空指针保护 & 正常调用
    unsafe {
        for ptr in [
            cf_search_history_json(std::ptr::null()),
            cf_save_basket_json(std::ptr::null()),
            cf_update_capture_metadata_json(std::ptr::null()),
            cf_export_reimbursement_json(std::ptr::null()),
            cf_export_bug_report_json(std::ptr::null()),
            cf_run_cli_json(std::ptr::null()),
        ] {
            assert_eq!(parse_json(&read_free(ptr)).unwrap().get("ok").and_then(JsonValue::as_bool), Some(false));
        }
        let basket_ok = parse_json(&read_free(cf_get_basket_json())).unwrap();
        assert_eq!(basket_ok.get("ok").and_then(JsonValue::as_bool), Some(true));
        let cli_c = CString::new(r#"{"command":"mcp-config"}"#).unwrap();
        let cli_res = parse_json(&read_free(cf_run_cli_json(cli_c.as_ptr()))).unwrap();
        assert_eq!(cli_res.get("ok").and_then(JsonValue::as_bool), Some(true));
    }

    let _ = fs::remove_dir_all(&dir);
}
