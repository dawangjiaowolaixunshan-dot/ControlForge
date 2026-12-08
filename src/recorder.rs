use std::path::{Path, PathBuf};

use crate::json::{json_opt_str, json_opt_u32, json_opt_u64, json_str};

#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecorderPhase { Idle, Recording, Stopping, Error }

impl RecorderPhase {
    pub fn as_str(&self) -> &'static str {
        match self { Self::Idle => "idle", Self::Recording => "recording", Self::Stopping => "stopping", Self::Error => "error" }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CaptureRect { pub x: i32, pub y: i32, pub width: i32, pub height: i32 }

impl CaptureRect {
    pub fn is_valid(&self) -> bool { self.width >= 16 && self.height >= 16 }
    pub fn to_json(&self) -> String { format!("{{\"x\":{},\"y\":{},\"width\":{},\"height\":{}}}", self.x, self.y, self.width, self.height) }
}

#[derive(Debug, Clone)]
pub struct RecorderStateSnapshot {
    pub phase: RecorderPhase,
    pub mode: String,
    pub output_path: Option<String>,
    pub pid: Option<u32>,
    pub elapsed_secs: u64,
    pub started_epoch: Option<u64>,
    pub with_mic: bool,
    pub show_clicks: bool,
    pub region: Option<CaptureRect>,
    pub last_error: Option<String>,
    pub last_finished_path: Option<String>,
    pub external_capture_pids: Vec<u32>,
}

impl RecorderStateSnapshot {
    #[allow(dead_code)]
    pub fn idle() -> Self {
        Self {
            phase: RecorderPhase::Idle, mode: String::new(), output_path: None, pid: None,
            elapsed_secs: 0, started_epoch: None, with_mic: false, show_clicks: false,
            region: None, last_error: None, last_finished_path: None, external_capture_pids: Vec::new(),
        }
    }
    pub fn to_json(&self) -> String {
        let region = self.region.map(|r| r.to_json()).unwrap_or_else(|| "null".into());
        format!(
            "{{\"phase\":{},\"mode\":{},\"output_path\":{},\"pid\":{},\"elapsed_secs\":{},\"started_epoch\":{},\"with_mic\":{},\"show_clicks\":{},\"region\":{},\"last_error\":{},\"last_finished_path\":{},\"external_capture_count\":{}}}",
            json_str(self.phase.as_str()), json_str(&self.mode), json_opt_str(self.output_path.as_deref()),
            json_opt_u32(self.pid), self.elapsed_secs, json_opt_u64(self.started_epoch),
            self.with_mic, self.show_clicks, region, json_opt_str(self.last_error.as_deref()),
            json_opt_str(self.last_finished_path.as_deref()), self.external_capture_pids.len(),
        )
    }
}

#[derive(Debug, Clone)]
pub struct RecordingFinishOutcome {
    pub path: Option<String>,
    pub size_bytes: u64,
    pub duration_secs: u64,
    pub mode: String,
    pub forced_kill: bool,
}

#[cfg(target_os = "macos")]
mod macos_engine {
    use std::fs;
    use std::io::Read;
    use std::path::{Path, PathBuf};
    use std::process::{Child, Command, Stdio};
    use std::sync::{Arc, Condvar, Mutex};
    use std::thread;
    use std::time::{Duration, Instant};

    use crate::platform::{force_kill_external_capture_processes, kill, list_external_capture_pids, now_epoch_secs, now_local_timestamp, SIGINT, SIGKILL, SIGTERM};
    use super::{unique_file_path, CaptureRect, RecorderPhase, RecorderStateSnapshot, RecordingFinishOutcome};

    pub type SpawnFn = Arc<dyn Fn(&[String]) -> Result<Child, String> + Send + Sync>;

    struct Inner {
        phase: RecorderPhase, mode: String, output_path: Option<PathBuf>, child: Option<Child>,
        pid: Option<u32>, started_at: Option<Instant>, started_epoch: Option<u64>, elapsed_secs: u64,
        with_mic: bool, show_clicks: bool, region: Option<CaptureRect>,
        last_error: Option<String>, last_finished_path: Option<String>, shutdown_flag: bool,
    }

    impl Inner {
        fn new() -> Self {
            Self {
                phase: RecorderPhase::Idle, mode: String::new(), output_path: None, child: None, pid: None,
                started_at: None, started_epoch: None, elapsed_secs: 0, with_mic: false, show_clicks: false,
                region: None, last_error: None, last_finished_path: None, shutdown_flag: false,
            }
        }
        fn clear_active(&mut self) {
            self.child = None; self.pid = None; self.started_at = None;
            self.started_epoch = None; self.elapsed_secs = 0; self.region = None;
        }
    }

