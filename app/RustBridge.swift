import AppKit
import CoreAudio
import Foundation
import SwiftUI

struct RecorderSnapshot: Codable, Equatable {
    let phase: String; let mode: String; let output_path: String?; let pid: UInt32?
    let elapsed_secs: UInt64; let started_epoch: UInt64?; let with_mic: Bool; let show_clicks: Bool
    let region: ScreenCaptureRect?; let last_error: String?; let last_finished_path: String?; let external_capture_count: Int
    var isRecording: Bool { phase == "recording" }
    var isStopping: Bool { phase == "stopping" }
    static let idle = RecorderSnapshot(phase: "idle", mode: "", output_path: nil, pid: nil, elapsed_secs: 0, started_epoch: nil, with_mic: false, show_clicks: false, region: nil, last_error: nil, last_finished_path: nil, external_capture_count: 0)
}

struct WifiSnapshot: Codable, Equatable { let available: Bool; let device: String?; let powered_on: Bool; let network_name: String? }

struct ConfigSnapshot: Codable, Equatable {
    var screenshot_dir = ""; var recording_dir = ""; var auto_copy_screenshot = true
    var record_microphone = false; var record_system_audio = false; var show_clicks_in_recording = false
    var auto_analyze_capture = true; var rename_analyzed_files = true
    var naming_style = "date_first"; var recording_preset = "balanced"

    init() {}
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
        recording_preset = try c.decodeIfPresent(String.self, forKey: .recording_preset) ?? "balanced"
    }
}

struct HistoryItem: Codable, Identifiable, Equatable {
    let id: String; let kind: String; let mode: String; let path: String
    let created_at_epoch: UInt64; let size_bytes: UInt64; let duration_secs: UInt64?
    let display_title: String?; let content_date: String?; let category: String?; let app_name: String?; let summary: String?
    var fileName: String { URL(fileURLWithPath: path).lastPathComponent }
    var searchableText: String { [fileName, display_title, category, app_name, content_date, summary].compactMap { $0 }.joined(separator: " ").lowercased() }
}

struct VideoBasketItem: Identifiable, Codable, Equatable {
    let id: String; var sourcePath: String; let kind: String; var note: String; let durationSecs: UInt64?
    var displayTitle: String? = nil; var category: String? = nil; var contentDate: String? = nil
    var capturedAt: String? = nil; var appName: String? = nil; var summary: String? = nil
    var fileName: String { URL(fileURLWithPath: sourcePath).lastPathComponent }
}

struct CoreSnapshot: Codable { let ok: Bool; let recorder: RecorderSnapshot; let keep_awake: Bool; let wifi: WifiSnapshot; let dark_mode: Bool; let config: ConfigSnapshot; let history: [HistoryItem] }
struct LightSnapshot: Codable { let ok: Bool; let recorder: RecorderSnapshot; let keep_awake: Bool; let config: ConfigSnapshot; let history: [HistoryItem] }
struct GenericActionResponse: Codable { let ok: Bool; let message: String; let cancelled: Bool?; let path: String?; let mode: String?; let auto_copy: Bool?; let forced_kill: Bool?; let duration_secs: UInt64? }
enum ToastKind { case info, success, warning, error }
struct ToastMessage: Equatable { let text: String; let kind: ToastKind }

final class ControlCenterStore: ObservableObject {
    @Published var recorder = RecorderSnapshot.idle
    @Published var keepAwake = false
    @Published var wifi = WifiSnapshot(available: false, device: nil, powered_on: false, network_name: nil)
    @Published var darkMode = false
    @Published var config = ConfigSnapshot()
    @Published var history: [HistoryItem] = []

    @Published var hasScreenPermission = SystemHardware.hasScreenCapturePermission()
    @Published var launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
    @Published var outputDevices: [AudioOutputDevice] = []
    @Published var selectedOutputDeviceID: AudioDeviceID = 0
    @Published var outputVolume: Float = 0.5
    @Published var outputMuted = false
    @Published var inputMuted = false
    @Published var brightness: Float?
    @Published var bluetooth = BluetoothHardwareState(available: false, poweredOn: false)

    @Published var isScreenshotRunning = false
    @Published var isRecordingTransition = false
    @Published var isNativeSystemAudioRecording = false
    @Published var toast: ToastMessage?
    @Published var transientStatusBarText: String?
    @Published var videoBasket: [VideoBasketItem] = []
    @Published var pinnedCount = 0
    @Published var analyzingPaths: Set<String> = []

    var onStatusBarNeedUpdate: (() -> Void)?
    var onGlobalFeedback: ((String, ToastKind) -> Void)?
    var onPermissionBlocked: (() -> Void)?
    var onQuickCaptureBar: ((String) -> Void)?

    private let pollQueue = DispatchQueue(label: "com.controlforge.poll", qos: .utility)
    private let shotQueue = DispatchQueue(label: "com.controlforge.screenshot", qos: .userInitiated)
    private let recQueue = DispatchQueue(label: "com.controlforge.record", qos: .userInitiated)
    private let ctrlQueue = DispatchQueue(label: "com.controlforge.control", qos: .userInitiated)
    private let analyzeQueue = DispatchQueue(label: "com.controlforge.analysis", qos: .utility)

