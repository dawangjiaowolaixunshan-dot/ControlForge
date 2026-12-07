import AppKit
import CoreAudio
import Foundation
import SwiftUI

struct RecorderSnapshot: Codable, Equatable {
    let phase: String
    let mode: String
    let output_path: String?
    let pid: UInt32?
    let elapsed_secs: UInt64
    let started_epoch: UInt64?
    let with_mic: Bool
    let show_clicks: Bool
    let region: ScreenCaptureRect?
    let last_error: String?
    let last_finished_path: String?
    let external_capture_count: Int

    var isRecording: Bool { phase == "recording" }
    var isStopping: Bool { phase == "stopping" }
}

struct WifiSnapshot: Codable, Equatable {
    let available: Bool
    let device: String?
    let powered_on: Bool
    let network_name: String?
}

struct ConfigSnapshot: Codable, Equatable {
    var screenshot_dir: String
    var recording_dir: String
    var auto_copy_screenshot: Bool
    var record_microphone: Bool
    var record_system_audio: Bool
    var show_clicks_in_recording: Bool
    var auto_analyze_capture: Bool
    var rename_analyzed_files: Bool
    var naming_style: String

    init(
        screenshot_dir: String,
        recording_dir: String,
        auto_copy_screenshot: Bool,
        record_microphone: Bool,
        record_system_audio: Bool = false,
        show_clicks_in_recording: Bool,
        auto_analyze_capture: Bool = true,
        rename_analyzed_files: Bool = true,
        naming_style: String = "date_first"
    ) {
        self.screenshot_dir = screenshot_dir
        self.recording_dir = recording_dir
        self.auto_copy_screenshot = auto_copy_screenshot
        self.record_microphone = record_microphone
        self.record_system_audio = record_system_audio
        self.show_clicks_in_recording = show_clicks_in_recording
        self.auto_analyze_capture = auto_analyze_capture
        self.rename_analyzed_files = rename_analyzed_files
        self.naming_style = naming_style
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenshot_dir = try c.decodeIfPresent(String.self, forKey: .screenshot_dir) ?? ""
        recording_dir = try c.decodeIfPresent(String.self, forKey: .recording_dir) ?? ""
        auto_copy_screenshot = try c.decodeIfPresent(Bool.self, forKey: .auto_copy_screenshot) ?? true
        record_microphone = try c.decodeIfPresent(Bool.self, forKey: .record_microphone) ?? false
        record_system_audio = try c.decodeIfPresent(Bool.self, forKey: .record_system_audio) ?? false
        show_clicks_in_recording = try c.decodeIfPresent(Bool.self, forKey: .show_clicks_in_recording) ?? false
        auto_analyze_capture = try c.decodeIfPresent(Bool.self, forKey: .auto_analyze_capture) ?? true
        rename_analyzed_files = try c.decodeIfPresent(Bool.self, forKey: .rename_analyzed_files) ?? true
        naming_style = try c.decodeIfPresent(String.self, forKey: .naming_style) ?? "date_first"
    }
}

struct HistoryItem: Codable, Identifiable, Equatable {
    let id: String
    let kind: String
    let mode: String
    let path: String
    let created_at_epoch: UInt64
    let size_bytes: UInt64
    let duration_secs: UInt64?
    let display_title: String?
    let content_date: String?
    let category: String?
    let app_name: String?
    let summary: String?

    init(
        id: String,
        kind: String,
        mode: String,
        path: String,
        created_at_epoch: UInt64,
        size_bytes: UInt64,
        duration_secs: UInt64?,
        display_title: String? = nil,
        content_date: String? = nil,
        category: String? = nil,
        app_name: String? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.mode = mode
        self.path = path
        self.created_at_epoch = created_at_epoch
        self.size_bytes = size_bytes
        self.duration_secs = duration_secs
        self.display_title = display_title
        self.content_date = content_date
        self.category = category
        self.app_name = app_name
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        mode = try c.decode(String.self, forKey: .mode)
        path = try c.decode(String.self, forKey: .path)
        created_at_epoch = try c.decode(UInt64.self, forKey: .created_at_epoch)
        size_bytes = try c.decode(UInt64.self, forKey: .size_bytes)
        duration_secs = try c.decodeIfPresent(UInt64.self, forKey: .duration_secs)
        display_title = try c.decodeIfPresent(String.self, forKey: .display_title)
        content_date = try c.decodeIfPresent(String.self, forKey: .content_date)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        app_name = try c.decodeIfPresent(String.self, forKey: .app_name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
    }

    var fileName: String {
        URL(fileURLWithPath: path).lastPathComponent
    }
}

struct CoreSnapshot: Codable {
    let ok: Bool
    let recorder: RecorderSnapshot
    let keep_awake: Bool
    let wifi: WifiSnapshot
    let dark_mode: Bool
    let config: ConfigSnapshot
    let history: [HistoryItem]
}

struct LightSnapshot: Codable {
    let ok: Bool
    let recorder: RecorderSnapshot
    let keep_awake: Bool
    let config: ConfigSnapshot
    let history: [HistoryItem]
}

struct GenericActionResponse: Codable {
    let ok: Bool
    let message: String
    let cancelled: Bool?
    let path: String?
    let mode: String?
    let auto_copy: Bool?
    let forced_kill: Bool?
    let duration_secs: UInt64?
}

enum ToastKind {
    case info
    case success
    case warning
    case error
}

struct ToastMessage: Equatable {
    let text: String
    let kind: ToastKind
}

enum DebugLogger {
    private static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ControlForge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("debug.log")
    }()

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func log(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logURL.path) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
               let size = attrs[.size] as? UInt64, size > 256_000 {
                try? data.write(to: logURL, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: logURL, options: .atomic)
        }
    }
}

final class ControlCenterStore: ObservableObject {
    @Published var recorder = RecorderSnapshot(
        phase: "idle",
        mode: "",
        output_path: nil,
        pid: nil,
        elapsed_secs: 0,
        started_epoch: nil,
        with_mic: false,
        show_clicks: false,
        region: nil,
        last_error: nil,
        last_finished_path: nil,
        external_capture_count: 0
    )
    @Published var keepAwake = false
    @Published var wifi = WifiSnapshot(available: false, device: nil, powered_on: false, network_name: nil)
    @Published var darkMode = false
    @Published var config = ConfigSnapshot(
        screenshot_dir: "",
        recording_dir: "",
        auto_copy_screenshot: true,
        record_microphone: false,
        record_system_audio: false,
        show_clicks_in_recording: false
    )
    @Published var history: [HistoryItem] = []