    pub struct RecorderEngine {
        inner: Arc<(Mutex<Inner>, Condvar)>,
        spawner: SpawnFn,
        graceful_timeout: Duration,
        startup_probe_delay: Duration,
    }

    impl RecorderEngine {
        pub fn new() -> Self {
            let spawner: SpawnFn = Arc::new(|args| {
                Command::new("/usr/sbin/screencapture").args(args)
                    .stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped())
                    .spawn().map_err(|e| format!("启动系统录屏引擎失败: {e}"))
            });
            Self::with_custom_spawner(spawner, Duration::from_millis(4500), Duration::from_millis(180), true)
        }

        pub fn with_custom_spawner(spawner: SpawnFn, graceful_timeout: Duration, startup_probe_delay: Duration, start_watchdog: bool) -> Self {
            let inner = Arc::new((Mutex::new(Inner::new()), Condvar::new()));
            if start_watchdog {
                let weak = Arc::downgrade(&inner);
                let _ = thread::Builder::new().name("controlforge-watchdog".into()).spawn(move || loop {
                    let Some(arc) = weak.upgrade() else { break };
                    let (lock, cvar) = &*arc;
                    let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
                    while g.phase != RecorderPhase::Recording && !g.shutdown_flag {
                        g = cvar.wait(g).unwrap_or_else(|e| e.into_inner());
                    }
                    if g.shutdown_flag { break; }
                    Self::poll_locked(&mut g);
                    if g.phase == RecorderPhase::Recording && !g.shutdown_flag {
                        let (ng, _) = cvar.wait_timeout(g, Duration::from_millis(250)).unwrap_or_else(|e| e.into_inner());
                        drop(ng);
                    }
                });
            }
            Self { inner, spawner, graceful_timeout, startup_probe_delay }
        }

        fn read_stderr(child: &mut Child) -> String {
            child.stderr.take().map(|mut s| { let mut b = String::new(); let _ = s.read_to_string(&mut b); b.trim().into() }).unwrap_or_default()
        }

        fn poll_locked(inner: &mut Inner) {
            if inner.phase != RecorderPhase::Recording { return; }
            if let Some(t) = inner.started_at { inner.elapsed_secs = t.elapsed().as_secs(); }
            let exited = match inner.child.as_mut() {
                Some(c) => match c.try_wait() { Ok(Some(st)) => Some(Ok(st)), Ok(None) => None, Err(e) => Some(Err(e.to_string())) },
                None => Some(Err("录屏子进程句柄已丢失".into())),
            };
            if let Some(res) = exited {
                let stderr = inner.child.as_mut().map(Self::read_stderr).unwrap_or_default();
                let out_path = inner.output_path.clone();
                let valid = out_path.as_ref().and_then(|p| fs::metadata(p).ok()).is_some_and(|m| m.len() > 0);
                inner.clear_active();
                if valid {
                    inner.phase = RecorderPhase::Idle;
                    inner.last_error = None;
                    inner.last_finished_path = out_path.map(|p| p.to_string_lossy().into());
                } else {
                    inner.phase = RecorderPhase::Error;
                    inner.last_error = Some(match res {
                        Ok(st) if !stderr.is_empty() => format!("录屏进程意外退出（退出码 {:?}）：{stderr}", st.code()),
                        Ok(st) => format!("录屏进程已意外结束（退出码 {:?}）。若首次使用，请在“系统设置 → 隐私与安全性 → 录屏与系统录音”中允许 ControlForge。", st.code()),
                        Err(err) => format!("录屏状态巡检异常：{err}"),
                    });
                }
            }
        }

        #[cfg(test)]
        pub fn poll_now(&self) { Self::poll_locked(&mut self.inner.0.lock().unwrap_or_else(|e| e.into_inner())); }

        pub fn snapshot(&self, detect_external: bool) -> RecorderStateSnapshot {
            let mut g = self.inner.0.lock().unwrap_or_else(|e| e.into_inner());
            Self::poll_locked(&mut g);
            let own_pid = g.pid;
            let mut snap = RecorderStateSnapshot {
                phase: g.phase, mode: g.mode.clone(),
                output_path: g.output_path.as_ref().map(|p| p.to_string_lossy().into()),
                pid: own_pid, elapsed_secs: g.elapsed_secs, started_epoch: g.started_epoch,
                with_mic: g.with_mic, show_clicks: g.show_clicks, region: g.region,
                last_error: g.last_error.clone(), last_finished_path: g.last_finished_path.clone(),
                external_capture_pids: Vec::new(),
            };
            drop(g);
            if detect_external { snap.external_capture_pids = list_external_capture_pids(own_pid); }
            snap
        }

