use std::path::{Path, PathBuf};

use crate::json::{json_opt_str, json_opt_u32, json_opt_u64, json_str};

#[allow(dead_code)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecorderPhase {
    Idle,
    Recording,
    Stopping,
    Error,
}

impl RecorderPhase {
    pub fn as_str(&self) -> &'static str {
        match self {
            RecorderPhase::Idle => "idle",
            RecorderPhase::Recording => "recording",
            RecorderPhase::Stopping => "stopping",
            RecorderPhase::Error => "error",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CaptureRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl CaptureRect {
    pub fn is_valid(&self) -> bool {
        self.width >= 16 && self.height >= 16
    }

    pub fn to_json(&self) -> String {
        format!(
            "{{\"x\":{},\"y\":{},\"width\":{},\"height\":{}}}",
            self.x, self.y, self.width, self.height
        )
    }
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
            phase: RecorderPhase::Idle,
            mode: String::new(),
            output_path: None,
            pid: None,
            elapsed_secs: 0,
            started_epoch: None,
            with_mic: false,
            show_clicks: false,
            region: None,
            last_error: None,
            last_finished_path: None,
            external_capture_pids: Vec::new(),
        }
    }

    pub fn to_json(&self) -> String {
        let region_json = match self.region {
            Some(r) => r.to_json(),
            None => "null".to_string(),
        };
        format!(
            "{{\"phase\":{},\"mode\":{},\"output_path\":{},\"pid\":{},\"elapsed_secs\":{},\"started_epoch\":{},\"with_mic\":{},\"show_clicks\":{},\"region\":{},\"last_error\":{},\"last_finished_path\":{},\"external_capture_count\":{}}}",
            json_str(self.phase.as_str()),
            json_str(&self.mode),
            json_opt_str(self.output_path.as_deref()),
            json_opt_u32(self.pid),
            self.elapsed_secs,
            json_opt_u64(self.started_epoch),
            self.with_mic,
            self.show_clicks,
            region_json,
            json_opt_str(self.last_error.as_deref()),
            json_opt_str(self.last_finished_path.as_deref()),
            self.external_capture_pids.len(),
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
    use std::sync::{Arc, Mutex};
    use std::thread;
    use std::time::{Duration, Instant};

    use crate::platform::{
        force_kill_external_capture_processes, kill, list_external_capture_pids, now_epoch_secs,
        now_local_timestamp, SIGINT, SIGKILL, SIGTERM,
    };

    use super::{unique_file_path, CaptureRect, RecorderPhase, RecorderStateSnapshot, RecordingFinishOutcome};

    pub type SpawnFn = Arc<dyn Fn(&[String]) -> Result<Child, String> + Send + Sync>;

    struct RecorderInner {
        phase: RecorderPhase,
        mode: String,
        output_path: Option<PathBuf>,
        child: Option<Child>,
        pid: Option<u32>,
        started_at: Option<Instant>,
        started_epoch: Option<u64>,
        elapsed_secs: u64,
        with_mic: bool,
        show_clicks: bool,
        region: Option<CaptureRect>,
        last_error: Option<String>,
        last_finished_path: Option<String>,
        shutdown_flag: bool,
    }

    impl RecorderInner {
        fn new() -> Self {
            Self {
                phase: RecorderPhase::Idle,
                mode: String::new(),
                output_path: None,
                child: None,
                pid: None,
                started_at: None,
                started_epoch: None,
                elapsed_secs: 0,
                with_mic: false,
                show_clicks: false,
                region: None,
                last_error: None,
                last_finished_path: None,
                shutdown_flag: false,
            }
        }

        fn clear_active_process(&mut self) {
            self.child = None;
            self.pid = None;
            self.started_at = None;
            self.started_epoch = None;
            self.elapsed_secs = 0;
            self.region = None;
        }
    }

    pub struct RecorderEngine {
        inner: Arc<Mutex<RecorderInner>>,
        spawner: SpawnFn,
        graceful_timeout: Duration,
        startup_probe_delay: Duration,
    }

    impl RecorderEngine {
        pub fn new() -> Self {
            let spawner: SpawnFn = Arc::new(|args: &[String]| {
                Command::new("/usr/sbin/screencapture")
                    .args(args)
                    .stdin(Stdio::null())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped())
                    .spawn()
                    .map_err(|e| format!("启动系统录屏引擎失败: {e}"))
            });
            Self::with_custom_spawner(
                spawner,
                Duration::from_millis(4500),
                Duration::from_millis(180),
                true,
            )
        }

        pub fn with_custom_spawner(
            spawner: SpawnFn,
            graceful_timeout: Duration,
            startup_probe_delay: Duration,
            start_watchdog: bool,
        ) -> Self {
            let inner = Arc::new(Mutex::new(RecorderInner::new()));
            if start_watchdog {
                let weak = Arc::downgrade(&inner);
                thread::Builder::new()
                    .name("controlforge-recorder-watchdog".to_string())
                    .spawn(move || {
                        loop {
                            thread::sleep(Duration::from_millis(250));
                            let Some(arc) = weak.upgrade() else {
                                break;
                            };
                            let mut guard = arc.lock().unwrap_or_else(|e| e.into_inner());
                            if guard.shutdown_flag {
                                break;
                            }
                            Self::poll_locked(&mut guard);
                        }
                    })
                    .ok();
            }
            Self {
                inner,
                spawner,
                graceful_timeout,
                startup_probe_delay,
            }
        }

        /// 实时巡检进程存活，彻底杜绝界面与后台进程脱节“假死”
        fn poll_locked(inner: &mut RecorderInner) {
            if inner.phase != RecorderPhase::Recording {
                return;
            }
            if let Some(started) = inner.started_at {
                inner.elapsed_secs = started.elapsed().as_secs();
            }
            let exit_status = match inner.child.as_mut() {
                Some(child) => match child.try_wait() {
                    Ok(Some(status)) => Some(Ok(status)),
                    Ok(None) => None,
                    Err(e) => Some(Err(e.to_string())),
                },
                None => Some(Err("录屏子进程句柄已丢失".to_string())),
            };

            if let Some(result) = exit_status {
                let stderr_text = inner
                    .child
                    .as_mut()
                    .and_then(|c| c.stderr.take())
                    .map(|mut s| {
                        let mut buf = String::new();
                        let _ = s.read_to_string(&mut buf);
                        buf.trim().to_string()
                    })
                    .unwrap_or_default();

                let out_path = inner.output_path.clone();
                let valid_file = out_path
                    .as_ref()
                    .and_then(|p| fs::metadata(p).ok())
                    .map(|m| m.len() > 0)
                    .unwrap_or(false);

                inner.clear_active_process();

                if valid_file {
                    inner.phase = RecorderPhase::Idle;
                    inner.last_error = None;
                    inner.last_finished_path = out_path.map(|p| p.to_string_lossy().to_string());
                } else {
                    inner.phase = RecorderPhase::Error;
                    inner.last_error = Some(match result {
                        Ok(status) => {
                            if !stderr_text.is_empty() {
                                format!("录屏进程意外退出（退出码 {:?}）：{}", status.code(), stderr_text)
                            } else {
                                format!(
                                    "录屏进程已意外结束（退出码 {:?}）。若首次使用，请在“系统设置 → 隐私与安全性 → 录屏与系统录音”中允许 ControlForge。",
                                    status.code()
                                )
                            }
                        }
                        Err(err) => format!("录屏状态巡检异常：{err}"),
                    });
                }
            }
        }

        #[cfg(test)]
        pub fn poll_now(&self) {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            Self::poll_locked(&mut guard);
        }

        pub fn snapshot(&self, detect_external: bool) -> RecorderStateSnapshot {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            Self::poll_locked(&mut guard);
            let own_pid = guard.pid;
            let snap = RecorderStateSnapshot {
                phase: guard.phase,
                mode: guard.mode.clone(),
                output_path: guard
                    .output_path
                    .as_ref()
                    .map(|p| p.to_string_lossy().to_string()),
                pid: own_pid,
                elapsed_secs: guard.elapsed_secs,
                started_epoch: guard.started_epoch,
                with_mic: guard.with_mic,
                show_clicks: guard.show_clicks,
                region: guard.region,
                last_error: guard.last_error.clone(),
                last_finished_path: guard.last_finished_path.clone(),
                external_capture_pids: Vec::new(),
            };
            drop(guard);

            let mut snap = snap;
            if detect_external {
                snap.external_capture_pids = list_external_capture_pids(own_pid);
            }
            snap
        }

        pub fn start_fullscreen(
            &self,
            output_dir: &str,
            with_mic: bool,
            show_clicks: bool,
        ) -> Result<RecorderStateSnapshot, String> {
            self.start_internal("fullscreen", None, output_dir, with_mic, show_clicks)
        }

        pub fn start_region(
            &self,
            rect: CaptureRect,
            output_dir: &str,
            with_mic: bool,
            show_clicks: bool,
        ) -> Result<RecorderStateSnapshot, String> {
            if !rect.is_valid() {
                return Err("选区面积过小（宽高至少需 16 像素），请重新框选".to_string());
            }
            self.start_internal("region", Some(rect), output_dir, with_mic, show_clicks)
        }

        fn start_internal(
            &self,
            mode: &str,
            region: Option<CaptureRect>,
            output_dir: &str,
            with_mic: bool,
            show_clicks: bool,
        ) -> Result<RecorderStateSnapshot, String> {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            Self::poll_locked(&mut guard);

            if guard.phase == RecorderPhase::Recording || guard.phase == RecorderPhase::Stopping {
                return Err("当前正在录屏中，请先停止后再发起新录制".to_string());
            }

            let dir_path = Path::new(output_dir);
            fs::create_dir_all(dir_path).map_err(|e| format!("创建录屏存放目录失败: {e}"))?;

            let file_name = format!("录屏_{}.mov", now_local_timestamp());
            let target_path = unique_file_path(dir_path, &file_name);
            let target_str = target_path.to_string_lossy().to_string();

            let mut args: Vec<String> = vec!["-v".into(), "-C".into(), "-x".into()];
            if with_mic {
                args.push("-g".into());
            }
            if show_clicks {
                args.push("-k".into());
            }
            if let Some(r) = region {
                args.push("-R".into());
                args.push(format!("{},{},{},{}", r.x, r.y, r.width, r.height));
            } else {
                args.push("-D".into());
                args.push("1".into());
            }
            args.push(target_str);

            let mut child = (self.spawner)(&args)?;
            let pid = child.id();

            // 短暂探活，防止无权限或参数错误导致进程秒退却假装开始录制
            if !self.startup_probe_delay.is_zero() {
                thread::sleep(self.startup_probe_delay);
                if let Ok(Some(status)) = child.try_wait() {
                    let mut err_text = String::new();
                    if let Some(mut stderr) = child.stderr.take() {
                        let _ = stderr.read_to_string(&mut err_text);
                    }
                    let err_clean = err_text.trim();
                    let msg = if !err_clean.is_empty() {
                        format!("录屏启动即终止（退出码 {:?}）：{}", status.code(), err_clean)
                    } else {
                        "录屏未能正常启动。请确认已在“系统设置 → 隐私与安全性 → 录屏与系统录音”中勾选允许本软件。".to_string()
                    };
                    guard.phase = RecorderPhase::Error;
                    guard.last_error = Some(msg.clone());
                    return Err(msg);
                }
            }

            guard.phase = RecorderPhase::Recording;
            guard.mode = mode.to_string();
            guard.output_path = Some(target_path);
            guard.child = Some(child);
            guard.pid = Some(pid);
            guard.started_at = Some(Instant::now());
            guard.started_epoch = Some(now_epoch_secs());
            guard.elapsed_secs = 0;
            guard.with_mic = with_mic;
            guard.show_clicks = show_clicks;
            guard.region = region;
            guard.last_error = None;

            drop(guard);
            Ok(self.snapshot(false))
        }

        pub fn stop(&self) -> Result<RecordingFinishOutcome, String> {
            let (mut child, pid, output_path, mode, duration_secs) = {
                let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                Self::poll_locked(&mut guard);

                if guard.phase != RecorderPhase::Recording {
                    return Err("当前没有正在进行的录屏".to_string());
                }

                guard.phase = RecorderPhase::Stopping;
                let elapsed = guard
                    .started_at
                    .map(|t| t.elapsed().as_secs())
                    .unwrap_or(guard.elapsed_secs);
                let child = guard.child.take();
                let pid = guard.pid;
                let output_path = guard.output_path.clone();
                let mode = guard.mode.clone();
                (child, pid, output_path, mode, elapsed)
            };

            let mut forced_kill = false;

            if let Some(ref mut ch) = child {
                // 第一步：发 SIGINT 优雅停录，确保 .mov 封装完整可播放
                if let Some(p) = pid {
                    unsafe {
                        kill(p as i32, SIGINT);
                    }
                }
                let deadline = Instant::now() + self.graceful_timeout;
                let mut exited = false;
                while Instant::now() < deadline {
                    if let Ok(Some(_)) = ch.try_wait() {
                        exited = true;
                        break;
                    }
                    thread::sleep(Duration::from_millis(60));
                }

                // 第二步：超时未退，先升级 SIGTERM，再强制 SIGKILL 绝不假死
                if !exited {
                    forced_kill = true;
                    if let Some(p) = pid {
                        unsafe {
                            kill(p as i32, SIGTERM);
                        }
                    }
                    let term_deadline = Instant::now() + Duration::from_millis(800);
                    while Instant::now() < term_deadline {
                        if let Ok(Some(_)) = ch.try_wait() {
                            exited = true;
                            break;
                        }
                        thread::sleep(Duration::from_millis(50));
                    }
                }

                if !exited {
                    forced_kill = true;
                    let _ = ch.kill();
                    let _ = ch.wait();
                }
            }

            // 等待文件系统落盘刷新最多 300ms
            let mut size_bytes = 0u64;
            if let Some(ref p) = output_path {
                for _ in 0..6 {
                    if let Ok(meta) = fs::metadata(p) {
                        size_bytes = meta.len();
                        if size_bytes > 0 {
                            break;
                        }
                    }
                    thread::sleep(Duration::from_millis(50));
                }
            }

            let final_path = output_path
                .filter(|_| size_bytes > 0)
                .map(|p| p.to_string_lossy().to_string());

            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.clear_active_process();
            guard.phase = RecorderPhase::Idle;
            guard.last_error = if final_path.is_none() {
                Some("录屏已停止，但未生成有效视频文件（可能被系统拦截或录制时间过短）".to_string())
            } else {
                None
            };
            if let Some(ref p) = final_path {
                guard.last_finished_path = Some(p.clone());
            }

            Ok(RecordingFinishOutcome {
                path: final_path,
                size_bytes,
                duration_secs,
                mode,
                forced_kill,
            })
        }

        /// 急救复位：强制中止本引擎录屏 + 一并清扫苹果系统残留卡死的 screencapture / screencaptureui 进程
        pub fn emergency_reset(&self, kill_system_stuck: bool) -> (bool, usize) {
            let mut killed_own = false;
            let own_pid = {
                let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                let pid = guard.pid;
                if let Some(mut ch) = guard.child.take() {
                    if let Some(p) = pid {
                        unsafe {
                            kill(p as i32, SIGKILL);
                        }
                    }
                    let _ = ch.kill();
                    let _ = ch.wait();
                    killed_own = true;
                }
                guard.clear_active_process();
                guard.phase = RecorderPhase::Idle;
                guard.last_error = None;
                pid
            };

            let killed_external = if kill_system_stuck {
                force_kill_external_capture_processes(own_pid)
            } else {
                0
            };

            (killed_own, killed_external)
        }

        pub fn shutdown(&self) {
            {
                let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                guard.shutdown_flag = true;
            }
            let _ = self.stop();
            let _ = self.emergency_reset(false);
        }
    }

    impl Drop for RecorderEngine {
        fn drop(&mut self) {
            self.shutdown();
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod stub_engine {
    use super::{CaptureRect, RecorderStateSnapshot, RecordingFinishOutcome};

    pub struct RecorderEngine;

    impl RecorderEngine {
        pub fn new() -> Self {
            Self
        }

        pub fn snapshot(&self, _detect_external: bool) -> RecorderStateSnapshot {
            RecorderStateSnapshot::idle()
        }

        pub fn start_fullscreen(
            &self,
            _output_dir: &str,
            _with_mic: bool,
            _show_clicks: bool,
        ) -> Result<RecorderStateSnapshot, String> {
            Err("该操作在 Windows 端由原生录制服务处理".to_string())
        }

        pub fn start_region(
            &self,
            rect: CaptureRect,
            _output_dir: &str,
            _with_mic: bool,
            _show_clicks: bool,
        ) -> Result<RecorderStateSnapshot, String> {
            if !rect.is_valid() {
                return Err("选区面积过小（宽高至少需 16 像素），请重新框选".to_string());
            }
            Err("该操作在 Windows 端由原生录制服务处理".to_string())
        }

        pub fn stop(&self) -> Result<RecordingFinishOutcome, String> {
            Err("该操作在 Windows 端由原生录制服务处理".to_string())
        }

        pub fn emergency_reset(&self, _kill_system_stuck: bool) -> (bool, usize) {
            (false, 0)
        }

        pub fn shutdown(&self) {}
    }
}

#[cfg(target_os = "macos")]
pub use macos_engine::RecorderEngine;
#[cfg(all(test, target_os = "macos"))]
pub use macos_engine::SpawnFn;
#[cfg(not(target_os = "macos"))]
pub use stub_engine::RecorderEngine;

#[allow(dead_code)]
pub fn unique_file_path(dir: &Path, base_name: &str) -> PathBuf {
    let candidate = dir.join(base_name);
    if !candidate.exists() {
        return candidate;
    }
    let stem = Path::new(base_name)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("capture");
    let ext = Path::new(base_name)
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    for idx in 1..1000 {
        let next = if ext.is_empty() {
            dir.join(format!("{stem}_{idx}"))
        } else {
            dir.join(format!("{stem}_{idx}.{ext}"))
        };
        if !next.exists() {
            return next;
        }
    }
    candidate
}
