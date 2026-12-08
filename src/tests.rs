use std::ffi::{CStr, CString};
use std::fs;
use std::path::{Path, PathBuf};
#[cfg(target_os = "macos")] use std::process::{Command, Stdio};
#[cfg(target_os = "macos")] use std::sync::Arc;
#[cfg(target_os = "macos")] use std::thread;
#[cfg(target_os = "macos")] use std::time::Duration;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::analyzer::{
    analyze_text_layout_json, analyze_video_frames_json, clean_spoken_note, format_capture_filename_json,
    format_suggested_filename, parse_date_from_filename, protect_windows_reserved_stem, sanitize_title,
    CaptureNamingStyle, CaptureSourceKind,
};
use crate::bundle::{batch_rename_json, export_basket_json};
use crate::config::{default_dirs_for_platform, default_state_file_for_macos, default_state_file_for_windows, AppConfig, CaptureRecord, StateStore};
use crate::json::{json_f64, parse_json, JsonValue};
use crate::platform::{datetime_to_epoch_secs, epoch_secs_to_datetime, is_leap_year, DateTimeParts};
use crate::recorder::{CaptureRect, RecorderEngine};
#[cfg(target_os = "macos")] use crate::recorder::{RecorderPhase, SpawnFn};
use crate::{cf_analyze_text_layout_json, cf_analyze_video_frames_json, cf_batch_rename_json, cf_export_basket_json, cf_format_capture_filename_json, cf_string_free};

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
    store.push_record(CaptureRecord { id: "shot-1".into(), kind: "screenshot".into(), mode: "region".into(), path: old.clone(), created_at_epoch: 1796620320, size_bytes: 1024, duration_secs: None, display_title: None, content_date: None, category: None, app_name: None, summary: None });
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