        pub fn start_fullscreen(&self, dir: &str, with_mic: bool, show_clicks: bool) -> Result<RecorderStateSnapshot, String> {
            self.start_fullscreen_on_display(1, dir, with_mic, show_clicks)
        }

        pub fn start_fullscreen_on_display(&self, display_index: u32, dir: &str, with_mic: bool, show_clicks: bool) -> Result<RecorderStateSnapshot, String> {
            self.start_internal("fullscreen", None, display_index.max(1), dir, with_mic, show_clicks)
        }

        pub fn start_region(&self, rect: CaptureRect, dir: &str, with_mic: bool, show_clicks: bool) -> Result<RecorderStateSnapshot, String> {
            if !rect.is_valid() { return Err("选区面积过小（宽高至少需 16 像素），请重新框选".into()); }
            self.start_internal("region", Some(rect), 1, dir, with_mic, show_clicks)
        }

        fn start_internal(&self, mode: &str, region: Option<CaptureRect>, display_index: u32, dir: &str, with_mic: bool, show_clicks: bool) -> Result<RecorderStateSnapshot, String> {
            let mut g = self.inner.0.lock().unwrap_or_else(|e| e.into_inner());
            Self::poll_locked(&mut g);
            if matches!(g.phase, RecorderPhase::Recording | RecorderPhase::Stopping) {
                return Err("当前正在录屏中，请先停止后再发起新录制".into());
            }
            let dir_path = Path::new(dir);
            fs::create_dir_all(dir_path).map_err(|e| format!("创建录屏存放目录失败: {e}"))?;
            let target = unique_file_path(dir_path, &format!("录屏_{}.mov", now_local_timestamp()));
            let mut args: Vec<String> = vec!["-v".into(), "-C".into(), "-x".into()];
            if with_mic { args.push("-g".into()); }
            if show_clicks { args.push("-k".into()); }
            match region {
                Some(r) => args.extend(["-R".into(), format!("{},{},{},{}", r.x, r.y, r.width, r.height)]),
                None => args.extend(["-D".into(), display_index.max(1).to_string()]),
            }
            args.push(target.to_string_lossy().into());

            let mut child = (self.spawner)(&args)?;
            let pid = child.id();
            if !self.startup_probe_delay.is_zero() {
                thread::sleep(self.startup_probe_delay);
                if let Ok(Some(st)) = child.try_wait() {
                    let err = Self::read_stderr(&mut child);
                    let msg = if !err.is_empty() { format!("录屏启动即终止（退出码 {:?}）：{err}", st.code()) }
                        else { "录屏未能正常启动。请确认已在“系统设置 → 隐私与安全性 → 录屏与系统录音”中勾选允许本软件。".into() };
                    g.phase = RecorderPhase::Error; g.last_error = Some(msg.clone());
                    return Err(msg);
                }
            }
            g.phase = RecorderPhase::Recording; g.mode = mode.into(); g.output_path = Some(target);
            g.child = Some(child); g.pid = Some(pid); g.started_at = Some(Instant::now());
            g.started_epoch = Some(now_epoch_secs()); g.elapsed_secs = 0;
            g.with_mic = with_mic; g.show_clicks = show_clicks; g.region = region; g.last_error = None;
            drop(g);
            self.inner.1.notify_one();
            Ok(self.snapshot(false))
        }

        fn wait_exit(child: &mut Child, timeout: Duration, step_ms: u64) -> bool {
            let deadline = Instant::now() + timeout;
            while Instant::now() < deadline {
                if matches!(child.try_wait(), Ok(Some(_))) { return true; }
                thread::sleep(Duration::from_millis(step_ms));
            }
            false
        }