    private let regionSelector = RegionSelectionController()
    private let recordingBorder = RecordingBorderOverlay()
    private let systemAudioRecorder = NativeSystemAudioRecorder()
    private var pinManager: PinnedImageManager?
    private var voiceAnnotator: VoiceAnnotatorController?
    private var batchOrganizer: BatchOrganizerController?
    private var recordingTracker: RecordingContextTracker?
    private var pollTimer: Timer?
    private var toastWork: DispatchWorkItem?
    private var badgeWork: DispatchWorkItem?
    private var pollTick = 0
    private var sampleTick = 0
    private let pathLock = NSLock()
    private var renamedPathMap: [String: String] = [:]

    func recordPathRename(from oldPath: String, to newPath: String) {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return }
        pathLock.lock(); renamedPathMap[oldPath] = newPath; pathLock.unlock()
    }

    func resolveCurrentPath(_ path: String) -> String {
        var cur = path
        pathLock.lock()
        for _ in 0..<8 {
            guard let next = renamedPathMap[cur], next != cur else { break }
            cur = next
        }
        pathLock.unlock()
        return cur
    }

    func revealFile(path: String) {
        SystemHardware.revealInFinder(path: resolveCurrentPath(path))
    }

    init() {
        cf_init()
        systemAudioRecorder.onUnexpectedStop = { [weak self] msg in
            guard let self else { return }
            self.isNativeSystemAudioRecording = false; self.recordingBorder.hide()
            self.recorder = RecorderSnapshot(phase: "error", mode: "", output_path: nil, pid: nil, elapsed_secs: 0, started_epoch: nil, with_mic: false, show_clicks: false, region: nil, last_error: msg, last_finished_path: self.recorder.last_finished_path, external_capture_count: self.recorder.external_capture_count)
            self.showToast(msg, kind: .error, duration: 4.5, hud: true); self.onStatusBarNeedUpdate?()
        }
        refreshAll()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.pollTick += 1
            if self.isNativeSystemAudioRecording || self.recorder.isRecording {
                self.sampleTick += 1
                if self.sampleTick % 5 == 0, let tr = self.recordingTracker { self.pollQueue.async { tr.sample() } }
            } else { self.sampleTick = 0 }
            if self.isNativeSystemAudioRecording { self.syncNativeTick(); return }
            if self.recorder.isRecording || self.recorder.isStopping || self.pollTick % 3 == 0 { self.refreshLight() }
        }
    }

    deinit { pollTimer?.invalidate(); recordingBorder.hide(); systemAudioRecorder.forceAbort(); cf_shutdown() }

    private func rustCall(_ fn: () -> UnsafeMutablePointer<CChar>?) -> String? {
        guard let p = fn() else { return nil }
        defer { cf_string_free(p) }
        return String(cString: p)
    }

    private func decode<T: Decodable>(_ raw: String?, _ type: T.Type) -> T? {
        raw?.data(using: .utf8).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func syncNativeTick() {
        guard systemAudioRecorder.isRecording else { return }
        let next = RecorderSnapshot(phase: "recording", mode: systemAudioRecorder.currentMode, output_path: recorder.output_path, pid: nil, elapsed_secs: systemAudioRecorder.elapsedSecs, started_epoch: recorder.started_epoch, with_mic: systemAudioRecorder.currentWithMic, show_clicks: false, region: systemAudioRecorder.currentRegion, last_error: nil, last_finished_path: recorder.last_finished_path, external_capture_count: recorder.external_capture_count)
        if recorder != next { recorder = next; onStatusBarNeedUpdate?() }
    }

    func refreshAll() {
        pollQueue.async { [weak self] in
            guard let self else { return }
            let snap = self.decode(self.rustCall { cf_get_snapshot() }, CoreSnapshot.self)
            let devs = SystemHardware.listOutputDevices(), defOut = SystemHardware.defaultOutputDeviceID()
            let vol = SystemHardware.getOutputVolume(), om = SystemHardware.isOutputMuted(), im = SystemHardware.isInputMuted()
            let br = SystemHardware.getMainDisplayBrightness(), bt = SystemHardware.getBluetoothState(), perm = SystemHardware.hasScreenCapturePermission()
            DispatchQueue.main.async {
                if let snap, snap.ok {
                    self.applyCommon(snap.recorder, snap.keep_awake, snap.config, snap.history)
                    self.wifi = snap.wifi; self.darkMode = snap.dark_mode
                }
                self.hasScreenPermission = perm; self.launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
                self.outputDevices = devs; self.selectedOutputDeviceID = defOut; self.outputVolume = vol
                self.outputMuted = om; self.inputMuted = im; self.brightness = br; self.bluetooth = bt
                self.onStatusBarNeedUpdate?()
            }
        }
    }

    private func refreshLight() {
        pollQueue.async { [weak self] in
            guard let self, let snap = self.decode(self.rustCall { cf_get_light_snapshot() }, LightSnapshot.self), snap.ok else { return }
            let perm = SystemHardware.hasScreenCapturePermission()
            DispatchQueue.main.async {
                let prev = self.recorder
                let merged = RecorderSnapshot(phase: snap.recorder.phase, mode: snap.recorder.mode, output_path: snap.recorder.output_path, pid: snap.recorder.pid, elapsed_secs: snap.recorder.elapsed_secs, started_epoch: snap.recorder.started_epoch, with_mic: snap.recorder.with_mic, show_clicks: snap.recorder.show_clicks, region: snap.recorder.region, last_error: snap.recorder.last_error, last_finished_path: snap.recorder.last_finished_path, external_capture_count: prev.external_capture_count)
                self.applyCommon(merged, snap.keep_awake, snap.config, snap.history)
                self.hasScreenPermission = perm
                if prev != merged { self.onStatusBarNeedUpdate?() }
            }
        }
    }

    private func applyCommon(_ rec: RecorderSnapshot, _ keep: Bool, _ cfg: ConfigSnapshot, _ hist: [HistoryItem]) {
        if keepAwake != keep { keepAwake = keep }
        if config != cfg { config = cfg }
        if history != hist { history = hist }
        guard !isNativeSystemAudioRecording else { return }
        let wasRec = recorder.isRecording
        if recorder != rec { recorder = rec }
        if rec.isRecording, let region = rec.region { if !wasRec { recordingBorder.show(rect: region) } } else { recordingBorder.hide() }
    }

    func showToast(_ text: String, kind: ToastKind = .info, duration: TimeInterval = 3.0, hud: Bool = false) {
        toastWork?.cancel(); toast = ToastMessage(text: text, kind: kind)
        if hud { onGlobalFeedback?(text, kind) }
        let w = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: w)
    }

    private func flashBadge(_ text: String) {
        badgeWork?.cancel(); transientStatusBarText = text; onStatusBarNeedUpdate?()
        let w = DispatchWorkItem { [weak self] in self?.transientStatusBarText = nil; self?.onStatusBarNeedUpdate?() }
        badgeWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: w)
    }

    private func ensurePerm(_ action: String) -> Bool {
        let ok = SystemHardware.hasScreenCapturePermission(); hasScreenPermission = ok
        if !ok {
            _ = SystemHardware.requestScreenCapturePermission()
            showToast("「\(action)」需要重勾录屏权限：请去系统设置里删掉旧 ControlForge 后重开", kind: .warning, duration: 5, hud: true)
            onPermissionBlocked?()
        }
        return ok
    }

    // MARK: - 极速截屏、识字、口播批注

    func takeScreenshot(mode: Int32, dismissPanel: @escaping () -> Void) {
        guard !isScreenshotRunning else { onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning); return }
        guard ensurePerm("极速截屏") else { return }
        dismissPanel(); isScreenshotRunning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            let ctx0 = CaptureContextCollector.captureCurrentContext()
            self.shotQueue.async {
                let res = self.decode(self.rustCall { cf_take_screenshot(mode) }, GenericActionResponse.self)
                let ctx1 = CaptureContextCollector.captureCurrentContext()
                let ctx = (ctx1.appName != nil || ctx1.windowTitle != nil) ? ctx1 : ctx0
                DispatchQueue.main.async {
                    self.isScreenshotRunning = false; defer { self.refreshAll() }
                    guard let res else { self.showToast("截屏响应解析失败", kind: .error, hud: true); return }
                    if !res.ok { self.showToast(res.message, kind: .error, duration: 4.5, hud: true); return }
                    guard res.cancelled != true, let path = res.path else { return }
                    let copied = res.auto_copy == true && SystemHardware.copyImageFileToPasteboard(path: path)
                    self.flashBadge(copied ? "✓ 已复制" : "✓ 已保存")
                    self.onQuickCaptureBar?(path)
                    if self.config.auto_analyze_capture {
                        self.scheduleAnalysis(path: path, kind: "screenshot", mode: res.mode ?? "region", date: Date(), ctx: ctx, note: nil)
                    }
                }
            }
        }
    }

    func takeOCRScreenshot(dismissPanel: @escaping () -> Void) {
        guard !isScreenshotRunning, ensurePerm("框选秒识字") else { return }
        dismissPanel(); isScreenshotRunning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            self.shotQueue.async {
                let res = self.decode(self.rustCall { cf_take_temp_region_screenshot() }, GenericActionResponse.self)
                DispatchQueue.main.async {
                    self.isScreenshotRunning = false
                    guard let res, res.ok, res.cancelled != true, let temp = res.path else { return }
                    self.ocrExistingImage(path: temp, deleteAfter: true)
                }
            }
        }
    }

    func ocrExistingImage(path: String, deleteAfter: Bool = false) {
        let target = resolveCurrentPath(path)
        OfflineOCR.recognizeText(fromImageAt: target) { [weak self] result in
            if deleteAfter { try? FileManager.default.removeItem(atPath: target) }
            guard let self else { return }
            switch result {
            case .success(let text) where !text.isEmpty:
                SystemHardware.copyTextToPasteboard(text)
                let count = text.replacingOccurrences(of: "\n", with: "").count
                self.flashBadge("✓ 已识字")
                self.showToast("已离线提取 \(count) 字并复制：\(text.replacingOccurrences(of: "\n", with: " ").prefix(18))…", kind: .success, duration: 3.4, hud: true)
            case .success: self.showToast("选区内未识别到可提取文字", kind: .warning, hud: true)
            case .failure(let err): self.showToast("离线识字失败：\(err.localizedDescription)", kind: .error, hud: true)
            }
        }
    }

    func takeVoiceAnnotatedScreenshot(dismissPanel: @escaping () -> Void) {
        guard !isScreenshotRunning, ensurePerm("口播批注截屏") else { return }
        dismissPanel(); isScreenshotRunning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            let ctx0 = CaptureContextCollector.captureCurrentContext()
            self.shotQueue.async {
                let res = self.decode(self.rustCall { cf_take_temp_region_screenshot() }, GenericActionResponse.self)
                let ctx1 = CaptureContextCollector.captureCurrentContext()
                let ctx = (ctx1.appName != nil || ctx1.windowTitle != nil) ? ctx1 : ctx0
                DispatchQueue.main.async {
                    self.isScreenshotRunning = false
                    guard let res, res.ok, res.cancelled != true, let temp = res.path else { return }
                    self.openVoiceAnnotator(imagePath: temp, deleteAfter: true, ctx: ctx)
                }
            }
        }
    }

    func annotateExistingImage(path: String, dismissPanel: @escaping () -> Void) {
        let target = resolveCurrentPath(path)
        guard FileManager.default.fileExists(atPath: target) else { showToast("原截图文件已不存在", kind: .error, hud: true); return }
        dismissPanel(); openVoiceAnnotator(imagePath: target, deleteAfter: false, ctx: nil)
    }

    private func openVoiceAnnotator(imagePath: String, deleteAfter: Bool, ctx: CaptureContext?) {
        let dir = config.screenshot_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path : config.screenshot_dir
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.voiceAnnotator == nil { self.voiceAnnotator = VoiceAnnotatorController() }
            self.voiceAnnotator?.open(imagePath: imagePath, saveDirectory: dir, deleteSourceAfterClose: deleteAfter) { [weak self] saved, note, pin, basket in
                guard let self else { return }
                if pin { self.pinImage(path: saved) }
                if basket { self.addBasketItem(path: saved, kind: "annotated", note: note, durationSecs: nil) }
                self.flashBadge("✓ 口播成图")
                self.showToast(basket ? "批注图已保存复制并加入素材篮 ✓" : (pin ? "批注图已保存复制并钉屏 ✓" : "批注图已保存并复制 ✓"), kind: .success, duration: 3.2, hud: true)
                self.registerExternal(kind: "screenshot", mode: "voice_annotated", path: saved) { [weak self] in
                    if self?.config.auto_analyze_capture == true {
                        self?.scheduleAnalysis(path: saved, kind: "screenshot", mode: "voice_annotated", date: Date(), ctx: ctx, note: note)
                    }
                }
            }
        }
    }

    // MARK: - 防卡死录屏控制

    func startFullscreenRecording(dismissPanel: @escaping () -> Void) {
        guard !isRecordingTransition, ensurePerm("全屏录屏") else { return }
        let (mic, sys, clicks) = (config.record_microphone, config.record_system_audio, config.show_clicks_in_recording)
        dismissPanel(); isRecordingTransition = true
        if sys { startNativeSysAudio(mode: "fullscreen_sysaudio", region: nil, withMic: mic); return }
        beginTrackedRustRecord(region: nil) { self.rustCall { cf_start_recording_fullscreen(mic, clicks) } }
    }

    func startRegionRecording(dismissPanel: @escaping () -> Void) {
        guard !isRecordingTransition, ensurePerm("选区录屏") else { return }
        let (mic, sys, clicks) = (config.record_microphone, config.record_system_audio, config.show_clicks_in_recording)
        dismissPanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.regionSelector.beginSelection { [weak self] rect in
                guard let self, let rect else { return }
                self.isRecordingTransition = true
                if sys { self.startNativeSysAudio(mode: "region_sysaudio", region: rect, withMic: mic); return }
                self.beginTrackedRustRecord(region: rect) { self.rustCall { cf_start_recording_region(rect.x, rect.y, rect.width, rect.height, mic, clicks) } }
            }
        }
    }

    private func beginTrackedRustRecord(region: ScreenCaptureRect?, startFn: @escaping () -> String?) {
        let tr = RecordingContextTracker(region: region.map { CGRect(x: Int($0.x), y: Int($0.y), width: Int($0.width), height: Int($0.height)) })
        recordingTracker = tr; sampleTick = 0; pollQueue.async { tr.sample() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.recQueue.async {
                let raw = startFn()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isRecordingTransition = false
                    if let res = self.decode(raw, GenericActionResponse.self), !res.ok { self.recordingTracker = nil }
                    self.handleGeneric(raw, okKind: .success, hud: true); self.refreshAll()
                }
            }
        }
    }

    private func startNativeSysAudio(mode: String, region: ScreenCaptureRect?, withMic: Bool) {
        let dir = config.recording_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path : config.recording_dir
        let preset = RecordingQualityPreset.from(config.recording_preset)
        let tr = RecordingContextTracker(region: region.map { CGRect(x: Int($0.x), y: Int($0.y), width: Int($0.width), height: Int($0.height)) })
        recordingTracker = tr; sampleTick = 0; pollQueue.async { tr.sample() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let path = try await self.systemAudioRecorder.start(mode: mode, region: region, outputDir: dir, withMic: withMic, preset: preset)
                    await MainActor.run {
                        self.isRecordingTransition = false; self.isNativeSystemAudioRecording = true
                        if let region { self.recordingBorder.show(rect: region) }
                        self.recorder = RecorderSnapshot(phase: "recording", mode: mode, output_path: path, pid: nil, elapsed_secs: 0, started_epoch: UInt64(Date().timeIntervalSince1970), with_mic: withMic, show_clicks: false, region: region, last_error: nil, last_finished_path: self.recorder.last_finished_path, external_capture_count: self.recorder.external_capture_count)
                        self.showToast("已开始内录（\(preset.label)\(withMic ? " + 麦克风" : "")）", kind: .success, duration: 2.6, hud: true)
                        self.onStatusBarNeedUpdate?()
                    }
                } catch {
                    await MainActor.run {
                        self.isRecordingTransition = false; self.isNativeSystemAudioRecording = false
                        self.recordingTracker = nil; self.recordingBorder.hide()
                        self.showToast("启动系统内录失败：\(error.localizedDescription)", kind: .error, duration: 4.5, hud: true)
                    }
                }
            }
        }
    }

    func stopRecording() {
        guard !isRecordingTransition else { return }
        isRecordingTransition = true; recordingBorder.hide()
        let finalCtx = recordingTracker?.finish(); recordingTracker = nil; sampleTick = 0
        let modeSnap = recorder.mode

        if isNativeSystemAudioRecording {
            recorder = RecorderSnapshot(phase: "stopping", mode: recorder.mode, output_path: recorder.output_path, pid: nil, elapsed_secs: recorder.elapsed_secs, started_epoch: recorder.started_epoch, with_mic: recorder.with_mic, show_clicks: false, region: nil, last_error: nil, last_finished_path: recorder.last_finished_path, external_capture_count: recorder.external_capture_count)
            onStatusBarNeedUpdate?()
            Task {
                let out = await self.systemAudioRecorder.stop()
                await MainActor.run {
                    self.isNativeSystemAudioRecording = false; self.isRecordingTransition = false
                    self.recorder = RecorderSnapshot(phase: "idle", mode: "", output_path: nil, pid: nil, elapsed_secs: 0, started_epoch: nil, with_mic: false, show_clicks: false, region: nil, last_error: out.path == nil ? "内录已停止，但未生成有效文件" : nil, last_finished_path: out.path ?? self.recorder.last_finished_path, external_capture_count: self.recorder.external_capture_count)
                    if let p = out.path {
                        self.flashBadge("✓ 已存盘")
                        self.showToast("内录视频已停止并保存 ✓", kind: .success, duration: 3.4, hud: true)
                        self.registerExternal(kind: "recording", mode: out.mode, path: p, durationSecs: Int64(out.durationSecs)) { [weak self] in
                            if self?.config.auto_analyze_capture == true { self?.scheduleAnalysis(path: p, kind: "recording", mode: out.mode, date: Date(), ctx: finalCtx, note: nil) }
                        }
                    } else { self.showToast("内录时间过短，未生成文件", kind: .warning, hud: true); self.refreshAll() }
                    self.onStatusBarNeedUpdate?()
                }
            }
            return
        }

        recQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.rustCall { cf_stop_recording() }
            DispatchQueue.main.async {
                self.isRecordingTransition = false
                if let res = self.decode(raw, GenericActionResponse.self) {
                    if res.ok {
                        self.flashBadge("✓ 已存盘")
                        self.showToast(res.message, kind: res.forced_kill == true ? .warning : .success, duration: 3.6, hud: true)
                        if let p = res.path, self.config.auto_analyze_capture {
                            self.scheduleAnalysis(path: p, kind: "recording", mode: modeSnap.isEmpty ? "fullscreen" : modeSnap, date: Date(), ctx: finalCtx, note: nil)
                        }
                    } else { self.showToast(res.message, kind: .error, duration: 4, hud: true) }
                }
                self.refreshAll()
            }
        }
    }

    func emergencyResetRecording() {
        recordingBorder.hide(); recordingTracker = nil; sampleTick = 0
        if isNativeSystemAudioRecording { systemAudioRecorder.forceAbort(); isNativeSystemAudioRecording = false }
        isScreenshotRunning = false; isRecordingTransition = true
        recQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.rustCall { cf_emergency_reset_recording() }
            DispatchQueue.main.async {
                self.isRecordingTransition = false; self.handleGeneric(raw, okKind: .warning, hud: true)
                self.flashBadge("✓ 已复位"); self.refreshAll()
            }
        }
    }

    // MARK: - 系统硬件与配置管理

    func toggleKeepAwake() { let t = !keepAwake; ctrlQueue.async { [weak self] in let r = self?.rustCall { cf_set_keep_awake(t) }; DispatchQueue.main.async { self?.handleGeneric(r, okKind: .info, hud: false); self?.refreshAll() } } }
    func toggleWifi() { let t = !wifi.powered_on; ctrlQueue.async { [weak self] in let r = self?.rustCall { cf_set_wifi_enabled(t) }; DispatchQueue.main.async { self?.handleGeneric(r, okKind: .info, hud: false); self?.refreshAll() } } }
    func toggleDarkMode() { let t = !darkMode; ctrlQueue.async { [weak self] in let r = self?.rustCall { cf_set_dark_mode(t) }; DispatchQueue.main.async { self?.handleGeneric(r, okKind: .info, hud: false); self?.refreshAll() } } }
    func toggleBluetooth() {
        guard bluetooth.available else { SystemHardware.openBluetoothSettings(); return }
        let t = !bluetooth.poweredOn; _ = SystemHardware.setBluetoothPowered(t)
        bluetooth = BluetoothHardwareState(available: true, poweredOn: t); showToast(t ? "蓝牙已开启" : "蓝牙已关闭")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.bluetooth = SystemHardware.getBluetoothState() }
    }
    func selectOutputDevice(_ id: AudioDeviceID) {
        if SystemHardware.setDefaultOutputDevice(id) {
            selectedOutputDeviceID = id; outputVolume = SystemHardware.getOutputVolume(); outputMuted = SystemHardware.isOutputMuted()
            if let d = outputDevices.first(where: { $0.id == id }) { showToast("已切换输出：\(d.name)") }
        }
    }
    func setVolume(_ v: Float) { outputVolume = v; SystemHardware.setOutputVolume(v); if v > 0.01 && outputMuted { outputMuted = false } }
    func toggleOutputMute() { outputMuted.toggle(); SystemHardware.setOutputMuted(outputMuted) }
    func toggleInputMute() {
        let next = !inputMuted
        if SystemHardware.setInputMuted(next) { inputMuted = next; showToast(next ? "系统麦克风已静音" : "系统麦克风已取消静音") }
        else { showToast("当前输入设备不支持静音切换", kind: .warning) }
    }
    func setBrightness(_ v: Float) { brightness = v; _ = SystemHardware.setMainDisplayBrightness(v) }
    func setLaunchAtLogin(_ on: Bool) {
        switch SystemHardware.setLaunchAtLogin(on) {
        case .success(let active): launchAtLogin = active; showToast(active ? "已开启开机自启" : "已关闭开机自启")
        case .failure(let err): launchAtLogin = SystemHardware.isLaunchAtLoginEnabled(); showToast("开机自启失败：\(err.localizedDescription)", kind: .warning)
        }
    }

    func updateConfig(_ mutate: (inout ConfigSnapshot) -> Void) {
        var next = config; mutate(&next); config = next
        guard let data = try? JSONEncoder().encode(next), let json = String(data: data, encoding: .utf8) else { return }
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            let raw = json.withCString { ptr in self.rustCall { cf_update_config(ptr) } }
            DispatchQueue.main.async {
                if let res = self.decode(raw, GenericActionResponse.self), !res.ok { self.showToast(res.message, kind: .error) }
                self.refreshAll()
            }
        }
    }

    func clearHistory() { ctrlQueue.async { [weak self] in let r = self?.rustCall { cf_clear_history() }; DispatchQueue.main.async { self?.handleGeneric(r, okKind: .info, hud: false); self?.refreshAll() } } }

    func deleteHistoryItem(path: String, deleteFile: Bool) {
        let target = resolveCurrentPath(path)
        videoBasket.removeAll { $0.sourcePath == target || $0.sourcePath == path }
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            let raw = target.withCString { p in self.rustCall { cf_remove_history_item(p, deleteFile) } }
            DispatchQueue.main.async { self.handleGeneric(raw, okKind: .info, hud: deleteFile); self.refreshAll() }
        }
    }

    func copyHistoryImage(_ item: HistoryItem) {
        let target = resolveCurrentPath(item.path)
        if SystemHardware.copyImageFileToPasteboard(path: target) { flashBadge("✓ 已复制"); showToast("已复制到剪贴板", kind: .success, hud: true) }
        else { showToast("文件不存在或无法读取", kind: .error, hud: true) }
    }

    private func registerExternal(kind: String, mode: String, path: String, durationSecs: Int64 = -1, completion: (() -> Void)? = nil) {
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            _ = kind.withCString { k in mode.withCString { m in path.withCString { p in self.rustCall { cf_register_capture_record(k, m, p, durationSecs) } } } }
            DispatchQueue.main.async { self.refreshAll(); completion?() }
        }
    }

    // MARK: - 离线分析、批量整理、贴图与 AI 素材篮（导出由 Rust 核心统一完成）

    func reanalyzeHistoryItem(_ item: HistoryItem) {
        let target = resolveCurrentPath(item.path)
        guard FileManager.default.fileExists(atPath: target) else { showToast("原文件已不存在", kind: .error); return }
        scheduleAnalysis(path: target, kind: item.kind, mode: item.mode, date: Date(timeIntervalSince1970: TimeInterval(item.created_at_epoch)), ctx: nil, note: nil, toastResult: true)
    }

    func openBatchOrganizer() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.batchOrganizer == nil { self.batchOrganizer = BatchOrganizerController() }
            let dir = self.config.screenshot_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path : self.config.screenshot_dir
            self.batchOrganizer?.show(
                initialDirectory: dir, namingStyle: CaptureNamingStyle.from(self.config.naming_style),
                onBatchApplied: { [weak self] pairs, meta in self?.syncBatch(pairs, meta, undo: false) },
                onBatchUndone: { [weak self] pairs in self?.syncBatch(pairs, [:], undo: true) },
                onClose: { [weak self] in self?.batchOrganizer = nil }
            )
        }
    }

    private func syncBatch(_ pairs: [BatchRenamePair], _ meta: [String: CaptureAnalysisResult], undo: Bool) {
        for p in pairs {
            let (from, to) = undo ? (p.newPath, p.oldPath) : (p.oldPath, p.newPath)
            recordPathRename(from: from, to: to)
            if let i = videoBasket.firstIndex(where: { $0.sourcePath == from }) {
                videoBasket[i].sourcePath = to
                if let res = meta[p.oldPath] { applyMeta(res, at: i) }
            }
        }
        analyzeQueue.async { [weak self] in
            for p in pairs {
                let (from, to) = undo ? (p.newPath, p.oldPath) : (p.oldPath, p.newPath)
                self?.updateRustMeta(oldPath: from, newPath: to, res: meta[p.oldPath])
            }
            DispatchQueue.main.async { self?.refreshAll() }
        }
    }

    private func scheduleAnalysis(path: String, kind: String, mode: String, date: Date, ctx: CaptureContext?, note: String?, toastResult: Bool = false) {
        guard !analyzingPaths.contains(path) else { return }
        analyzingPaths.insert(path)
        let (shouldRename, style) = (config.rename_analyzed_files, CaptureNamingStyle.from(config.naming_style))
        analyzeQueue.async { [weak self] in
            guard let self else { return }
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { DispatchQueue.main.async { self.analyzingPaths.remove(path) }; return }
            let res = CaptureAnalyzer.analyzeFile(at: url, kindHint: kind, modeHint: mode, capturedDate: date, context: ctx, spokenNote: note, style: style)
            var finalURL = url
            if shouldRename && res.shouldRename, let moved = CaptureFileOperations.safeRenameFile(at: url, toFileName: res.suggestedFileName) {
                finalURL = moved
                self.recordPathRename(from: path, to: moved.path)
            }
            CaptureFileOperations.writeSpotlightComment(for: finalURL, result: res)
            self.updateRustMeta(oldPath: path, newPath: finalURL.path != path ? finalURL.path : nil, res: res)
            DispatchQueue.main.async {
                self.analyzingPaths.remove(path)
                if let i = self.videoBasket.firstIndex(where: { $0.sourcePath == path }) { self.videoBasket[i].sourcePath = finalURL.path; self.applyMeta(res, at: i) }
                self.refreshAll()
                if toastResult { self.showToast("已离线识别为「\(res.category)」：\(res.displayTitle.isEmpty ? finalURL.lastPathComponent : res.displayTitle)", kind: .success) }
            }
        }
    }

    private func applyMeta(_ r: CaptureAnalysisResult, at i: Int) {
        guard i < videoBasket.count else { return }
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd HH:mm"
        videoBasket[i].displayTitle = r.displayTitle.isEmpty ? nil : r.displayTitle
        videoBasket[i].category = r.category.isEmpty ? nil : r.category
        videoBasket[i].contentDate = r.contentDate; videoBasket[i].capturedAt = df.string(from: r.capturedDate)
        videoBasket[i].appName = r.appName; videoBasket[i].summary = r.summary.isEmpty ? nil : r.summary
    }

    private func optC<R>(_ s: String?, _ f: (UnsafePointer<CChar>?) -> R) -> R { s.map { $0.withCString(f) } ?? f(nil) }

    private func updateRustMeta(oldPath: String, newPath: String?, res: CaptureAnalysisResult?) {
        _ = optC(oldPath) { op in optC(newPath) { np in optC(res?.displayTitle.isEmpty == false ? res?.displayTitle : nil) { dt in
            optC(res?.contentDate) { cd in optC(res?.category.isEmpty == false ? res?.category : nil) { cat in
                optC(res?.appName) { app in optC(res?.summary.isEmpty == false ? res?.summary : nil) { sum in
                    self.rustCall { cf_update_capture_metadata(op, np, dt, cd, cat, app, sum) }
                } }
            } }
        } } }
    }

    func pinImage(path: String) {
        let target = resolveCurrentPath(path)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.pinManager == nil { self.pinManager = PinnedImageManager() }
            if self.pinManager?.pinImage(at: target, resolvePath: { [weak self] p in self?.resolveCurrentPath(p) ?? p }, onFeedback: { [weak self] m, k in self?.showToast(m, kind: k, hud: true) }) == true {
                self.pinnedCount = self.pinManager?.activeCount ?? 0
                self.showToast("已置顶钉屏（滚轮缩放，右键识字，双击关闭）", kind: .info, duration: 2.8, hud: true)
            } else { self.showToast("无法钉屏：图片文件不存在", kind: .error, hud: true) }
        }
    }

    func closeAllPins() { Task { @MainActor [weak self] in self?.pinManager?.closeAll(); self?.pinnedCount = 0; self?.showToast("已关闭全部贴图") } }

    func isInBasket(path: String) -> Bool { videoBasket.contains { $0.sourcePath == path } }
    func toggleBasketItem(from item: HistoryItem) {
        if let idx = videoBasket.firstIndex(where: { $0.sourcePath == item.path }) { videoBasket.remove(at: idx); showToast("已从素材篮移除"); return }
        let kind = item.kind == "recording" ? "recording" : (item.mode == "voice_annotated" ? "annotated" : "screenshot")
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd HH:mm"
        addBasketItem(path: item.path, kind: kind, note: "", durationSecs: item.duration_secs, displayTitle: item.display_title, category: item.category, contentDate: item.content_date, capturedAt: df.string(from: Date(timeIntervalSince1970: TimeInterval(item.created_at_epoch))), appName: item.app_name, summary: item.summary)
        showToast("已加入 AI Agent 素材篮（共 \(videoBasket.count) 项）", kind: .success)
    }

    func addBasketItem(path: String, kind: String, note: String, durationSecs: UInt64?, displayTitle: String? = nil, category: String? = nil, contentDate: String? = nil, capturedAt: String? = nil, appName: String? = nil, summary: String? = nil) {
        let target = resolveCurrentPath(path)
        if let i = videoBasket.firstIndex(where: { $0.sourcePath == target || $0.sourcePath == path }) {
            videoBasket[i].sourcePath = target
            if !note.isEmpty { videoBasket[i].note = note }
            if let v = displayTitle { videoBasket[i].displayTitle = v }; if let v = category { videoBasket[i].category = v }
            if let v = contentDate { videoBasket[i].contentDate = v }; if let v = capturedAt { videoBasket[i].capturedAt = v }
            if let v = appName { videoBasket[i].appName = v }; if let v = summary { videoBasket[i].summary = v }
            return
        }
        videoBasket.append(VideoBasketItem(id: UUID().uuidString, sourcePath: target, kind: kind, note: note, durationSecs: durationSecs, displayTitle: displayTitle, category: category, contentDate: contentDate, capturedAt: capturedAt, appName: appName, summary: summary))
    }

    func removeBasketItem(id: String) { videoBasket.removeAll { $0.id == id } }
    func moveBasketItem(id: String, offset: Int) {
        guard let i = videoBasket.firstIndex(where: { $0.id == id }), (0..<videoBasket.count).contains(i + offset) else { return }
        videoBasket.insert(videoBasket.remove(at: i), at: i + offset)
    }
    func updateBasketNote(id: String, note: String) { if let i = videoBasket.firstIndex(where: { $0.id == id }) { videoBasket[i].note = note } }
    func clearBasket() { videoBasket.removeAll(); showToast("已清空 AI Agent 素材篮") }

    func exportVideoBasket(openFolder: Bool = false) {
        let items = videoBasket
        guard !items.isEmpty else { showToast("素材篮还是空的", kind: .warning); return }
        let baseDir = config.recording_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path : config.recording_dir
        let payload: [String: Any] = [
            "base_dir": baseDir,
            "items": items.map { it -> [String: Any] in
                var d: [String: Any] = ["source_path": it.sourcePath, "kind": it.kind, "note": it.note]
                if let v = it.durationSecs { d["duration_secs"] = v }
                if let v = it.displayTitle { d["display_title"] = v }; if let v = it.category { d["category"] = v }
                if let v = it.contentDate { d["content_date"] = v }; if let v = it.capturedAt { d["captured_at"] = v }
                if let v = it.appName { d["app_name"] = v }; if let v = it.summary { d["summary"] = v }
                return d
            },
        ]
        ctrlQueue.async { [weak self] in
            guard let self, let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return }
            let raw = json.withCString { ptr in self.rustCall { cf_export_basket_json(ptr) } }
            DispatchQueue.main.async {
                guard let raw, let d = raw.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                    self.showToast("导出素材包失败", kind: .error, hud: true); return
                }
                guard obj["ok"] as? Bool == true, let prompt = obj["prompt_text"] as? String, let dir = obj["bundle_dir"] as? String else {
                    self.showToast(obj["message"] as? String ?? "导出素材包失败", kind: .error, hud: true); return
                }
                SystemHardware.copyTextToPasteboard(prompt)
                self.flashBadge("✓ 素材已复制")
                self.showToast("已打包 \(obj["item_count"] as? Int ?? items.count) 项素材并复制指令，直接粘贴给任意 AI Agent ✓", kind: .success, duration: 4.2, hud: true)
                if openFolder { SystemHardware.openFolder(path: dir) }
            }
        }
    }

    private func handleGeneric(_ raw: String?, okKind: ToastKind, hud: Bool) {
        guard let res = decode(raw, GenericActionResponse.self) else { return }
        showToast(res.message, kind: res.ok ? okKind : .error, duration: res.ok ? 2.8 : 4.5, hud: hud)
    }

    static func formatDuration(_ secs: UInt64) -> String {
        let (h, m, s) = (secs / 3600, (secs % 3600) / 60, secs % 60)
        return h > 0 ? String(format: "%02d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