    // 原生硬件状态与权限状态
    @Published var hasScreenPermission = SystemHardware.hasScreenCapturePermission()
    @Published var launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
    @Published var outputDevices: [AudioOutputDevice] = []
    @Published var selectedOutputDeviceID: AudioDeviceID = 0
    @Published var outputVolume: Float = 0.5
    @Published var outputMuted = false
    @Published var inputMuted = false
    @Published var brightness: Float? = nil
    @Published var bluetooth = BluetoothHardwareState(available: false, poweredOn: false)

    // 交互状态（拆开截屏锁与录屏锁，避免互相阻塞）
    @Published var isScreenshotRunning = false
    @Published var isRecordingTransition = false
    @Published var toast: ToastMessage? = nil
    @Published var transientStatusBarText: String? = nil

    // v0.3.0 零后台代价扩展状态（贴图与 AI 视频素材篮）
    @Published var videoBasket: [VideoBasketItem] = []
    @Published var pinnedCount = 0
    @Published var analyzingPaths: Set<String> = []

    var isBusy: Bool { isScreenshotRunning || isRecordingTransition }

    var onStatusBarNeedUpdate: (() -> Void)?
    var onGlobalFeedback: ((String, ToastKind) -> Void)?
    var onPermissionBlocked: (() -> Void)?

    // 拆分为独立队列：巡检、截屏、录屏、开关、离线分析互不阻塞
    private let pollQueue = DispatchQueue(label: "com.controlforge.poll", qos: .utility)
    private let screenshotQueue = DispatchQueue(label: "com.controlforge.screenshot", qos: .userInitiated)
    private let recordQueue = DispatchQueue(label: "com.controlforge.record", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "com.controlforge.control", qos: .userInitiated)
    private let analysisQueue = DispatchQueue(label: "com.controlforge.analysis", qos: .utility)

    private let regionSelector = RegionSelectionController()
    private let recordingBorder = RecordingBorderOverlay()
    private let systemAudioRecorder = NativeSystemAudioRecorder()
    @Published var isNativeSystemAudioRecording = false
    private var pinManager: PinnedImageManager?
    private var voiceAnnotator: VoiceAnnotatorController?
    private var batchOrganizerController: BatchOrganizerController?
    private var recordingContextTracker: RecordingContextTracker?
    private var recordingSampleTick = 0
    private var pollTimer: Timer?
    private var toastClearWork: DispatchWorkItem?
    private var statusBadgeClearWork: DispatchWorkItem?
    private var pollTickCount = 0

    init() {
        cf_init()
        DebugLogger.log("控台启动，当前录屏权限=\(hasScreenPermission)")
        systemAudioRecorder.onUnexpectedStop = { [weak self] msg in
            guard let self else { return }
            self.isNativeSystemAudioRecording = false
            self.recordingBorder.hide()
            self.recorder = RecorderSnapshot(
                phase: "error",
                mode: "",
                output_path: nil,
                pid: nil,
                elapsed_secs: 0,
                started_epoch: nil,
                with_mic: false,
                show_clicks: false,
                region: nil,
                last_error: msg,
                last_finished_path: self.recorder.last_finished_path,
                external_capture_count: self.recorder.external_capture_count
            )
            self.showToast(msg, kind: .error, duration: 4.5, showFloatingHUD: true)
            self.onStatusBarNeedUpdate?()
        }
        refreshAll()
        startPolling()
    }

    deinit {
        pollTimer?.invalidate()
        recordingBorder.hide()
        systemAudioRecorder.forceAbort()
        cf_shutdown()
    }