        pub fn stop(&self) -> Result<RecordingFinishOutcome, String> {
            let (mut child, pid, out_path, mode, duration_secs) = {
                let mut g = self.inner.0.lock().unwrap_or_else(|e| e.into_inner());
                Self::poll_locked(&mut g);
                if g.phase != RecorderPhase::Recording { return Err("当前没有正在进行的录屏".into()); }
                g.phase = RecorderPhase::Stopping;
                let dur = g.started_at.map(|t| t.elapsed().as_secs()).unwrap_or(g.elapsed_secs);
                (g.child.take(), g.pid, g.output_path.clone(), g.mode.clone(), dur)
            };

            let mut forced_kill = false;
            if let Some(ref mut ch) = child {
                if let Some(p) = pid { unsafe { kill(p as i32, SIGINT); } }
                let mut exited = Self::wait_exit(ch, self.graceful_timeout, 60);
                if !exited {
                    forced_kill = true;
                    if let Some(p) = pid { unsafe { kill(p as i32, SIGTERM); } }
                    exited = Self::wait_exit(ch, Duration::from_millis(800), 50);
                }
                if !exited { forced_kill = true; let _ = ch.kill(); let _ = ch.wait(); }
            }

            let mut size_bytes = 0u64;
            if let Some(ref p) = out_path {
                for _ in 0..6 {
                    if let Ok(m) = fs::metadata(p) { size_bytes = m.len(); if size_bytes > 0 { break; } }
                    thread::sleep(Duration::from_millis(50));
                }
            }
            let final_path = out_path.filter(|_| size_bytes > 0).map(|p| p.to_string_lossy().to_string());
            let mut g = self.inner.0.lock().unwrap_or_else(|e| e.into_inner());
            g.clear_active(); g.phase = RecorderPhase::Idle;
            g.last_error = final_path.is_none().then(|| "录屏已停止，但未生成有效视频文件（可能被系统拦截或录制时间过短）".into());
            if let Some(ref p) = final_path { g.last_finished_path = Some(p.clone()); }
            drop(g);
            self.inner.1.notify_all();
            Ok(RecordingFinishOutcome { path: final_path, size_bytes, duration_secs, mode, forced_kill })
        }

        pub fn emergency_reset(&self, kill_system_stuck: bool) -> (bool, usize) {
            let mut killed_own = false;
            let own_pid = {
                let mut g = self.inner.0.lock().unwrap_or_else(|e| e.into_inner());
                let pid = g.pid;
                if let Some(mut ch) = g.child.take() {
                    if let Some(p) = pid { unsafe { kill(p as i32, SIGKILL); } }
                    let _ = ch.kill(); let _ = ch.wait();
                    killed_own = true;
                }
                g.clear_active(); g.phase = RecorderPhase::Idle; g.last_error = None;
                pid
            };
            self.inner.1.notify_all();
            (killed_own, if kill_system_stuck { force_kill_external_capture_processes(own_pid) } else { 0 })
        }

        pub fn shutdown(&self) {
            {
                let mut g = self.inner.0.lock().unwrap_or_else(|e| e.into_inner());
                g.shutdown_flag = true;
            }
            self.inner.1.notify_all();
            let _ = self.stop();
            let _ = self.emergency_reset(false);
        }
    }
    impl Drop for RecorderEngine { fn drop(&mut self) { self.shutdown(); } }
}

#[cfg(not(target_os = "macos"))]
mod stub_engine {
    use super::{CaptureRect, RecorderStateSnapshot, RecordingFinishOutcome};
    pub struct RecorderEngine;
    impl RecorderEngine {
        pub fn new() -> Self { Self }
        pub fn snapshot(&self, _: bool) -> RecorderStateSnapshot { RecorderStateSnapshot::idle() }
        pub fn start_fullscreen(&self, _: &str, _: bool, _: bool) -> Result<RecorderStateSnapshot, String> { Err("该操作在 Windows 端由原生录制服务处理".into()) }
        pub fn start_fullscreen_on_display(&self, _: u32, _: &str, _: bool, _: bool) -> Result<RecorderStateSnapshot, String> { Err("该操作在 Windows 端由原生录制服务处理".into()) }
        pub fn start_region(&self, rect: CaptureRect, _: &str, _: bool, _: bool) -> Result<RecorderStateSnapshot, String> {
            if !rect.is_valid() { return Err("选区面积过小（宽高至少需 16 像素），请重新框选".into()); }
            Err("该操作在 Windows 端由原生录制服务处理".into())
        }
        pub fn stop(&self) -> Result<RecordingFinishOutcome, String> { Err("该操作在 Windows 端由原生录制服务处理".into()) }
        pub fn emergency_reset(&self, _: bool) -> (bool, usize) { (false, 0) }
        pub fn shutdown(&self) {}
    }
}

#[cfg(target_os = "macos")] pub use macos_engine::RecorderEngine;
#[cfg(all(test, target_os = "macos"))] pub use macos_engine::SpawnFn;
#[cfg(not(target_os = "macos"))] pub use stub_engine::RecorderEngine;

#[allow(dead_code)]
pub fn unique_file_path(dir: &Path, base_name: &str) -> PathBuf {
    let candidate = dir.join(base_name);
    if !candidate.exists() { return candidate; }
    let stem = Path::new(base_name).file_stem().and_then(|s| s.to_str()).unwrap_or("capture");
    let ext = Path::new(base_name).extension().and_then(|s| s.to_str()).unwrap_or("");
    for idx in 1..1000 {
        let next = if ext.is_empty() { dir.join(format!("{stem}_{idx}")) } else { dir.join(format!("{stem}_{idx}.{ext}")) };
        if !next.exists() { return next; }
    }
    candidate
}