    private func startPolling() {
        pollTimer?.invalidate()
        // 空闲时仅 1.5s 跑一次纯内存零进程轻量巡检，录屏中才高频刷新秒表并采样焦点窗口上下文
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pollTickCount += 1
            if self.isNativeSystemAudioRecording || self.recorder.isRecording {
                self.recordingSampleTick += 1
                if self.recordingSampleTick % 5 == 0, let tracker = self.recordingContextTracker {
                    self.pollQueue.async {
                        tracker.sample()
                    }
                }
            } else if self.recordingSampleTick != 0 {
                self.recordingSampleTick = 0
            }
            if self.isNativeSystemAudioRecording {
                self.syncNativeRecordingTick()
                return
            }
            if self.recorder.isRecording || self.recorder.isStopping || self.pollTickCount % 3 == 0 {
                self.refreshLight()
            }
        }
    }

    private func syncNativeRecordingTick() {
        guard systemAudioRecorder.isRecording else { return }
        let next = RecorderSnapshot(
            phase: "recording",
            mode: systemAudioRecorder.currentMode,
            output_path: recorder.output_path,
            pid: nil,
            elapsed_secs: systemAudioRecorder.elapsedSecs,
            started_epoch: recorder.started_epoch,
            with_mic: systemAudioRecorder.currentWithMic,
            show_clicks: false,
            region: systemAudioRecorder.currentRegion,
            last_error: nil,
            last_finished_path: recorder.last_finished_path,
            external_capture_count: recorder.external_capture_count
        )
        if recorder != next {
            recorder = next
            onStatusBarNeedUpdate?()
        }
    }

    private func callRustString(_ fn: () -> UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr = fn() else { return nil }
        defer { cf_string_free(ptr) }
        return String(cString: ptr)
    }

    func refreshAll() {
        pollQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_get_snapshot() }
            let devices = SystemHardware.listOutputDevices()
            let defaultOut = SystemHardware.defaultOutputDeviceID()
            let vol = SystemHardware.getOutputVolume()
            let outMuted = SystemHardware.isOutputMuted()
            let inMuted = SystemHardware.isInputMuted()
            let bright = SystemHardware.getMainDisplayBrightness()
            let bt = SystemHardware.getBluetoothState()
            let perm = SystemHardware.hasScreenCapturePermission()

            DispatchQueue.main.async {
                if let raw, let data = raw.data(using: .utf8),
                   let snap = try? JSONDecoder().decode(CoreSnapshot.self, from: data), snap.ok {
                    self.applyRecorderAndStore(
                        recorder: snap.recorder,
                        keepAwake: snap.keep_awake,
                        config: snap.config,
                        history: snap.history
                    )
                    self.wifi = snap.wifi
                    self.darkMode = snap.dark_mode
                }
                self.hasScreenPermission = perm
                self.launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
                self.outputDevices = devices
                self.selectedOutputDeviceID = defaultOut
                self.outputVolume = vol
                self.outputMuted = outMuted
                self.inputMuted = inMuted
                self.brightness = bright
                self.bluetooth = bt
                self.onStatusBarNeedUpdate?()
            }
        }
    }

    /// 零外部子进程极轻同步：只刷新 Rust 内存录屏状态与秒表，空闲 CPU 趋近于 0
    private func refreshLight() {
        pollQueue.async { [weak self] in
            guard let self else { return }
            guard let raw = self.callRustString({ cf_get_light_snapshot() }),
                  let data = raw.data(using: .utf8),
                  let snap = try? JSONDecoder().decode(LightSnapshot.self, from: data), snap.ok else {
                return
            }
            let perm = SystemHardware.hasScreenCapturePermission()
            DispatchQueue.main.async {
                let prev = self.recorder
                let extCount = prev.external_capture_count
                let merged = RecorderSnapshot(
                    phase: snap.recorder.phase,
                    mode: snap.recorder.mode,
                    output_path: snap.recorder.output_path,
                    pid: snap.recorder.pid,
                    elapsed_secs: snap.recorder.elapsed_secs,
                    started_epoch: snap.recorder.started_epoch,
                    with_mic: snap.recorder.with_mic,
                    show_clicks: snap.recorder.show_clicks,
                    region: snap.recorder.region,
                    last_error: snap.recorder.last_error,
                    last_finished_path: snap.recorder.last_finished_path,
                    external_capture_count: extCount
                )
                self.applyRecorderAndStore(
                    recorder: merged,
                    keepAwake: snap.keep_awake,
                    config: snap.config,
                    history: snap.history
                )
                self.hasScreenPermission = perm
                if prev != merged {
                    self.onStatusBarNeedUpdate?()
                }
            }
        }
    }

    private func applyRecorderAndStore(
        recorder newRec: RecorderSnapshot,
        keepAwake newKeepAwake: Bool,
        config newConfig: ConfigSnapshot,
        history newHistory: [HistoryItem]
    ) {
        if keepAwake != newKeepAwake { keepAwake = newKeepAwake }
        if config != newConfig { config = newConfig }
        if history != newHistory { history = newHistory }

        // 若正在使用原生 ScreenCaptureKit 系统内录引擎，不让 Rust 空闲状态覆盖录制态
        if isNativeSystemAudioRecording {
            return
        }

        let wasRecording = recorder.isRecording
        if recorder != newRec { recorder = newRec }

        if newRec.isRecording, let region = newRec.region {
            if !wasRecording {
                recordingBorder.show(rect: region)
            }
        } else {
            recordingBorder.hide()
        }
    }

    func showToast(_ text: String, kind: ToastKind = .info, duration: TimeInterval = 3.2, showFloatingHUD: Bool = false) {
        toastClearWork?.cancel()
        toast = ToastMessage(text: text, kind: kind)
        if showFloatingHUD {
            onGlobalFeedback?(text, kind)
        }
        let work = DispatchWorkItem { [weak self] in
            self?.toast = nil
        }
        toastClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func flashStatusBarBadge(_ text: String, duration: TimeInterval = 2.0) {
        statusBadgeClearWork?.cancel()
        transientStatusBarText = text
        onStatusBarNeedUpdate?()
        let work = DispatchWorkItem { [weak self] in
            self?.transientStatusBarText = nil
            self?.onStatusBarNeedUpdate?()
        }
        statusBadgeClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// 每次截屏/录屏前先做真实权限自检，彻底消灭静默失败无提示的问题
    private func ensureScreenCapturePermission(actionName: String) -> Bool {
        let allowed = SystemHardware.hasScreenCapturePermission()
        hasScreenPermission = allowed
        if !allowed {
            DebugLogger.log("动作「\(actionName)」被阻断：系统录屏权限未生效")
            _ = SystemHardware.requestScreenCapturePermission()
            showToast(
                "「\(actionName)」需要重勾录屏权限：请去系统设置里删掉旧 ControlForge 后重开",
                kind: .warning,
                duration: 5.0,
                showFloatingHUD: true
            )
            onPermissionBlocked?()
            return false
        }
        return true
    }

    // MARK: - 极速无动画截屏

    func takeScreenshot(mode: Int32, dismissPanel: @escaping () -> Void) {
        DebugLogger.log("请求截屏 mode=\(mode), isScreenshotRunning=\(isScreenshotRunning)")
        guard !isScreenshotRunning else {
            onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning)
            return
        }
        guard ensureScreenCapturePermission(actionName: "极速截屏") else {
            return
        }

        dismissPanel()
        isScreenshotRunning = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            let ctxBefore = CaptureContextCollector.captureCurrentContext()
            self.screenshotQueue.async {
                let raw = self.callRustString { cf_take_screenshot(mode) }
                let ctxAfter = CaptureContextCollector.captureCurrentContext()
                let chosenCtx = (ctxAfter.appName != nil || ctxAfter.windowTitle != nil) ? ctxAfter : ctxBefore
                DebugLogger.log("截屏返回: \(raw ?? "nil")")
                DispatchQueue.main.async {
                    self.isScreenshotRunning = false
                    defer { self.refreshAll() }
                    guard let raw, let data = raw.data(using: .utf8),
                          let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data) else {
                        self.showToast("截屏响应解析失败", kind: .error, showFloatingHUD: true)
                        return
                    }
                    if !res.ok {
                        self.showToast(res.message, kind: .error, duration: 4.5, showFloatingHUD: true)
                        return
                    }
                    if res.cancelled == true {
                        return
                    }
                    if let path = res.path {
                        if res.auto_copy == true {
                            let copied = SystemHardware.copyImageFileToPasteboard(path: path)
                            if copied {
                                self.flashStatusBarBadge("✓ 已复制")
                                self.showToast("截屏已保存并复制到剪贴板 ✓", kind: .success, showFloatingHUD: true)
                            } else {
                                self.flashStatusBarBadge("✓ 已保存")
                                self.showToast("截屏已保存至目标文件夹 ✓", kind: .success, showFloatingHUD: true)
                            }
                        } else {
                            self.flashStatusBarBadge("✓ 已保存")
                            self.showToast("截屏已保存至目标文件夹 ✓", kind: .success, showFloatingHUD: true)
                        }
                        if self.config.auto_analyze_capture {
                            self.scheduleCaptureAnalysis(
                                path: path,
                                kind: "screenshot",
                                mode: res.mode ?? "region",
                                capturedDate: Date(),
                                context: chosenCtx,
                                spokenNote: nil
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - 防卡死录屏控制

    func startFullscreenRecording(dismissPanel: @escaping () -> Void) {
        DebugLogger.log("请求全屏录屏 isRecordingTransition=\(isRecordingTransition), sysAudio=\(config.record_system_audio)")
        guard !isRecordingTransition else { return }
        guard ensureScreenCapturePermission(actionName: "全屏录屏") else {
            return
        }

        let withMic = config.record_microphone
        let withSystemAudio = config.record_system_audio
        let showClicks = config.show_clicks_in_recording
        dismissPanel()
        isRecordingTransition = true

        if withSystemAudio {
            startNativeSystemAudioRecording(mode: "fullscreen_sysaudio", region: nil, withMic: withMic)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            let tracker = RecordingContextTracker(region: nil)
            self.recordingContextTracker = tracker
            self.recordingSampleTick = 0
            self.pollQueue.async { tracker.sample() }
            self.recordQueue.async {
                let raw = self.callRustString { cf_start_recording_fullscreen(withMic, showClicks) }
                DebugLogger.log("全屏录屏返回: \(raw ?? "nil")")
                DispatchQueue.main.async {
                    self.isRecordingTransition = false
                    if let raw, let data = raw.data(using: .utf8),
                       let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data), !res.ok {
                        self.recordingContextTracker = nil
                    }
                    self.handleGenericResponse(raw, successKind: .success, showFloatingHUD: true)
                    self.refreshAll()
                }
            }
        }
    }

    func startRegionRecording(dismissPanel: @escaping () -> Void) {
        DebugLogger.log("请求选区录屏 isRecordingTransition=\(isRecordingTransition), sysAudio=\(config.record_system_audio)")
        guard !isRecordingTransition else { return }
        guard ensureScreenCapturePermission(actionName: "选区录屏") else {
            return
        }

        let withMic = config.record_microphone
        let withSystemAudio = config.record_system_audio
        let showClicks = config.show_clicks_in_recording
        dismissPanel()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.regionSelector.beginSelection { [weak self] selected in
                guard let self, let rect = selected else {
                    DebugLogger.log("选区录屏已取消")
                    return
                }
                self.isRecordingTransition = true
                let cgRect = CGRect(x: Int(rect.x), y: Int(rect.y), width: Int(rect.width), height: Int(rect.height))
                let tracker = RecordingContextTracker(region: cgRect)
                self.recordingContextTracker = tracker
                self.recordingSampleTick = 0
                self.pollQueue.async { tracker.sample() }
                if withSystemAudio {
                    self.startNativeSystemAudioRecording(mode: "region_sysaudio", region: rect, withMic: withMic)
                    return
                }
                self.recordQueue.async {
                    let raw = self.callRustString {
                        cf_start_recording_region(rect.x, rect.y, rect.width, rect.height, withMic, showClicks)
                    }
                    DebugLogger.log("选区录屏返回: \(raw ?? "nil")")
                    DispatchQueue.main.async {
                        self.isRecordingTransition = false
                        if let raw, let data = raw.data(using: .utf8),
                           let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data), !res.ok {
                            self.recordingContextTracker = nil
                        }
                        self.handleGenericResponse(raw, successKind: .success, showFloatingHUD: true)
                        self.refreshAll()
                    }
                }
            }
        }
    }

    private func startNativeSystemAudioRecording(mode: String, region: ScreenCaptureRect?, withMic: Bool) {
        let dir = config.recording_dir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path
            : config.recording_dir

        if recordingContextTracker == nil {
            let cgRect = region.map { CGRect(x: Int($0.x), y: Int($0.y), width: Int($0.width), height: Int($0.height)) }
            let tracker = RecordingContextTracker(region: cgRect)
            recordingContextTracker = tracker
            recordingSampleTick = 0
            pollQueue.async { tracker.sample() }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let path = try await self.systemAudioRecorder.start(
                        mode: mode,
                        region: region,
                        outputDir: dir,
                        withMic: withMic
                    )
                    await MainActor.run {
                        self.isRecordingTransition = false
                        self.isNativeSystemAudioRecording = true
                        if let region {
                            self.recordingBorder.show(rect: region)
                        }
                        self.recorder = RecorderSnapshot(
                            phase: "recording",
                            mode: mode,
                            output_path: path,
                            pid: nil,
                            elapsed_secs: 0,
                            started_epoch: UInt64(Date().timeIntervalSince1970),
                            with_mic: withMic,
                            show_clicks: false,
                            region: region,
                            last_error: nil,
                            last_finished_path: self.recorder.last_finished_path,
                            external_capture_count: self.recorder.external_capture_count
                        )
                        self.showToast(
                            withMic ? "已开始内录（含电脑系统声 + 麦克风）" : "已开始内录（含电脑系统声音）",
                            kind: .success,
                            duration: 2.6,
                            showFloatingHUD: true
                        )
                        self.onStatusBarNeedUpdate?()
                    }
                } catch {
                    await MainActor.run {
                        self.isRecordingTransition = false
                        self.isNativeSystemAudioRecording = false
                        self.recordingContextTracker = nil
                        self.recordingBorder.hide()
                        self.showToast("启动系统内录失败：\(error.localizedDescription)", kind: .error, duration: 4.5, showFloatingHUD: true)
                        DebugLogger.log("系统内录失败: \(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func stopRecording() {
        DebugLogger.log("请求停止录屏 native=\(isNativeSystemAudioRecording)")
        guard !isRecordingTransition else { return }
        isRecordingTransition = true
        recordingBorder.hide()

        let finalContext = recordingContextTracker?.finish()
        recordingContextTracker = nil
        recordingSampleTick = 0
        let recModeSnapshot = recorder.mode

        if isNativeSystemAudioRecording {
            recorder = RecorderSnapshot(
                phase: "stopping",
                mode: recorder.mode,
                output_path: recorder.output_path,
                pid: nil,
                elapsed_secs: recorder.elapsed_secs,
                started_epoch: recorder.started_epoch,
                with_mic: recorder.with_mic,
                show_clicks: false,
                region: nil,
                last_error: nil,
                last_finished_path: recorder.last_finished_path,
                external_capture_count: recorder.external_capture_count
            )
            onStatusBarNeedUpdate?()
            Task {
                let outcome = await self.systemAudioRecorder.stop()
                await MainActor.run {
                    self.isNativeSystemAudioRecording = false
                    self.isRecordingTransition = false
                    self.recorder = RecorderSnapshot(
                        phase: "idle",
                        mode: "",
                        output_path: nil,
                        pid: nil,
                        elapsed_secs: 0,
                        started_epoch: nil,
                        with_mic: false,
                        show_clicks: false,
                        region: nil,
                        last_error: outcome.path == nil ? "内录已停止，但未生成有效视频文件" : nil,
                        last_finished_path: outcome.path ?? self.recorder.last_finished_path,
                        external_capture_count: self.recorder.external_capture_count
                    )
                    if let path = outcome.path {
                        self.flashStatusBarBadge("✓ 已存盘")
                        self.showToast("内录视频已停止并保存 ✓", kind: .success, duration: 3.4, showFloatingHUD: true)
                        self.registerExternalCapture(
                            kind: "recording",
                            mode: outcome.mode,
                            path: path,
                            durationSecs: Int64(outcome.durationSecs)
                        ) { [weak self] in
                            guard let self, self.config.auto_analyze_capture else { return }
                            self.scheduleCaptureAnalysis(
                                path: path,
                                kind: "recording",
                                mode: outcome.mode,
                                capturedDate: Date(),
                                context: finalContext,
                                spokenNote: nil
                            )
                        }
                    } else {
                        self.showToast("内录已停止（录制时间过短，未生成文件）", kind: .warning, duration: 3.6, showFloatingHUD: true)
                        self.refreshAll()
                    }
                    self.onStatusBarNeedUpdate?()
                }
            }
            return
        }

        recordQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_stop_recording() }
            DebugLogger.log("停止录屏返回: \(raw ?? "nil")")
            DispatchQueue.main.async {
                self.isRecordingTransition = false
                if let raw, let data = raw.data(using: .utf8),
                   let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data) {
                    if res.ok {
                        self.flashStatusBarBadge("✓ 已存盘")
                        self.showToast(
                            res.message,
                            kind: res.forced_kill == true ? .warning : .success,
                            duration: 3.6,
                            showFloatingHUD: true
                        )
                        if let path = res.path, self.config.auto_analyze_capture {
                            self.scheduleCaptureAnalysis(
                                path: path,
                                kind: "recording",
                                mode: recModeSnapshot.isEmpty ? "fullscreen" : recModeSnapshot,
                                capturedDate: Date(),
                                context: finalContext,
                                spokenNote: nil
                            )
                        }
                    } else {
                        self.showToast(res.message, kind: .error, duration: 4.0, showFloatingHUD: true)
                    }
                }
                self.refreshAll()
            }
        }
    }

    func emergencyResetRecording() {
        DebugLogger.log("请求急救复位")
        recordingBorder.hide()
        recordingContextTracker = nil
        recordingSampleTick = 0
        if isNativeSystemAudioRecording {
            systemAudioRecorder.forceAbort()
            isNativeSystemAudioRecording = false
        }
        isScreenshotRunning = false
        isRecordingTransition = true
        recordQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_emergency_reset_recording() }
            DebugLogger.log("急救复位返回: \(raw ?? "nil")")
            DispatchQueue.main.async {
                self.isRecordingTransition = false
                self.handleGenericResponse(raw, successKind: .warning, showFloatingHUD: true)
                self.flashStatusBarBadge("✓ 已复位")
                self.refreshAll()
            }
        }
    }

    // MARK: - 系统开关与硬件调节

    func toggleKeepAwake() {
        let target = !keepAwake
        controlQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_set_keep_awake(target) }
            DispatchQueue.main.async {
                self.handleGenericResponse(raw, successKind: .info, showFloatingHUD: false)
                self.refreshAll()
            }
        }
    }

    func toggleWifi() {
        let target = !wifi.powered_on
        controlQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_set_wifi_enabled(target) }
            DispatchQueue.main.async {
                self.handleGenericResponse(raw, successKind: .info, showFloatingHUD: false)
                self.refreshAll()
            }
        }
    }

    func toggleDarkMode() {
        let target = !darkMode
        controlQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_set_dark_mode(target) }
            DispatchQueue.main.async {
                self.handleGenericResponse(raw, successKind: .info, showFloatingHUD: false)
                self.refreshAll()
            }
        }
    }

    func toggleBluetooth() {
        if !bluetooth.available {
            SystemHardware.openBluetoothSettings()
            return
        }
        let target = !bluetooth.poweredOn
        _ = SystemHardware.setBluetoothPowered(target)
        bluetooth = BluetoothHardwareState(available: true, poweredOn: target)
        showToast(target ? "蓝牙已开启" : "蓝牙已关闭", kind: .info)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.bluetooth = SystemHardware.getBluetoothState()
        }
    }

    func selectOutputDevice(_ deviceID: AudioDeviceID) {
        if SystemHardware.setDefaultOutputDevice(deviceID) {
            selectedOutputDeviceID = deviceID
            outputVolume = SystemHardware.getOutputVolume()
            outputMuted = SystemHardware.isOutputMuted()
            if let dev = outputDevices.first(where: { $0.id == deviceID }) {
                showToast("已切换声音输出：\(dev.name)", kind: .info)
            }
        }
    }

    func setVolume(_ value: Float) {
        outputVolume = value
        SystemHardware.setOutputVolume(value)
        if value > 0.01 && outputMuted {
            outputMuted = false
        }
    }

    func toggleOutputMute() {
        let next = !outputMuted
        outputMuted = next
        SystemHardware.setOutputMuted(next)
    }

    func toggleInputMute() {
        let next = !inputMuted
        if SystemHardware.setInputMuted(next) {
            inputMuted = next
            showToast(next ? "系统麦克风已静音" : "系统麦克风已取消静音", kind: .info)
        } else {
            showToast("当前输入设备不支持直接切换静音", kind: .warning)
        }
    }

    func setBrightness(_ value: Float) {
        brightness = value
        _ = SystemHardware.setMainDisplayBrightness(value)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        switch SystemHardware.setLaunchAtLogin(enabled) {
        case .success(let active):
            launchAtLogin = active
            showToast(active ? "已开启登录自动启动" : "已关闭登录自动启动", kind: .info)
        case .failure(let err):
            launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
            showToast("设置开机自启失败：\(err.localizedDescription)", kind: .warning, duration: 4.0)
        }
    }

    // MARK: - 配置与历史管理

    func updateConfig(_ mutate: (inout ConfigSnapshot) -> Void) {
        var next = config
        mutate(&next)
        config = next
        guard let data = try? JSONEncoder().encode(next),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        controlQueue.async { [weak self] in
            guard let self else { return }
            let raw = json.withCString { ptr in
                self.callRustString { cf_update_config(ptr) }
            }
            DispatchQueue.main.async {
                if let raw, let d = raw.data(using: .utf8),
                   let res = try? JSONDecoder().decode(GenericActionResponse.self, from: d), !res.ok {
                    self.showToast(res.message, kind: .error)
                }
                self.refreshAll()
            }
        }
    }

    func clearHistory() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.callRustString { cf_clear_history() }
            DispatchQueue.main.async {
                self.handleGenericResponse(raw, successKind: .info, showFloatingHUD: false)
                self.refreshAll()
            }
        }
    }

    func copyHistoryImage(_ item: HistoryItem) {
        if SystemHardware.copyImageFileToPasteboard(path: item.path) {
            flashStatusBarBadge("✓ 已复制")
            showToast("已重新复制到剪贴板", kind: .success, showFloatingHUD: true)
        } else {
            showToast("文件不存在或无法读取图片", kind: .error, showFloatingHUD: true)
        }
    }

    // MARK: - v0.3.0 零后台代价扩展：离线秒识字 / 口播批注 / 悬浮贴图 / AI 视频素材篮

    func takeOCRScreenshot(dismissPanel: @escaping () -> Void) {
        DebugLogger.log("请求框选秒识字(OCR)")
        guard !isScreenshotRunning else {
            onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning)
            return
        }
        guard ensureScreenCapturePermission(actionName: "框选秒识字") else {
            return
        }

        dismissPanel()
        isScreenshotRunning = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            self.screenshotQueue.async {
                let raw = self.callRustString { cf_take_temp_region_screenshot() }
                DispatchQueue.main.async {
                    self.isScreenshotRunning = false
                    guard let raw, let data = raw.data(using: .utf8),
                          let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data) else {
                        self.showToast("选区识字捕获失败", kind: .error, showFloatingHUD: true)
                        return
                    }
                    if !res.ok {
                        self.showToast(res.message, kind: .error, duration: 4.0, showFloatingHUD: true)
                        return
                    }
                    if res.cancelled == true { return }
                    guard let tempPath = res.path else { return }

                    OfflineOCR.recognizeText(fromImageAt: tempPath) { [weak self] result in
                        try? FileManager.default.removeItem(atPath: tempPath)
                        guard let self else { return }
                        switch result {
                        case .success(let text):
                            if text.isEmpty {
                                self.showToast("选区内未识别到可提取文字", kind: .warning, showFloatingHUD: true)
                            } else {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                pb.setString(text, forType: .string)
                                let count = text.replacingOccurrences(of: "\n", with: "").count
                                let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(18)
                                self.flashStatusBarBadge("✓ 已识字")
                                self.showToast("已离线提取 \(count) 字并复制：\(preview)…", kind: .success, duration: 3.4, showFloatingHUD: true)
                                DebugLogger.log("OCR 成功提取 \(count) 字")
                            }
                        case .failure(let err):
                            self.showToast("离线识字失败：\(err.localizedDescription)", kind: .error, showFloatingHUD: true)
                        }
                    }
                }
            }
        }
    }

    func takeVoiceAnnotatedScreenshot(dismissPanel: @escaping () -> Void) {
        DebugLogger.log("请求口播批注截屏")
        guard !isScreenshotRunning else {
            onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning)
            return
        }
        guard ensureScreenCapturePermission(actionName: "口播批注截屏") else {
            return
        }

        dismissPanel()
        isScreenshotRunning = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            let ctxBefore = CaptureContextCollector.captureCurrentContext()
            self.screenshotQueue.async {
                let raw = self.callRustString { cf_take_temp_region_screenshot() }
                let ctxAfter = CaptureContextCollector.captureCurrentContext()
                let chosenCtx = (ctxAfter.appName != nil || ctxAfter.windowTitle != nil) ? ctxAfter : ctxBefore
                DispatchQueue.main.async {
                    self.isScreenshotRunning = false
                    guard let raw, let data = raw.data(using: .utf8),
                          let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data) else {
                        self.showToast("口播截屏捕获失败", kind: .error, showFloatingHUD: true)
                        return
                    }
                    if !res.ok {
                        self.showToast(res.message, kind: .error, duration: 4.0, showFloatingHUD: true)
                        return
                    }
                    if res.cancelled == true { return }
                    guard let tempPath = res.path else { return }

                    self.openVoiceAnnotator(imagePath: tempPath, deleteSourceAfterClose: true, initialContext: chosenCtx)
                }
            }
        }
    }

    func annotateExistingImage(path: String, dismissPanel: @escaping () -> Void) {
        guard FileManager.default.fileExists(atPath: path) else {
            showToast("原截图文件已不存在", kind: .error, showFloatingHUD: true)
            return
        }
        dismissPanel()
        openVoiceAnnotator(imagePath: path, deleteSourceAfterClose: false, initialContext: nil)
    }

    private func openVoiceAnnotator(imagePath: String, deleteSourceAfterClose: Bool, initialContext: CaptureContext? = nil) {
        let saveDir = config.screenshot_dir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path
            : config.screenshot_dir

        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.voiceAnnotator == nil {
                self.voiceAnnotator = VoiceAnnotatorController()
            }
            self.voiceAnnotator?.open(
                imagePath: imagePath,
                saveDirectory: saveDir,
                deleteSourceAfterClose: deleteSourceAfterClose
            ) { [weak self] savedPath, note, shouldPin, addToBasket in
                guard let self else { return }
                if shouldPin {
                    self.pinImage(path: savedPath)
                }
                if addToBasket {
                    self.addBasketItem(path: savedPath, kind: "annotated", note: note, durationSecs: nil)
                }
                self.flashStatusBarBadge("✓ 口播成图")
                let tip = addToBasket
                    ? "口播批注图已保存复制，并已加入 AI Agent 素材篮 ✓"
                    : (shouldPin ? "口播批注图已保存、复制并钉在屏幕上 ✓" : "口播批注图已保存并复制到剪贴板 ✓")
                self.showToast(tip, kind: .success, duration: 3.4, showFloatingHUD: true)
                self.registerExternalCapture(kind: "screenshot", mode: "voice_annotated", path: savedPath) { [weak self] in
                    guard let self, self.config.auto_analyze_capture else { return }
                    self.scheduleCaptureAnalysis(
                        path: savedPath,
                        kind: "screenshot",
                        mode: "voice_annotated",
                        capturedDate: Date(),
                        context: initialContext,
                        spokenNote: note
                    )
                }
            }
        }
    }

    private func registerExternalCapture(
        kind: String,
        mode: String,
        path: String,
        durationSecs: Int64 = -1,
        completion: (() -> Void)? = nil
    ) {
        controlQueue.async { [weak self] in
            guard let self else { return }
            _ = kind.withCString { kPtr in
                mode.withCString { mPtr in
                    path.withCString { pPtr in
                        self.callRustString { cf_register_capture_record(kPtr, mPtr, pPtr, durationSecs) }
                    }
                }
            }
            DispatchQueue.main.async {
                self.refreshAll()
                completion?()
            }
        }
    }

    // MARK: - 纯离线智能分析命名与批量整理

    func reanalyzeHistoryItem(_ item: HistoryItem) {
        guard FileManager.default.fileExists(atPath: item.path) else {
            showToast("原文件已不存在，无法重新分析", kind: .error)
            return
        }
        scheduleCaptureAnalysis(
            path: item.path,
            kind: item.kind,
            mode: item.mode,
            capturedDate: Date(timeIntervalSince1970: TimeInterval(item.created_at_epoch)),
            context: nil,
            spokenNote: nil,
            showResultToast: true
        )
    }

    func openBatchOrganizer() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.batchOrganizerController == nil {
                self.batchOrganizerController = BatchOrganizerController()
            }
            let defaultDir = self.config.screenshot_dir.isEmpty
                ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path
                : self.config.screenshot_dir
            let style = CaptureNamingStyle.from(self.config.naming_style)

            self.batchOrganizerController?.show(
                initialDirectory: defaultDir,
                namingStyle: style,
                onBatchApplied: { [weak self] pairs, metaMap in
                    guard let self else { return }
                    self.syncBatchChanges(pairs: pairs, metaMap: metaMap, isUndo: false)
                },
                onBatchUndone: { [weak self] restoredPairs in
                    guard let self else { return }
                    self.syncBatchChanges(pairs: restoredPairs, metaMap: [:], isUndo: true)
                },
                onClose: { [weak self] in
                    self?.batchOrganizerController = nil
                }
            )
        }
    }

    private func syncBatchChanges(pairs: [BatchRenamePair], metaMap: [String: CaptureAnalysisResult], isUndo: Bool) {
        for pair in pairs {
            let fromPath = isUndo ? pair.newPath : pair.oldPath
            let toPath = isUndo ? pair.oldPath : pair.newPath
            if let idx = videoBasket.firstIndex(where: { $0.sourcePath == fromPath }) {
                videoBasket[idx].sourcePath = toPath
                if let res = metaMap[pair.oldPath] {
                    applyMetadata(res, toBasketIndex: idx)
                }
            }
        }
        analysisQueue.async { [weak self] in
            guard let self else { return }
            for pair in pairs {
                let fromPath = isUndo ? pair.newPath : pair.oldPath
                let toPath = isUndo ? pair.oldPath : pair.newPath
                self.updateRustCaptureMetadata(oldPath: fromPath, newPath: toPath, result: metaMap[pair.oldPath])
            }
            DispatchQueue.main.async {
                self.refreshAll()
            }
        }
    }

    private func scheduleCaptureAnalysis(
        path: String,
        kind: String,
        mode: String,
        capturedDate: Date,
        context: CaptureContext?,
        spokenNote: String?,
        showResultToast: Bool = false
    ) {
        guard !analyzingPaths.contains(path) else { return }
        analyzingPaths.insert(path)

        let shouldRename = config.rename_analyzed_files
        let namingStyle = CaptureNamingStyle.from(config.naming_style)

        analysisQueue.async { [weak self] in
            guard let self else { return }
            let sourceURL = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else {
                DispatchQueue.main.async {
                    self.analyzingPaths.remove(path)
                }
                return
            }

            let sourceKind = CaptureSourceKind.infer(fromFileURL: sourceURL, kindHint: kind, modeHint: mode)
            let result = CaptureAnalyzer.analyzeFile(
                at: sourceURL,
                kindHint: kind,
                modeHint: mode,
                capturedDate: capturedDate,
                context: context,
                spokenNote: spokenNote
            )

            var finalURL = sourceURL
            if shouldRename && result.shouldRename {
                let targetName = CaptureNameFormatter.suggestedFileName(
                    for: result,
                    originalURL: sourceURL,
                    style: namingStyle,
                    sourceKind: sourceKind
                )
                if let movedURL = CaptureFileOperations.safeRenameFile(at: sourceURL, toFileName: targetName) {
                    finalURL = movedURL
                }
            }

            CaptureFileOperations.writeSpotlightComment(for: finalURL, result: result)
            let newPathOpt = finalURL.path != path ? finalURL.path : nil
            self.updateRustCaptureMetadata(oldPath: path, newPath: newPathOpt, result: result)
            DebugLogger.log("离线分析完成: \(path) -> \(finalURL.lastPathComponent), 分类=\(result.category), 置信=\(String(format: "%.2f", result.confidence))")

            DispatchQueue.main.async {
                self.analyzingPaths.remove(path)
                if let idx = self.videoBasket.firstIndex(where: { $0.sourcePath == path }) {
                    self.videoBasket[idx].sourcePath = finalURL.path
                    self.applyMetadata(result, toBasketIndex: idx)
                }
                self.refreshAll()
                if showResultToast {
                    let label = result.displayTitle.isEmpty ? finalURL.lastPathComponent : result.displayTitle
                    self.showToast("已离线识别为「\(result.category)」：\(label)", kind: .success, duration: 3.0)
                }
            }
        }
    }

    private func applyMetadata(_ result: CaptureAnalysisResult, toBasketIndex idx: Int) {
        guard idx < videoBasket.count else { return }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm"
        videoBasket[idx].displayTitle = result.displayTitle.isEmpty ? nil : result.displayTitle
        videoBasket[idx].category = result.category.isEmpty ? nil : result.category
        videoBasket[idx].contentDate = result.contentDate
        videoBasket[idx].capturedAt = df.string(from: result.capturedDate)
        videoBasket[idx].appName = result.appName
        videoBasket[idx].summary = result.summary.isEmpty ? nil : result.summary
    }

    private func updateRustCaptureMetadata(oldPath: String, newPath: String?, result: CaptureAnalysisResult?) {
        let title = (result?.displayTitle.isEmpty == false) ? result?.displayTitle : nil
        let contentDate = result?.contentDate
        let category = (result?.category.isEmpty == false) ? result?.category : nil
        let appName = result?.appName
        let summary = (result?.summary.isEmpty == false) ? result?.summary : nil

        _ = withOptionalCString(oldPath) { oldPtr in
            withOptionalCString(newPath) { newPtr in
                withOptionalCString(title) { titlePtr in
                    withOptionalCString(contentDate) { datePtr in
                        withOptionalCString(category) { catPtr in
                            withOptionalCString(appName) { appPtr in
                                withOptionalCString(summary) { sumPtr in
                                    self.callRustString {
                                        cf_update_capture_metadata(oldPtr, newPtr, titlePtr, datePtr, catPtr, appPtr, sumPtr)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func withOptionalCString<R>(_ value: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let value else {
            return body(nil)
        }
        return value.withCString { ptr in
            body(ptr)
        }
    }

    func pinImage(path: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.pinManager == nil {
                self.pinManager = PinnedImageManager()
            }
            if self.pinManager?.pinImage(at: path) == true {
                self.pinnedCount = self.pinManager?.activeCount ?? 0
                self.showToast("已置顶钉屏（滚轮可缩放，双击关闭）", kind: .info, duration: 2.8, showFloatingHUD: true)
            } else {
                self.showToast("无法钉屏：图片文件不存在或无法读取", kind: .error, showFloatingHUD: true)
            }
        }
    }

    func closeAllPins() {
        Task { @MainActor [weak self] in
            self?.pinManager?.closeAll()
            self?.pinnedCount = 0
            self?.showToast("已关闭全部悬浮贴图", kind: .info)
        }
    }

    func isInBasket(path: String) -> Bool {
        videoBasket.contains(where: { $0.sourcePath == path })
    }

    func toggleBasketItem(from item: HistoryItem) {
        if let idx = videoBasket.firstIndex(where: { $0.sourcePath == item.path }) {
            videoBasket.remove(at: idx)
            showToast("已从 AI Agent 素材篮移除", kind: .info)
        } else {
            let kind = item.kind == "recording" ? "recording" : (item.mode == "voice_annotated" ? "annotated" : "screenshot")
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd HH:mm"
            let capturedAtStr = df.string(from: Date(timeIntervalSince1970: TimeInterval(item.created_at_epoch)))
            addBasketItem(
                path: item.path,
                kind: kind,
                note: "",
                durationSecs: item.duration_secs,
                displayTitle: item.display_title,
                category: item.category,
                contentDate: item.content_date,
                capturedAt: capturedAtStr,
                appName: item.app_name,
                summary: item.summary
            )
            showToast("已加入 AI Agent 素材篮（共 \(videoBasket.count) 项）", kind: .success)
        }
    }

    func addBasketItem(
        path: String,
        kind: String,
        note: String,
        durationSecs: UInt64?,
        displayTitle: String? = nil,
        category: String? = nil,
        contentDate: String? = nil,
        capturedAt: String? = nil,
        appName: String? = nil,
        summary: String? = nil
    ) {
        if let idx = videoBasket.firstIndex(where: { $0.sourcePath == path }) {
            if !note.isEmpty {
                videoBasket[idx].note = note
            }
            if let displayTitle { videoBasket[idx].displayTitle = displayTitle }
            if let category { videoBasket[idx].category = category }
            if let contentDate { videoBasket[idx].contentDate = contentDate }
            if let capturedAt { videoBasket[idx].capturedAt = capturedAt }
            if let appName { videoBasket[idx].appName = appName }
            if let summary { videoBasket[idx].summary = summary }
            return
        }
        videoBasket.append(
            VideoBasketItem(
                id: UUID().uuidString,
                sourcePath: path,
                kind: kind,
                note: note,
                durationSecs: durationSecs,
                displayTitle: displayTitle,
                category: category,
                contentDate: contentDate,
                capturedAt: capturedAt,
                appName: appName,
                summary: summary
            )
        )
    }

    func removeBasketItem(id: String) {
        videoBasket.removeAll(where: { $0.id == id })
    }

    func moveBasketItem(id: String, offset: Int) {
        guard let idx = videoBasket.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + offset
        guard target >= 0 && target < videoBasket.count else { return }
        let elem = videoBasket.remove(at: idx)
        videoBasket.insert(elem, at: target)
    }

    func updateBasketNote(id: String, note: String) {
        if let idx = videoBasket.firstIndex(where: { $0.id == id }) {
            videoBasket[idx].note = note
        }
    }

    func clearBasket() {
        videoBasket.removeAll()
        showToast("已清空 AI Agent 素材篮", kind: .info)
    }

    func exportVideoBasket(openFolder: Bool = false) {
        let items = videoBasket
        guard !items.isEmpty else {
            showToast("素材篮还是空的，先点下方文件旁的收集图标加入", kind: .warning)
            return
        }
        let baseDir = config.recording_dir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path
            : config.recording_dir

        controlQueue.async { [weak self] in
            guard let self else { return }
            do {
                let exported = try VideoBasketExporter.exportBundle(items: items, baseDir: baseDir)
                DispatchQueue.main.async {
                    self.flashStatusBarBadge("✓ 素材已复制")
                    self.showToast(
                        "已打包 \(exported.itemCount) 项素材并复制指令，直接粘贴给任意 AI Agent 即可使用 ✓",
                        kind: .success,
                        duration: 4.2,
                        showFloatingHUD: true
                    )
                    if openFolder {
                        SystemHardware.openFolder(path: exported.bundleDir)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.showToast("导出素材包失败：\(error.localizedDescription)", kind: .error, showFloatingHUD: true)
                }
            }
        }
    }

    private func handleGenericResponse(_ raw: String?, successKind: ToastKind, showFloatingHUD: Bool) {
        guard let raw, let data = raw.data(using: .utf8),
              let res = try? JSONDecoder().decode(GenericActionResponse.self, from: data) else {
            return
        }
        showToast(
            res.message,
            kind: res.ok ? successKind : .error,
            duration: res.ok ? 2.8 : 4.5,
            showFloatingHUD: showFloatingHUD
        )
    }

    static func formatDuration(_ secs: UInt64) -> String {
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}
