import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import SwiftUI

struct RecorderSnapshot: Codable, Equatable {
    let phase: String; let mode: String; let output_path: String?; let pid: UInt32?
    let elapsed_secs: UInt64; let started_epoch: UInt64?; let with_mic: Bool; let show_clicks: Bool
    let region: ScreenCaptureRect?; let last_error: String?; let last_finished_path: String?; let external_capture_count: Int
    var isRecording: Bool { phase == "recording" }
    var isStopping: Bool { phase == "stopping" }
    static let idle = RecorderSnapshot(phase: "idle", mode: "", output_path: nil, pid: nil, elapsed_secs: 0, started_epoch: nil, with_mic: false, show_clicks: false, region: nil, last_error: nil, last_finished_path: nil, external_capture_count: 0)
}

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
    let ocr_text: String?; let amount_cents: Int64?; let invoice_no: String?; let sensitive_count: UInt32?
    let storyboard_path: String?; let keyframe_timeline: String?
    var fileName: String { URL(fileURLWithPath: path).lastPathComponent }
    var searchableText: String {
        [fileName, display_title, category, app_name, content_date, summary, ocr_text, invoice_no]
            .compactMap { $0 }.joined(separator: " ").lowercased()
    }
}

struct VideoBasketItem: Identifiable, Codable, Equatable {
    let id: String; var sourcePath: String; let kind: String; var note: String; let durationSecs: UInt64?
    var displayTitle: String? = nil; var category: String? = nil; var contentDate: String? = nil
    var capturedAt: String? = nil; var appName: String? = nil; var summary: String? = nil
    var ocrText: String? = nil; var redactedPath: String? = nil; var storyboardPath: String? = nil; var keyframeTimeline: String? = nil
    var fileName: String { URL(fileURLWithPath: sourcePath).lastPathComponent }

    enum CodingKeys: String, CodingKey {
        case id
        case sourcePath = "source_path"
        case kind
        case note
        case durationSecs = "duration_secs"
        case displayTitle = "display_title"
        case category
        case contentDate = "content_date"
        case capturedAt = "captured_at"
        case appName = "app_name"
        case summary
        case ocrText = "ocr_text"
        case redactedPath = "redacted_path"
        case storyboardPath = "storyboard_path"
        case keyframeTimeline = "keyframe_timeline"
    }

    init(
        id: String, sourcePath: String, kind: String, note: String, durationSecs: UInt64?,
        displayTitle: String? = nil, category: String? = nil, contentDate: String? = nil,
        capturedAt: String? = nil, appName: String? = nil, summary: String? = nil,
        ocrText: String? = nil, redactedPath: String? = nil, storyboardPath: String? = nil, keyframeTimeline: String? = nil
    ) {
        self.id = id; self.sourcePath = sourcePath; self.kind = kind; self.note = note; self.durationSecs = durationSecs
        self.displayTitle = displayTitle; self.category = category; self.contentDate = contentDate
        self.capturedAt = capturedAt; self.appName = appName; self.summary = summary
        self.ocrText = ocrText; self.redactedPath = redactedPath; self.storyboardPath = storyboardPath; self.keyframeTimeline = keyframeTimeline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        sourcePath = try c.decode(String.self, forKey: .sourcePath)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "screenshot"
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        durationSecs = try c.decodeIfPresent(UInt64.self, forKey: .durationSecs)
        displayTitle = try c.decodeIfPresent(String.self, forKey: .displayTitle)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        contentDate = try c.decodeIfPresent(String.self, forKey: .contentDate)
        capturedAt = try c.decodeIfPresent(String.self, forKey: .capturedAt)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        ocrText = try c.decodeIfPresent(String.self, forKey: .ocrText)
        redactedPath = try c.decodeIfPresent(String.self, forKey: .redactedPath)
        storyboardPath = try c.decodeIfPresent(String.self, forKey: .storyboardPath)
        keyframeTimeline = try c.decodeIfPresent(String.self, forKey: .keyframeTimeline)
    }
}

private struct BasketResponse: Decodable {
    let ok: Bool
    let count: Int?
    let items: [VideoBasketItem]?
}

private struct SearchHistoryResponse: Decodable {
    let ok: Bool
    let total_indexed: Int?
    let matched_count: Int?
    let invoice_count: Int?
    let total_amount_cents: Int64?
    let duplicate_invoice_count: Int?
    let items: [HistoryItem]?
}

struct LightSnapshot: Codable { let ok: Bool; let recorder: RecorderSnapshot; let keep_awake: Bool; let config: ConfigSnapshot; let history: [HistoryItem] }
struct GenericActionResponse: Codable { let ok: Bool; let message: String; let cancelled: Bool?; let path: String?; let mode: String?; let auto_copy: Bool?; let forced_kill: Bool?; let duration_secs: UInt64? }
enum ToastKind { case info, success, warning, error }
struct ToastMessage: Equatable { let text: String; let kind: ToastKind }

final class ControlCenterStore: ObservableObject {
    @Published var recorder = RecorderSnapshot.idle
    @Published var keepAwake = false
    @Published var config = ConfigSnapshot()
    @Published var history: [HistoryItem] = []

    @Published var hasScreenPermission = SystemHardware.hasScreenCapturePermission()
    @Published var launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
    @Published var inputMuted = false

    @Published var isScreenshotRunning = false
    @Published var isRecordingTransition = false
    @Published var isNativeSystemAudioRecording = false
    @Published var isRecordingPaused = false
    @Published var showKeystrokesInRecording: Bool = UserDefaults.standard.bool(forKey: "ControlForge.ShowKeystrokesInRecording") {
        didSet { UserDefaults.standard.set(showKeystrokesInRecording, forKey: "ControlForge.ShowKeystrokesInRecording") }
    }
    @Published var isReplayBufferActive = false
    @Published var isReplaySaving = false
    @Published var toast: ToastMessage?
    @Published var transientStatusBarText: String?
    @Published var videoBasket: [VideoBasketItem] = []
    @Published var pinnedCount = 0
    @Published var analyzingPaths: Set<String> = []
    @Published var searchResults: [HistoryItem] = []
    @Published var isSearchingMemory = false
    @Published var totalIndexedCount = 0
    @Published var matchedCount = 0
    @Published var matchedInvoiceCount = 0
    @Published var matchedTotalAmountCents: Int64 = 0
    @Published var matchedDuplicateInvoiceCount = 0
    @Published var basketSafeRedact = false

    var onStatusBarNeedUpdate: (() -> Void)?
    var onGlobalFeedback: ((String, ToastKind) -> Void)?
    var onPermissionBlocked: (() -> Void)?
    var onQuickCaptureBar: ((String) -> Void)?
    var onQuickCaptureBarUpdate: ((String, [SensitiveBox], [DetectedQRCode]) -> Void)?
    var onQuickVideoBar: ((String, UInt64) -> Void)?
    var onVideoPathRenamed: ((String, String) -> Void)?

    private let pollQueue = DispatchQueue(label: "com.controlforge.poll", qos: .utility)
    private let shotQueue = DispatchQueue(label: "com.controlforge.screenshot", qos: .userInitiated)
    private let recQueue = DispatchQueue(label: "com.controlforge.record", qos: .userInitiated)
    private let ctrlQueue = DispatchQueue(label: "com.controlforge.control", qos: .userInitiated)
    private let analyzeQueue = DispatchQueue(label: "com.controlforge.analysis", qos: .utility)

    private let regionSelector = RegionSelectionController()
    private let frozenCapture = FrozenCaptureOverlayController()
    private let recordingBorder = RecordingBorderOverlay()
    private let systemAudioRecorder = NativeSystemAudioRecorder()
    private let replayBuffer = ReplayBufferController()
    private var pinManager: PinnedImageManager?
    private var voiceAnnotator: VoiceAnnotatorController?
    private var batchOrganizer: BatchOrganizerController?
    private var videoStudio: VideoStudioController?
    private var recordingTracker: RecordingContextTracker?
    private var pollTimer: Timer?
    private var isPanelVisible = false
    private var toastWork: DispatchWorkItem?
    private var badgeWork: DispatchWorkItem?
    private var pollTick = 0
    private var sampleTick = 0
    private var searchToken: UInt64 = 0
    private let pathLock = NSLock()
    private var renamedPathMap: [String: String] = [:]
    private var analysisCache: [String: CaptureAnalysisResult] = [:]
    private var analysisCacheOrder: [String] = []
    private var redactedPathCache: [String: String] = [:]
    private var redactedCacheOrder: [String] = []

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

    private func cacheAnalysis(_ res: CaptureAnalysisResult, forPaths paths: [String]) {
        pathLock.lock()
        defer { pathLock.unlock() }
        for p in paths where !p.isEmpty {
            if analysisCache[p] == nil { analysisCacheOrder.append(p) }
            analysisCache[p] = res
            while analysisCacheOrder.count > 80 {
                let oldest = analysisCacheOrder.removeFirst()
                analysisCache.removeValue(forKey: oldest)
            }
        }
    }

    private func cachedAnalysis(for path: String) -> CaptureAnalysisResult? {
        let resolved = resolveCurrentPath(path)
        pathLock.lock()
        defer { pathLock.unlock() }
        return analysisCache[resolved] ?? analysisCache[path]
    }

    private func cacheRedactedPath(_ redacted: String, forPaths paths: [String]) {
        pathLock.lock()
        defer { pathLock.unlock() }
        for p in paths where !p.isEmpty {
            if redactedPathCache[p] == nil { redactedCacheOrder.append(p) }
            redactedPathCache[p] = redacted
            while redactedCacheOrder.count > 80 {
                let oldest = redactedCacheOrder.removeFirst()
                redactedPathCache.removeValue(forKey: oldest)
            }
        }
    }

    private func cachedRedactedPath(for path: String) -> String? {
        let resolved = resolveCurrentPath(path)
        pathLock.lock()
        defer { pathLock.unlock() }
        if let r = redactedPathCache[resolved] ?? redactedPathCache[path], FileManager.default.fileExists(atPath: r) {
            return r
        }
        return nil
    }

    func revealFile(path: String) {
        SystemHardware.revealInFinder(path: resolveCurrentPath(path))
    }

    func setPanelVisible(_ visible: Bool) {
        isPanelVisible = visible
        syncTimerState()
    }

    private func syncTimerState() {
        let shouldPoll = isPanelVisible || isNativeSystemAudioRecording || recorder.isRecording || recorder.isStopping
        if shouldPoll {
            guard pollTimer == nil else { return }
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
        } else {
            pollTimer?.invalidate()
            pollTimer = nil
            pollTick = 0
            sampleTick = 0
        }
    }

    init() {
        cf_init()
        loadPersistedBasket()
        replayBuffer.onAutoStoppedBySystem = { [weak self] reason in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.isReplayBufferActive {
                    self.isReplayBufferActive = false
                    self.isReplaySaving = false
                    self.onStatusBarNeedUpdate?()
                    self.showToast("因\(reason)，已自动停止 20 秒回放缓冲", kind: .info, duration: 3.6, hud: true)
                }
            }
        }
        systemAudioRecorder.onUnexpectedStop = { [weak self] msg in
            guard let self else { return }
            self.isNativeSystemAudioRecording = false; self.isRecordingPaused = false; self.recordingBorder.hide()
            self.recorder = RecorderSnapshot(phase: "error", mode: "", output_path: nil, pid: nil, elapsed_secs: 0, started_epoch: nil, with_mic: false, show_clicks: false, region: nil, last_error: msg, last_finished_path: self.recorder.last_finished_path, external_capture_count: self.recorder.external_capture_count)
            self.syncTimerState()
            self.showToast(msg, kind: .error, duration: 4.5, hud: true); self.onStatusBarNeedUpdate?()
        }
        refreshAll()
    }

    deinit {
        pollTimer?.invalidate(); recordingBorder.hide(); systemAudioRecorder.forceAbort()
        let rb = replayBuffer; Task { await rb.stop() }
        cf_shutdown()
    }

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
        let next = RecorderSnapshot(phase: "recording", mode: systemAudioRecorder.currentMode, output_path: recorder.output_path, pid: nil, elapsed_secs: systemAudioRecorder.elapsedSecs, started_epoch: recorder.started_epoch, with_mic: systemAudioRecorder.currentWithMic, show_clicks: config.show_clicks_in_recording, region: systemAudioRecorder.currentRegion, last_error: nil, last_finished_path: recorder.last_finished_path, external_capture_count: recorder.external_capture_count)
        if recorder != next { recorder = next; onStatusBarNeedUpdate?() }
    }

    func refreshAll() {
        pollQueue.async { [weak self] in
            guard let self else { return }
            let snap = self.decode(self.rustCall { cf_get_light_snapshot() }, LightSnapshot.self)
            let im = SystemHardware.isInputMuted()
            let perm = SystemHardware.hasScreenCapturePermission()
            DispatchQueue.main.async {
                if let snap, snap.ok {
                    self.applyCommon(snap.recorder, snap.keep_awake, snap.config, snap.history)
                }
                self.hasScreenPermission = perm
                self.launchAtLogin = SystemHardware.isLaunchAtLoginEnabled()
                self.inputMuted = im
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
        let changed = recorder != rec
        if changed { recorder = rec; syncTimerState() }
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

    // MARK: - 极速截屏、万能冻结框选、识字、口播批注

    func takeScreenshot(mode: Int32, dismissPanel: @escaping () -> Void) {
        if mode == 0 {
            startFrozenCapture(dismissPanel: dismissPanel)
            return
        }
        guard !isScreenshotRunning else { onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning); return }
        guard ensurePerm("极速截屏") else { return }
        dismissPanel(); isScreenshotRunning = true

        if mode == 1 {
            let dir = screenshotDirPath()
            let shouldCopy = config.auto_copy_screenshot
            let shouldAutoAnalyze = config.auto_analyze_capture
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self else { return }
                let screen = DisplayCoordinateMapper.screenContainingMouse()
                let targetDisplayID = DisplayCoordinateMapper.displayID(for: screen) ?? CGMainDisplayID()
                let screenCGFrame = DisplayCoordinateMapper.cgRect(fromAppKitRect: screen.frame)
                let ctx0 = CaptureContextCollector.captureCurrentContext(region: screenCGFrame)
                self.shotQueue.async {
                    let captured = CGDisplayCreateImage(targetDisplayID)
                        ?? (targetDisplayID != CGMainDisplayID() ? CGDisplayCreateImage(CGMainDisplayID()) : nil)
                    guard let cgImage = captured else {
                        DispatchQueue.main.async {
                            self.isScreenshotRunning = false
                            self.showToast("全屏截屏失败：无法读取显示器图像", kind: .error, duration: 4.5, hud: true)
                            self.refreshAll()
                        }
                        return
                    }
                    let outURL = Self.makeStandardScreenshotURL(in: dir)
                    guard Self.writeCGImagePNG(cgImage, to: outURL) else {
                        DispatchQueue.main.async {
                            self.isScreenshotRunning = false
                            self.showToast("全屏截屏写盘失败", kind: .error, duration: 4.5, hud: true)
                            self.refreshAll()
                        }
                        return
                    }
                    let path = outURL.path
                    let copied = shouldCopy && SystemHardware.copyImageFileToPasteboard(path: path)
                    let ctx1 = CaptureContextCollector.captureCurrentContext(region: screenCGFrame)
                    let ctx = (ctx1.appName != nil || ctx1.windowTitle != nil) ? ctx1 : ctx0
                    DispatchQueue.main.async {
                        self.isScreenshotRunning = false
                        self.flashBadge(copied ? "✓ 已复制" : "✓ 已保存")
                        self.onQuickCaptureBar?(path)
                        self.registerExternal(kind: "screenshot", mode: "fullscreen", path: path) { [weak self] in
                            if shouldAutoAnalyze {
                                self?.scheduleAnalysis(path: path, kind: "screenshot", mode: "fullscreen", date: Date(), ctx: ctx, note: nil)
                            }
                        }
                    }
                }
            }
            return
        }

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

    func startFrozenCapture(dismissPanel: @escaping () -> Void) {
        guard !isScreenshotRunning else { onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning); return }
        guard ensurePerm("万能冻结框选") else { return }
        dismissPanel(); isScreenshotRunning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            self.frozenCapture.beginCapture(
                onColorPicked: { [weak self] hex in
                    guard let self else { return }
                    self.isScreenshotRunning = false
                    self.flashBadge("✓ \(hex)")
                    self.showToast("已复制色值 \(hex) ✓", kind: .success, duration: 2.6, hud: true)
                },
                completion: { [weak self] sel in
                    guard let self else { return }
                    self.isScreenshotRunning = false
                    guard let sel else { return }
                    let ctx = CaptureContextCollector.captureCurrentContext(region: sel.cgRect)
                    self.handleFrozenSelection(sel, ctx: ctx)
                }
            )
        }
    }

    private func screenshotDirPath() -> String {
        config.screenshot_dir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path
            : config.screenshot_dir
    }

    private func recordingDirPath() -> String {
        config.recording_dir.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path
            : config.recording_dir
    }

    private static func makeStandardScreenshotURL(in dirPath: String) -> URL {
        let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"
        let base = "截屏_\(df.string(from: Date()))"
        var url = dirURL.appendingPathComponent("\(base).png")
        var idx = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dirURL.appendingPathComponent("\(base)_\(idx).png")
            idx += 1
        }
        return url
    }

    private static func writeCGImagePNG(_ cgImage: CGImage, to url: URL) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    private func handleFrozenSelection(_ sel: FrozenCaptureSelection, ctx: CaptureContext) {
        switch sel.action {
        case .ocr:
            // 零临时文件内存直传 Vision OCR
            OfflineOCR.recognizeText(cgImage: sel.cgImage) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let text) where !text.isEmpty:
                    SystemHardware.copyTextToPasteboard(text)
                    let count = text.replacingOccurrences(of: "\n", with: "").count
                    self.flashBadge("✓ 已识字")
                    self.showToast("已离线提取 \(count) 字并复制：\(text.replacingOccurrences(of: "\n", with: " ").prefix(18))…", kind: .success, duration: 3.4, hud: true)
                case .success:
                    self.showToast("选区内未识别到可提取文字", kind: .warning, hud: true)
                case .failure(let err):
                    self.showToast("离线识字失败：\(err.localizedDescription)", kind: .error, hud: true)
                }
            }

        case .pin:
            // 纯内存直接置顶钉屏，零磁盘残留
            let nsImg = NSImage(cgImage: sel.cgImage, size: NSSize(width: max(1, sel.cgRect.width), height: max(1, sel.cgRect.height)))
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pinManager == nil { self.pinManager = PinnedImageManager() }
                if self.pinManager?.pin(image: nsImg, sourcePath: nil, resolvePath: { [weak self] p in self?.resolveCurrentPath(p) ?? p }, onFeedback: { [weak self] m, k in self?.showToast(m, kind: k, hud: true) }) == true {
                    self.pinnedCount = self.pinManager?.activeCount ?? 0
                    self.flashBadge("✓ 已钉屏")
                    self.showToast("已置顶钉屏（滚轮缩放，右键识字，双击关闭）", kind: .info, duration: 2.8, hud: true)
                }
            }

        case .saveAndCopy:
            let dir = screenshotDirPath()
            let shouldAutoAnalyze = config.auto_analyze_capture
            shotQueue.async { [weak self] in
                guard let self else { return }
                let outURL = Self.makeStandardScreenshotURL(in: dir)
                guard Self.writeCGImagePNG(sel.cgImage, to: outURL) else {
                    DispatchQueue.main.async { self.showToast("保存截图失败", kind: .error, hud: true) }
                    return
                }
                let path = outURL.path
                let copied = SystemHardware.copyImageFileToPasteboard(path: path)
                DispatchQueue.main.async {
                    self.flashBadge(copied ? "✓ 已复制" : "✓ 已保存")
                    self.onQuickCaptureBar?(path)
                    self.registerExternal(kind: "screenshot", mode: "region", path: path) { [weak self] in
                        if shouldAutoAnalyze {
                            self?.scheduleAnalysis(path: path, kind: "screenshot", mode: "region", date: Date(), ctx: ctx, note: nil)
                        }
                    }
                }
            }

        case .redactAndCopy:
            let dir = screenshotDirPath()
            let shouldAutoAnalyze = config.auto_analyze_capture
            shotQueue.async { [weak self] in
                guard let self else { return }
                let outURL = Self.makeStandardScreenshotURL(in: dir)
                guard Self.writeCGImagePNG(sel.cgImage, to: outURL) else {
                    DispatchQueue.main.async { self.showToast("保存截图失败", kind: .error, hud: true) }
                    return
                }
                let path = outURL.path
                let scan = CaptureAnalyzer.quickScanImage(at: outURL)
                if !scan.sensitiveBoxes.isEmpty,
                   let redactedPath = CaptureAnalyzer.renderRedactedCopy(from: path, boxes: scan.sensitiveBoxes, style: .mosaic, saveToPath: nil) {
                    self.cacheRedactedPath(redactedPath, forPaths: [path])
                    _ = SystemHardware.copyImageFileToPasteboard(path: redactedPath)
                    DispatchQueue.main.async {
                        self.flashBadge("✓ 已脱敏")
                        self.showToast("已遮盖 \(scan.sensitiveBoxes.count) 处敏感信息并复制脱敏图（原图已留档）✓", kind: .success, duration: 3.4, hud: true)
                        self.registerExternal(kind: "screenshot", mode: "region", path: path) { [weak self] in
                            if shouldAutoAnalyze {
                                self?.scheduleAnalysis(path: path, kind: "screenshot", mode: "region", date: Date(), ctx: ctx, note: nil)
                            }
                        }
                    }
                } else {
                    _ = SystemHardware.copyImageFileToPasteboard(path: path)
                    DispatchQueue.main.async {
                        self.flashBadge("✓ 已复制")
                        self.showToast("未检出敏感信息，已保存并复制原图 ✓", kind: .success, duration: 2.8, hud: true)
                        self.registerExternal(kind: "screenshot", mode: "region", path: path) { [weak self] in
                            if shouldAutoAnalyze {
                                self?.scheduleAnalysis(path: path, kind: "screenshot", mode: "region", date: Date(), ctx: ctx, note: nil)
                            }
                        }
                    }
                }
            }

        case .annotate:
            shotQueue.async { [weak self] in
                guard let self else { return }
                let tempURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ControlForge_annotate_\(UUID().uuidString).png")
                guard Self.writeCGImagePNG(sel.cgImage, to: tempURL) else {
                    DispatchQueue.main.async { self.showToast("创建临时批注图失败", kind: .error, hud: true) }
                    return
                }
                let preScan = CaptureAnalyzer.quickScanImage(at: tempURL)
                DispatchQueue.main.async {
                    self.openVoiceAnnotator(imagePath: tempURL.path, deleteAfter: true, ctx: ctx, preScannedBoxes: preScan.sensitiveBoxes)
                }
            }

        case .addToBasket:
            let dir = screenshotDirPath()
            let shouldAutoAnalyze = config.auto_analyze_capture
            shotQueue.async { [weak self] in
                guard let self else { return }
                let outURL = Self.makeStandardScreenshotURL(in: dir)
                guard Self.writeCGImagePNG(sel.cgImage, to: outURL) else {
                    DispatchQueue.main.async { self.showToast("保存截图失败", kind: .error, hud: true) }
                    return
                }
                let path = outURL.path
                DispatchQueue.main.async {
                    self.addBasketItem(path: path, kind: "screenshot", note: "", durationSecs: nil)
                    self.flashBadge("✓ 已入篮")
                    self.showToast("已保存并加入 AI Agent 素材篮（共 \(self.videoBasket.count) 项）✓", kind: .success, duration: 3.0, hud: true)
                    self.registerExternal(kind: "screenshot", mode: "region", path: path) { [weak self] in
                        if shouldAutoAnalyze {
                            self?.scheduleAnalysis(path: path, kind: "screenshot", mode: "region", date: Date(), ctx: ctx, note: nil)
                        }
                    }
                }
            }
        }
    }

    func takeOCRScreenshot(dismissPanel: @escaping () -> Void) {
        guard !isScreenshotRunning else { onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning); return }
        guard ensurePerm("框选秒识字") else { return }
        dismissPanel(); isScreenshotRunning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            self.frozenCapture.beginCapture(presetAction: .ocr) { [weak self] sel in
                guard let self else { return }
                self.isScreenshotRunning = false
                guard let sel else { return }
                let ctx = CaptureContextCollector.captureCurrentContext(region: sel.cgRect)
                self.handleFrozenSelection(sel, ctx: ctx)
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
        guard !isScreenshotRunning else { onGlobalFeedback?("上一次截屏正在等待框选，按 Esc 可取消", .warning); return }
        guard ensurePerm("口播批注截屏") else { return }
        dismissPanel(); isScreenshotRunning = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self else { return }
            self.frozenCapture.beginCapture(presetAction: .annotate) { [weak self] sel in
                guard let self else { return }
                self.isScreenshotRunning = false
                guard let sel else { return }
                let ctx = CaptureContextCollector.captureCurrentContext(region: sel.cgRect)
                self.handleFrozenSelection(sel, ctx: ctx)
            }
        }
    }

    func annotateExistingImage(path: String, dismissPanel: @escaping () -> Void) {
        let target = resolveCurrentPath(path)
        guard FileManager.default.fileExists(atPath: target) else { showToast("原截图文件已不存在", kind: .error, hud: true); return }
        dismissPanel(); openVoiceAnnotator(imagePath: target, deleteAfter: false, ctx: nil)
    }

    private func openVoiceAnnotator(imagePath: String, deleteAfter: Bool, ctx: CaptureContext?, preScannedBoxes: [SensitiveBox]? = nil) {
        let dir = screenshotDirPath()
        let initialBoxes = preScannedBoxes ?? cachedAnalysis(for: imagePath)?.sensitiveBoxes ?? []
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.voiceAnnotator == nil { self.voiceAnnotator = VoiceAnnotatorController() }
            self.voiceAnnotator?.open(imagePath: imagePath, saveDirectory: dir, deleteSourceAfterClose: deleteAfter, initialSensitiveBoxes: initialBoxes) { [weak self] saved, note, pin, basket in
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

    // MARK: - 统一 ScreenCaptureKit 全功能录屏、回放时光机与 0.5 秒快剪

    func startFullscreenRecording(dismissPanel: @escaping () -> Void) {
        guard !isRecordingTransition, ensurePerm("全屏录屏") else { return }
        let (mic, sys, clicks, keystrokes) = (config.record_microphone, config.record_system_audio, config.show_clicks_in_recording, showKeystrokesInRecording)
        let mode = sys ? "fullscreen_sysaudio" : "fullscreen"
        dismissPanel(); isRecordingTransition = true
        startNativeRecording(mode: mode, region: nil, withMic: mic, captureSystemAudio: sys, showClicks: clicks, showKeystrokes: keystrokes)
    }

    func startRegionRecording(dismissPanel: @escaping () -> Void) {
        guard !isRecordingTransition, ensurePerm("选区录屏") else { return }
        let (mic, sys, clicks, keystrokes) = (config.record_microphone, config.record_system_audio, config.show_clicks_in_recording, showKeystrokesInRecording)
        let mode = sys ? "region_sysaudio" : "region"
        dismissPanel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.regionSelector.beginSelection { [weak self] rect in
                guard let self, let rect else { return }
                self.isRecordingTransition = true
                self.startNativeRecording(mode: mode, region: rect, withMic: mic, captureSystemAudio: sys, showClicks: clicks, showKeystrokes: keystrokes)
            }
        }
    }

    private func startNativeRecording(
        mode: String,
        region: ScreenCaptureRect?,
        withMic: Bool,
        captureSystemAudio: Bool,
        showClicks: Bool,
        showKeystrokes: Bool
    ) {
        let dir = recordingDirPath()
        let preset = RecordingQualityPreset.from(config.recording_preset)
        let tr = RecordingContextTracker(region: region.map { CGRect(x: Int($0.x), y: Int($0.y), width: Int($0.width), height: Int($0.height)) })
        recordingTracker = tr; sampleTick = 0; pollQueue.async { tr.sample() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let path = try await self.systemAudioRecorder.start(
                        mode: mode,
                        region: region,
                        outputDir: dir,
                        withMic: withMic,
                        preset: preset,
                        captureSystemAudio: captureSystemAudio,
                        showClicks: showClicks,
                        showKeystrokes: showKeystrokes
                    )
                    await MainActor.run {
                        self.isRecordingTransition = false
                        self.isNativeSystemAudioRecording = true
                        self.isRecordingPaused = false
                        if let region { self.recordingBorder.show(rect: region) }
                        self.recorder = RecorderSnapshot(
                            phase: "recording",
                            mode: mode,
                            output_path: path,
                            pid: nil,
                            elapsed_secs: 0,
                            started_epoch: UInt64(Date().timeIntervalSince1970),
                            with_mic: withMic,
                            show_clicks: showClicks,
                            region: region,
                            last_error: nil,
                            last_finished_path: self.recorder.last_finished_path,
                            external_capture_count: self.recorder.external_capture_count
                        )
                        self.syncTimerState()
                        let audioDesc = captureSystemAudio ? "系统内录" : "ScreenCaptureKit 录屏"
                        self.showToast("已开始\(audioDesc)（\(preset.label)\(withMic ? " + 麦克风" : "")）", kind: .success, duration: 2.6, hud: true)
                        self.onStatusBarNeedUpdate?()
                    }
                } catch {
                    await MainActor.run {
                        self.isRecordingTransition = false
                        self.isNativeSystemAudioRecording = false
                        self.isRecordingPaused = false
                        self.recordingTracker = nil; self.recordingBorder.hide()
                        self.syncTimerState()
                        self.showToast("启动录屏失败：\(error.localizedDescription)", kind: .error, duration: 4.5, hud: true)
                    }
                }
            }
        }
    }

    func togglePauseRecording() {
        guard isNativeSystemAudioRecording, systemAudioRecorder.isRecording, !isRecordingTransition else { return }
        if isRecordingPaused {
            systemAudioRecorder.resume()
            isRecordingPaused = false
            showToast("已继续录屏", kind: .info, duration: 1.8, hud: true)
        } else {
            systemAudioRecorder.pause()
            isRecordingPaused = true
            showToast("录屏已暂停（点击「继续」恢复）", kind: .warning, duration: 2.2, hud: true)
        }
        onStatusBarNeedUpdate?()
    }

    func toggleReplayBuffer() {
        if isReplayBufferActive || replayBuffer.isActive {
            isReplayBufferActive = false
            Task {
                await self.replayBuffer.stop()
                await MainActor.run {
                    self.isReplayBufferActive = false
                    self.showToast("已关闭 20 秒回放缓冲（0% 空闲占用）", kind: .info, duration: 2.2, hud: true)
                    self.onStatusBarNeedUpdate?()
                }
            }
            return
        }
        guard ensurePerm("20 秒回放时光机") else { return }
        Task {
            do {
                try await self.replayBuffer.start(preset: .compact)
                await MainActor.run {
                    self.isReplayBufferActive = true
                    self.showToast("已开启 20 秒回放时光机（滚动缓冲中）", kind: .success, duration: 2.6, hud: true)
                    self.onStatusBarNeedUpdate?()
                }
            } catch {
                await MainActor.run {
                    self.isReplayBufferActive = false
                    self.showToast("开启回放缓冲失败：\(error.localizedDescription)", kind: .error, duration: 4.0, hud: true)
                    self.onStatusBarNeedUpdate?()
                }
            }
        }
    }

    func saveReplaySnapshot() {
        guard isReplayBufferActive, replayBuffer.isActive else {
            showToast("请先开启 20 秒回放缓冲", kind: .warning, hud: true)
            return
        }
        guard !isReplaySaving else { return }
        isReplaySaving = true
        let dir = recordingDirPath()
        let ctx = CaptureContextCollector.captureCurrentContext()
        Task {
            do {
                let savedPath = try await self.replayBuffer.saveLastReplay(to: dir)
                let dur = await Self.readVideoDurationSecs(at: savedPath)
                await MainActor.run {
                    self.isReplaySaving = false
                    self.flashBadge("✓ 已捞回")
                    self.showToast("已捞回过去 20 秒视频并保存 ✓", kind: .success, duration: 3.4, hud: true)
                    self.onQuickVideoBar?(savedPath, dur)
                    self.registerExternal(kind: "recording", mode: "replay_20s", path: savedPath, durationSecs: dur > 0 ? Int64(dur) : -1) { [weak self] in
                        if self?.config.auto_analyze_capture == true {
                            self?.scheduleAnalysis(path: savedPath, kind: "recording", mode: "replay_20s", date: Date(), ctx: ctx, note: nil)
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isReplaySaving = false
                    self.showToast("捞回回放失败：\(error.localizedDescription)", kind: .error, duration: 4.0, hud: true)
                }
            }
        }
    }

    func quickTrimVideo(path: String, trimHeadSecs: Double, trimTailSecs: Double) {
        let target = resolveCurrentPath(path)
        QuickVideoTrimmer.trimVideo(at: target, trimHeadSecs: trimHeadSecs, trimTailSecs: trimTailSecs) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let newPath):
                self.flashBadge("✓ 已快剪")
                self.showToast("0.5 秒无损快剪完成 ✓", kind: .success, duration: 3.2, hud: true)
                self.registerExternal(kind: "recording", mode: "trimmed", path: newPath) { [weak self] in
                    if self?.config.auto_analyze_capture == true {
                        self?.scheduleAnalysis(path: newPath, kind: "recording", mode: "trimmed", date: Date(), ctx: nil, note: nil)
                    }
                }
            case .failure(let err):
                self.showToast("无损快剪失败：\(err.localizedDescription)", kind: .error, duration: 3.8, hud: true)
            }
        }
    }

    private static func readVideoDurationSecs(at path: String) async -> UInt64 {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let dur = try? await asset.load(.duration) else { return 0 }
        let secs = CMTimeGetSeconds(dur)
        guard secs.isFinite, secs > 0 else { return 0 }
        return UInt64(secs.rounded())
    }

    func openVideoStudio(path: String, dismissPanel: @escaping () -> Void = {}) {
        let target = resolveCurrentPath(path)
        guard FileManager.default.fileExists(atPath: target) else {
            showToast("原视频文件已不存在", kind: .error, hud: true)
            return
        }
        dismissPanel()
        let dir = recordingDirPath()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.videoStudio == nil { self.videoStudio = VideoStudioController() }
            self.videoStudio?.open(videoPath: target, saveDirectory: dir) { [weak self] savedPath, isGIF, addToBasket in
                guard let self else { return }
                _ = VideoStudioExporter.copyFileURLToPasteboard(path: savedPath)
                if isGIF {
                    if addToBasket {
                        self.addBasketItem(path: savedPath, kind: "screenshot", note: "", durationSecs: nil)
                    }
                    self.flashBadge("✓ 已导GIF")
                    self.showToast("已导出高清 GIF 并复制文件 ✓", kind: .success, duration: 3.4, hud: true)
                    self.onQuickCaptureBar?(savedPath)
                    self.registerExternal(kind: "screenshot", mode: "gif", path: savedPath) { [weak self] in
                        if self?.config.auto_analyze_capture == true {
                            self?.scheduleAnalysis(path: savedPath, kind: "screenshot", mode: "gif", date: Date(), ctx: nil, note: nil)
                        }
                    }
                } else {
                    Task {
                        let dur = await Self.readVideoDurationSecs(at: savedPath)
                        await MainActor.run {
                            if addToBasket {
                                self.addBasketItem(path: savedPath, kind: "recording", note: "", durationSecs: dur)
                            }
                            self.flashBadge("✓ 已导出")
                            self.showToast("视频已导出并复制文件 ✓", kind: .success, duration: 3.4, hud: true)
                            self.onQuickVideoBar?(savedPath, dur)
                            self.registerExternal(kind: "recording", mode: "studio_edited", path: savedPath, durationSecs: Int64(dur)) { [weak self] in
                                if self?.config.auto_analyze_capture == true {
                                    self?.scheduleAnalysis(path: savedPath, kind: "recording", mode: "studio_edited", date: Date(), ctx: nil, note: nil)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    func copyFileToPasteboard(path: String) {
        let target = resolveCurrentPath(path)
        guard FileManager.default.fileExists(atPath: target) else {
            showToast("文件已不存在或无法读取", kind: .error, hud: true)
            return
        }
        if VideoStudioExporter.copyFileURLToPasteboard(path: target) {
            flashBadge("✓ 已复制")
            showToast("已复制文件，可直接 ⌘V 发给微信 / 飞书 ✓", kind: .success, duration: 3.0, hud: true)
        } else {
            showToast("复制文件到剪贴板失败", kind: .error, hud: true)
        }
    }

    func exportQuickGIF(path: String) {
        let target = resolveCurrentPath(path)
        guard FileManager.default.fileExists(atPath: target) else {
            showToast("原视频文件已不存在", kind: .error, hud: true)
            return
        }
        showToast("正在生成极轻高清 GIF…", kind: .info, duration: 10.0, hud: true)
        VideoStudioExporter.exportQuickGIF(from: target) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let gifPath):
                    _ = VideoStudioExporter.copyFileURLToPasteboard(path: gifPath)
                    self.flashBadge("✓ 已导GIF")
                    self.showToast("已生成极轻高清 GIF 并复制文件 ✓", kind: .success, duration: 3.4, hud: true)
                    self.onQuickCaptureBar?(gifPath)
                    self.registerExternal(kind: "screenshot", mode: "gif", path: gifPath) { [weak self] in
                        if self?.config.auto_analyze_capture == true {
                            self?.scheduleAnalysis(path: gifPath, kind: "screenshot", mode: "gif", date: Date(), ctx: nil, note: nil)
                        }
                    }
                case .failure(let err):
                    self.showToast("生成 GIF 失败：\(err.localizedDescription)", kind: .error, duration: 4.0, hud: true)
                }
            }
        }
    }

    func stopRecording() {
        guard !isRecordingTransition else { return }
        isRecordingTransition = true; isRecordingPaused = false; recordingBorder.hide()
        let finalCtx = recordingTracker?.finish(); recordingTracker = nil; sampleTick = 0
        let modeSnap = recorder.mode

        if isNativeSystemAudioRecording {
            recorder = RecorderSnapshot(phase: "stopping", mode: recorder.mode, output_path: recorder.output_path, pid: nil, elapsed_secs: recorder.elapsed_secs, started_epoch: recorder.started_epoch, with_mic: recorder.with_mic, show_clicks: recorder.show_clicks, region: nil, last_error: nil, last_finished_path: recorder.last_finished_path, external_capture_count: recorder.external_capture_count)
            syncTimerState()
            onStatusBarNeedUpdate?()
            Task {
                let out = await self.systemAudioRecorder.stop()
                await MainActor.run {
                    self.isNativeSystemAudioRecording = false; self.isRecordingPaused = false; self.isRecordingTransition = false
                    self.recorder = RecorderSnapshot(phase: "idle", mode: "", output_path: nil, pid: nil, elapsed_secs: 0, started_epoch: nil, with_mic: false, show_clicks: false, region: nil, last_error: out.path == nil ? "录屏已停止，但未生成有效文件" : nil, last_finished_path: out.path ?? self.recorder.last_finished_path, external_capture_count: self.recorder.external_capture_count)
                    self.syncTimerState()
                    if let p = out.path {
                        self.flashBadge("✓ 已存盘")
                        self.showToast("录屏视频已停止并保存 ✓", kind: .success, duration: 3.4, hud: true)
                        self.onQuickVideoBar?(p, out.durationSecs)
                        self.registerExternal(kind: "recording", mode: out.mode, path: p, durationSecs: Int64(out.durationSecs)) { [weak self] in
                            if self?.config.auto_analyze_capture == true { self?.scheduleAnalysis(path: p, kind: "recording", mode: out.mode, date: Date(), ctx: finalCtx, note: nil) }
                        }
                    } else { self.showToast("录屏时间过短，未生成文件", kind: .warning, hud: true); self.refreshAll() }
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
                        if let p = res.path {
                            if let dur = res.duration_secs {
                                self.onQuickVideoBar?(p, dur)
                            } else {
                                Task {
                                    let dur = await Self.readVideoDurationSecs(at: p)
                                    await MainActor.run { self.onQuickVideoBar?(p, dur) }
                                }
                            }
                            if self.config.auto_analyze_capture {
                                self.scheduleAnalysis(path: p, kind: "recording", mode: modeSnap.isEmpty ? "fullscreen" : modeSnap, date: Date(), ctx: finalCtx, note: nil)
                            }
                        }
                    } else { self.showToast(res.message, kind: .error, duration: 4, hud: true) }
                }
                self.refreshAll(); self.syncTimerState()
            }
        }
    }

    func emergencyResetRecording() {
        recordingBorder.hide(); recordingTracker = nil; sampleTick = 0
        if isNativeSystemAudioRecording { systemAudioRecorder.forceAbort(); isNativeSystemAudioRecording = false }
        isRecordingPaused = false
        isScreenshotRunning = false; isRecordingTransition = true; syncTimerState()
        recQueue.async { [weak self] in
            guard let self else { return }
            let raw = self.rustCall { cf_emergency_reset_recording() }
            DispatchQueue.main.async {
                self.isRecordingTransition = false; self.handleGeneric(raw, okKind: .warning, hud: true)
                self.flashBadge("✓ 已复位"); self.refreshAll(); self.syncTimerState()
            }
        }
    }

    // MARK: - 录屏辅助开关与配置管理

    func toggleKeepAwake() { let t = !keepAwake; ctrlQueue.async { [weak self] in let r = self?.rustCall { cf_set_keep_awake(t) }; DispatchQueue.main.async { self?.handleGeneric(r, okKind: .info, hud: false); self?.refreshAll() } } }
    func toggleInputMute() {
        let next = !inputMuted
        if SystemHardware.setInputMuted(next) { inputMuted = next; showToast(next ? "系统麦克风已静音" : "系统麦克风已取消静音") }
        else { showToast("当前输入设备不支持静音切换", kind: .warning) }
    }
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

    private func clearLocalCaches(forPaths paths: [String], removeDerivedFiles: Bool) {
        let keys = Set(paths.filter { !$0.isEmpty })
        var derivedToRemove: [String] = []
        pathLock.lock()
        for k in keys {
            if removeDerivedFiles {
                if let r = redactedPathCache[k] { derivedToRemove.append(r) }
                if let sb = analysisCache[k]?.storyboardPath { derivedToRemove.append(sb) }
            }
            analysisCache.removeValue(forKey: k)
            analysisCacheOrder.removeAll { $0 == k }
            redactedPathCache.removeValue(forKey: k)
            redactedCacheOrder.removeAll { $0 == k }
            renamedPathMap.removeValue(forKey: k)
        }
        renamedPathMap = renamedPathMap.filter { !keys.contains($0.value) }
        pathLock.unlock()

        if removeDerivedFiles {
            let fm = FileManager.default
            for dp in Set(derivedToRemove) where (dp.contains("/ControlForge/redacted/") || dp.contains("/ControlForge/storyboards/")) {
                if fm.fileExists(atPath: dp) { try? fm.removeItem(atPath: dp) }
            }
        }
    }

    private func pruneDanglingBasketDerivedPaths() {
        let fm = FileManager.default
        var changed = false
        for i in videoBasket.indices {
            if let red = videoBasket[i].redactedPath, !fm.fileExists(atPath: red) {
                videoBasket[i].redactedPath = nil
                changed = true
            }
            if let sb = videoBasket[i].storyboardPath, !fm.fileExists(atPath: sb) {
                videoBasket[i].storyboardPath = nil
                changed = true
            }
        }
        if changed { persistBasket() }
    }

    func clearHistory() {
        pathLock.lock()
        analysisCache.removeAll()
        analysisCacheOrder.removeAll()
        redactedPathCache.removeAll()
        redactedCacheOrder.removeAll()
        renamedPathMap.removeAll()
        pathLock.unlock()

        ctrlQueue.async { [weak self] in
            let r = self?.rustCall { cf_clear_history() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.searchResults = []
                self.totalIndexedCount = 0
                self.matchedCount = 0
                self.matchedInvoiceCount = 0
                self.matchedTotalAmountCents = 0
                self.matchedDuplicateInvoiceCount = 0
                self.pruneDanglingBasketDerivedPaths()
                self.handleGeneric(r, okKind: .info, hud: false)
                self.refreshAll()
            }
        }
    }

    func deleteHistoryItem(path: String, deleteFile: Bool) {
        let target = resolveCurrentPath(path)
        let beforeCount = videoBasket.count
        videoBasket.removeAll { $0.sourcePath == target || $0.sourcePath == path }
        if videoBasket.count != beforeCount { persistBasket() }
        searchResults.removeAll { $0.path == target || $0.path == path }
        clearLocalCaches(forPaths: [path, target], removeDerivedFiles: deleteFile)
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            let raw = target.withCString { p in self.rustCall { cf_remove_history_item(p, deleteFile) } }
            DispatchQueue.main.async {
                self.pruneDanglingBasketDerivedPaths()
                self.handleGeneric(raw, okKind: .info, hud: deleteFile)
                self.refreshAll()
            }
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
        var basketChanged = false
        for p in pairs {
            let (from, to) = undo ? (p.newPath, p.oldPath) : (p.oldPath, p.newPath)
            recordPathRename(from: from, to: to)
            if let i = videoBasket.firstIndex(where: { $0.sourcePath == from }) {
                videoBasket[i].sourcePath = to
                if let res = meta[p.oldPath] { applyMeta(res, at: i) }
                basketChanged = true
            }
        }
        if basketChanged { persistBasket() }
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
            self.cacheAnalysis(res, forPaths: [finalURL.path, path])
            CaptureFileOperations.writeSpotlightComment(for: finalURL, result: res)
            self.updateRustMeta(oldPath: path, newPath: finalURL.path != path ? finalURL.path : nil, res: res)
            DispatchQueue.main.async {
                self.analyzingPaths.remove(path)
                if let i = self.videoBasket.firstIndex(where: { $0.sourcePath == path || $0.sourcePath == finalURL.path }) {
                    self.videoBasket[i].sourcePath = finalURL.path
                    self.applyMeta(res, at: i)
                    self.persistBasket()
                }
                self.refreshAll()
                if finalURL.path != path {
                    self.onVideoPathRenamed?(path, finalURL.path)
                }
                self.onQuickCaptureBarUpdate?(finalURL.path, res.sensitiveBoxes, res.qrCodes)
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
        videoBasket[i].ocrText = r.ocrText.isEmpty ? nil : r.ocrText
        videoBasket[i].storyboardPath = r.storyboardPath
        videoBasket[i].keyframeTimeline = r.keyframeTimeline
        if let red = cachedRedactedPath(for: videoBasket[i].sourcePath) {
            videoBasket[i].redactedPath = red
        }
    }

    private func updateRustMeta(oldPath: String, newPath: String?, res: CaptureAnalysisResult?) {
        var payload: [String: Any] = ["old_path": oldPath]
        if let np = newPath, !np.isEmpty { payload["new_path"] = np }
        if let res {
            if !res.displayTitle.isEmpty { payload["display_title"] = res.displayTitle }
            if let cd = res.contentDate, !cd.isEmpty { payload["content_date"] = cd }
            if !res.category.isEmpty { payload["category"] = res.category }
            if let app = res.appName, !app.isEmpty { payload["app_name"] = app }
            if !res.summary.isEmpty { payload["summary"] = res.summary }
            if !res.ocrText.isEmpty { payload["ocr_text"] = res.ocrText }
            if let amt = res.amountCents { payload["amount_cents"] = amt }
            if let inv = res.invoiceNo, !inv.isEmpty { payload["invoice_no"] = inv }
            payload["sensitive_count"] = res.sensitiveBoxes.count
            if let sb = res.storyboardPath, !sb.isEmpty { payload["storyboard_path"] = sb }
            if let kf = res.keyframeTimeline, !kf.isEmpty { payload["keyframe_timeline"] = kf }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        _ = json.withCString { ptr in self.rustCall { cf_update_capture_metadata_json(ptr) } }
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

    private func loadPersistedBasket() {
        let raw = rustCall { cf_get_basket_json() }
        if let resp = decode(raw, BasketResponse.self), resp.ok, let items = resp.items {
            videoBasket = items
        }
    }

    private func persistBasket() {
        struct BasketSavePayload: Encodable { let items: [VideoBasketItem] }
        let snapshot = videoBasket
        ctrlQueue.async { [weak self] in
            guard let self,
                  let data = try? JSONEncoder().encode(BasketSavePayload(items: snapshot)),
                  let json = String(data: data, encoding: .utf8) else { return }
            _ = json.withCString { ptr in self.rustCall { cf_save_basket_json(ptr) } }
        }
    }

    func isInBasket(path: String) -> Bool {
        let resolved = resolveCurrentPath(path)
        return videoBasket.contains { $0.sourcePath == path || $0.sourcePath == resolved }
    }

    func toggleBasketItem(from item: HistoryItem) {
        let resolved = resolveCurrentPath(item.path)
        if let idx = videoBasket.firstIndex(where: { $0.sourcePath == item.path || $0.sourcePath == resolved }) {
            videoBasket.remove(at: idx)
            persistBasket()
            showToast("已从素材篮移除")
            return
        }
        let kind = item.kind == "recording" ? "recording" : (item.mode == "voice_annotated" ? "annotated" : "screenshot")
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd HH:mm"
        addBasketItem(
            path: item.path, kind: kind, note: "", durationSecs: item.duration_secs,
            displayTitle: item.display_title, category: item.category, contentDate: item.content_date,
            capturedAt: df.string(from: Date(timeIntervalSince1970: TimeInterval(item.created_at_epoch))),
            appName: item.app_name, summary: item.summary,
            ocrText: item.ocr_text, redactedPath: cachedRedactedPath(for: item.path),
            storyboardPath: item.storyboard_path, keyframeTimeline: item.keyframe_timeline
        )
        showToast("已加入 AI Agent 素材篮（共 \(videoBasket.count) 项）", kind: .success)
    }

    func addBasketItem(
        path: String, kind: String, note: String, durationSecs: UInt64?,
        displayTitle: String? = nil, category: String? = nil, contentDate: String? = nil,
        capturedAt: String? = nil, appName: String? = nil, summary: String? = nil,
        ocrText: String? = nil, redactedPath: String? = nil, storyboardPath: String? = nil, keyframeTimeline: String? = nil
    ) {
        let target = resolveCurrentPath(path)
        let cached = cachedAnalysis(for: target)
        let effOcr = ocrText ?? (cached?.ocrText.isEmpty == false ? cached?.ocrText : nil)
        let effRed = redactedPath ?? cachedRedactedPath(for: target)
        let effSb = storyboardPath ?? cached?.storyboardPath
        let effKf = keyframeTimeline ?? cached?.keyframeTimeline

        if let i = videoBasket.firstIndex(where: { $0.sourcePath == target || $0.sourcePath == path }) {
            videoBasket[i].sourcePath = target
            if !note.isEmpty { videoBasket[i].note = note }
            if let v = displayTitle { videoBasket[i].displayTitle = v }; if let v = category { videoBasket[i].category = v }
            if let v = contentDate { videoBasket[i].contentDate = v }; if let v = capturedAt { videoBasket[i].capturedAt = v }
            if let v = appName { videoBasket[i].appName = v }; if let v = summary { videoBasket[i].summary = v }
            if let v = effOcr { videoBasket[i].ocrText = v }; if let v = effRed { videoBasket[i].redactedPath = v }
            if let v = effSb { videoBasket[i].storyboardPath = v }; if let v = effKf { videoBasket[i].keyframeTimeline = v }
            persistBasket()
            return
        }
        videoBasket.append(VideoBasketItem(
            id: UUID().uuidString, sourcePath: target, kind: kind, note: note, durationSecs: durationSecs,
            displayTitle: displayTitle, category: category, contentDate: contentDate, capturedAt: capturedAt,
            appName: appName, summary: summary, ocrText: effOcr, redactedPath: effRed,
            storyboardPath: effSb, keyframeTimeline: effKf
        ))
        persistBasket()
    }

    func removeBasketItem(id: String) { videoBasket.removeAll { $0.id == id }; persistBasket() }
    func moveBasketItem(id: String, offset: Int) {
        guard let i = videoBasket.firstIndex(where: { $0.id == id }), (0..<videoBasket.count).contains(i + offset) else { return }
        videoBasket.insert(videoBasket.remove(at: i), at: i + offset)
        persistBasket()
    }
    func updateBasketNote(id: String, note: String) {
        if let i = videoBasket.firstIndex(where: { $0.id == id }) {
            videoBasket[i].note = note
            persistBasket()
        }
    }
    func clearBasket() { videoBasket.removeAll(); persistBasket(); showToast("已清空 AI Agent 素材篮") }

    // MARK: - 隐私脱敏、二维码、5000 条记忆库检索、报销包与 Bug 复现单、MCP 配置

    func redactAndCopyImage(path: String, style: RedactionStyle = .mosaic) {
        let target = resolveCurrentPath(path)
        guard FileManager.default.fileExists(atPath: target) else {
            showToast("原截图文件已不存在", kind: .error, hud: true)
            return
        }
        analyzeQueue.async { [weak self] in
            guard let self else { return }
            let boxes: [SensitiveBox]
            if let cached = self.cachedAnalysis(for: target), !cached.sensitiveBoxes.isEmpty {
                boxes = cached.sensitiveBoxes
            } else {
                boxes = CaptureAnalyzer.quickScanImage(at: URL(fileURLWithPath: target)).sensitiveBoxes
            }
            guard !boxes.isEmpty else {
                DispatchQueue.main.async {
                    self.showToast("未检测到可脱敏的敏感信息", kind: .info, hud: true)
                }
                return
            }
            guard let redactedPath = CaptureAnalyzer.renderRedactedCopy(from: target, boxes: boxes, style: style, saveToPath: nil) else {
                DispatchQueue.main.async {
                    self.showToast("生成脱敏副本失败", kind: .error, hud: true)
                }
                return
            }
            self.cacheRedactedPath(redactedPath, forPaths: [target, path])
            let copied = SystemHardware.copyImageFileToPasteboard(path: redactedPath)
            DispatchQueue.main.async {
                var changed = false
                for i in self.videoBasket.indices where self.videoBasket[i].sourcePath == target || self.videoBasket[i].sourcePath == path {
                    self.videoBasket[i].redactedPath = redactedPath
                    changed = true
                }
                if changed { self.persistBasket() }
                if copied { self.flashBadge("✓ 已脱敏") }
                self.showToast("已遮盖 \(boxes.count) 处敏感信息并复制脱敏图 ✓", kind: .success, duration: 3.4, hud: true)
            }
        }
    }

    func handleQRCodeAction(_ qr: DetectedQRCode) {
        let trimmed = qr.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if qr.isURL, let url = URL(string: trimmed) {
            NSWorkspace.shared.open(url)
            showToast("已在浏览器打开二维码链接 ✓", kind: .success, hud: true)
            return
        }
        SystemHardware.copyTextToPasteboard(trimmed)
        if qr.isPaymentLike {
            showToast("已复制付款码内容（谨防盗刷，建议点击「脱敏」后再分享）", kind: .warning, duration: 4.2, hud: true)
        } else {
            showToast("已复制二维码文本内容 ✓", kind: .success, hud: true)
        }
    }

    private func buildSearchPayload(query: String, category: String, month: String, limit: Int) -> [String: Any] {
        var payload: [String: Any] = [
            "query": query.trimmingCharacters(in: .whitespacesAndNewlines),
            "limit": limit,
        ]
        if category == "录屏" {
            payload["kind"] = "recording"
        } else if category == "截屏" {
            payload["kind"] = "screenshot"
        } else if !category.isEmpty && category != "全部" {
            payload["category"] = category
        }
        let m = month.trimmingCharacters(in: .whitespacesAndNewlines)
        if !m.isEmpty { payload["month"] = m }
        return payload
    }

    func searchMemoryLibrary(query: String, category: String, month: String = "") {
        searchToken &+= 1
        let token = searchToken
        isSearchingMemory = true
        let payload = buildSearchPayload(query: query, category: category, month: month, limit: 60)

        pollQueue.async { [weak self] in
            guard let self,
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else {
                DispatchQueue.main.async { self?.isSearchingMemory = false }
                return
            }
            let raw = json.withCString { ptr in self.rustCall { cf_search_history_json(ptr) } }
            let resp = self.decode(raw, SearchHistoryResponse.self)
            DispatchQueue.main.async {
                guard token == self.searchToken else { return }
                self.isSearchingMemory = false
                guard let resp, resp.ok else { return }
                self.totalIndexedCount = resp.total_indexed ?? 0
                self.matchedCount = resp.matched_count ?? 0
                self.matchedInvoiceCount = resp.invoice_count ?? 0
                self.matchedTotalAmountCents = resp.total_amount_cents ?? 0
                self.matchedDuplicateInvoiceCount = resp.duplicate_invoice_count ?? 0
                self.searchResults = resp.items ?? []
            }
        }
    }

    func exportFilteredReimbursementPack(query: String, category: String, month: String = "", title: String = "报销凭证包") {
        let payload = buildSearchPayload(query: query, category: category, month: month, limit: 5000)
        let baseDir = config.screenshot_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path : config.screenshot_dir
        ctrlQueue.async { [weak self] in
            guard let self,
                  let data = try? JSONSerialization.data(withJSONObject: payload),
                  let json = String(data: data, encoding: .utf8) else { return }
            let raw = json.withCString { ptr in self.rustCall { cf_search_history_json(ptr) } }
            let resp = self.decode(raw, SearchHistoryResponse.self)
            let items = resp?.items ?? []
            guard resp?.ok == true, !items.isEmpty else {
                DispatchQueue.main.async {
                    self.showToast("当前没有可导出的报销凭证", kind: .warning, hud: true)
                }
                return
            }
            self.performExportReimbursementPack(items: items, baseDir: baseDir, title: title)
        }
    }

    func exportReimbursementPack(items: [HistoryItem], title: String = "报销凭证包") {
        guard !items.isEmpty else { showToast("当前没有可导出的报销凭证", kind: .warning, hud: true); return }
        let baseDir = config.screenshot_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/ControlForge").path : config.screenshot_dir
        ctrlQueue.async { [weak self] in
            self?.performExportReimbursementPack(items: items, baseDir: baseDir, title: title)
        }
    }

    private func performExportReimbursementPack(items: [HistoryItem], baseDir: String, title: String) {
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd HH:mm"
        let mapped: [[String: Any]] = items.map { it in
            var d: [String: Any] = [
                "source_path": resolveCurrentPath(it.path),
                "captured_at": df.string(from: Date(timeIntervalSince1970: TimeInterval(it.created_at_epoch))),
            ]
            if let v = it.content_date, !v.isEmpty { d["content_date"] = v }
            if let v = it.category, !v.isEmpty { d["category"] = v }
            if let v = it.display_title, !v.isEmpty { d["display_title"] = v }
            if let v = it.summary, !v.isEmpty { d["summary"] = v }
            if let v = it.amount_cents { d["amount_cents"] = v }
            if let v = it.invoice_no, !v.isEmpty { d["invoice_no"] = v }
            return d
        }
        let payload: [String: Any] = ["base_dir": baseDir, "title": title, "items": mapped]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        let raw = json.withCString { ptr in self.rustCall { cf_export_reimbursement_json(ptr) } }
        DispatchQueue.main.async {
            guard let raw, let d = raw.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                self.showToast("导出报销凭证包失败", kind: .error, hud: true); return
            }
            guard obj["ok"] as? Bool == true, let dir = obj["bundle_dir"] as? String else {
                self.showToast(obj["message"] as? String ?? "导出报销凭证包失败", kind: .error, hud: true); return
            }
            SystemHardware.openFolder(path: dir)
            let uniq = obj["unique_count"] as? Int ?? items.count
            let dup = obj["duplicate_count"] as? Int ?? 0
            let totalCents = (obj["total_amount_cents"] as? NSNumber)?.int64Value ?? 0
            let dupSuffix = dup > 0 ? "（已过滤 \(dup) 笔重复）" : ""
            self.flashBadge("✓ 报销包")
            self.showToast("已归档 \(uniq) 笔凭证 · 合计 ¥\(Self.formatYuan(totalCents))\(dupSuffix) ✓", kind: .success, duration: 4.5, hud: true)
        }
    }

    private func ensureRedactedCopyIfNeeded(for item: VideoBasketItem) -> String? {
        guard item.kind != "recording" else { return item.redactedPath }
        if let existing = item.redactedPath, FileManager.default.fileExists(atPath: existing) { return existing }
        let target = resolveCurrentPath(item.sourcePath)
        if let cached = cachedRedactedPath(for: target) { return cached }
        guard FileManager.default.fileExists(atPath: target) else { return nil }
        let boxes: [SensitiveBox]
        if let cached = cachedAnalysis(for: target) {
            boxes = cached.sensitiveBoxes
        } else {
            boxes = CaptureAnalyzer.quickScanImage(at: URL(fileURLWithPath: target)).sensitiveBoxes
        }
        guard !boxes.isEmpty else { return nil }
        if let red = CaptureAnalyzer.renderRedactedCopy(from: target, boxes: boxes, style: .mosaic, saveToPath: nil) {
            cacheRedactedPath(red, forPaths: [target, item.sourcePath])
            return red
        }
        return nil
    }

    private func basketItemDict(_ it: VideoBasketItem, resolvedSource: String, redactedPath: String?) -> [String: Any] {
        var d: [String: Any] = ["source_path": resolvedSource, "kind": it.kind, "note": it.note]
        if let v = it.durationSecs { d["duration_secs"] = v }
        if let v = it.displayTitle { d["display_title"] = v }; if let v = it.category { d["category"] = v }
        if let v = it.contentDate { d["content_date"] = v }; if let v = it.capturedAt { d["captured_at"] = v }
        if let v = it.appName { d["app_name"] = v }; if let v = it.summary { d["summary"] = v }
        if let v = it.ocrText { d["ocr_text"] = v }
        if let v = redactedPath { d["redacted_path"] = v }
        if let v = it.storyboardPath { d["storyboard_path"] = v }
        if let v = it.keyframeTimeline { d["keyframe_timeline"] = v }
        return d
    }

    func exportVideoBasket(openFolder: Bool = false, safeRedact: Bool? = nil) {
        let items = videoBasket
        guard !items.isEmpty else { showToast("素材篮还是空的", kind: .warning); return }
        let useSafeRedact = safeRedact ?? basketSafeRedact
        let baseDir = config.recording_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path : config.recording_dir

        ctrlQueue.async { [weak self] in
            guard let self else { return }
            var newlyRedacted: [String: String] = [:]
            let serializedItems: [[String: Any]] = items.map { it in
                let target = self.resolveCurrentPath(it.sourcePath)
                let redPath = useSafeRedact ? self.ensureRedactedCopyIfNeeded(for: it) : it.redactedPath
                if useSafeRedact, let r = redPath, r != it.redactedPath { newlyRedacted[it.id] = r }
                return self.basketItemDict(it, resolvedSource: target, redactedPath: redPath)
            }
            let payload: [String: Any] = ["base_dir": baseDir, "safe_redact": useSafeRedact, "items": serializedItems]
            guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return }
            let raw = json.withCString { ptr in self.rustCall { cf_export_basket_json(ptr) } }
            DispatchQueue.main.async {
                if !newlyRedacted.isEmpty {
                    for i in self.videoBasket.indices {
                        if let r = newlyRedacted[self.videoBasket[i].id] { self.videoBasket[i].redactedPath = r }
                    }
                    self.persistBasket()
                }
                guard let raw, let d = raw.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                    self.showToast("导出素材包失败", kind: .error, hud: true); return
                }
                guard obj["ok"] as? Bool == true, let prompt = obj["prompt_text"] as? String, let dir = obj["bundle_dir"] as? String else {
                    self.showToast(obj["message"] as? String ?? "导出素材包失败", kind: .error, hud: true); return
                }
                SystemHardware.copyTextToPasteboard(prompt)
                self.flashBadge("✓ 素材已复制")
                self.showToast("已打包 \(obj["item_count"] as? Int ?? items.count) 项素材并复制指令\(useSafeRedact ? "（脱敏优先）" : "") ✓", kind: .success, duration: 4.2, hud: true)
                if openFolder { SystemHardware.openFolder(path: dir) }
            }
        }
    }

    func exportBugReport(from items: [HistoryItem]? = nil, openFolder: Bool = false) {
        let df = DateFormatter(); df.locale = Locale(identifier: "en_US_POSIX"); df.dateFormat = "yyyy-MM-dd HH:mm"
        let sourceItems: [VideoBasketItem]
        if !videoBasket.isEmpty {
            sourceItems = videoBasket
        } else {
            let candidates: [HistoryItem]
            if let provided = items, !provided.isEmpty {
                candidates = provided
            } else {
                var seen = Set<String>()
                candidates = (history + searchResults).filter { $0.category == "报错" && seen.insert($0.path).inserted }
            }
            guard !candidates.isEmpty else {
                showToast("素材篮为空，且未找到最近的「报错」记录", kind: .warning, hud: true)
                return
            }
            sourceItems = candidates.prefix(10).map { it in
                let kind = it.kind == "recording" ? "recording" : (it.mode == "voice_annotated" ? "annotated" : "screenshot")
                return VideoBasketItem(
                    id: it.id, sourcePath: resolveCurrentPath(it.path), kind: kind, note: "", durationSecs: it.duration_secs,
                    displayTitle: it.display_title, category: it.category, contentDate: it.content_date,
                    capturedAt: df.string(from: Date(timeIntervalSince1970: TimeInterval(it.created_at_epoch))),
                    appName: it.app_name, summary: it.summary, ocrText: it.ocr_text,
                    redactedPath: cachedRedactedPath(for: it.path), storyboardPath: it.storyboard_path, keyframeTimeline: it.keyframe_timeline
                )
            }
        }
        let baseDir = config.recording_dir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/ControlForge").path : config.recording_dir
        ctrlQueue.async { [weak self] in
            guard let self else { return }
            let serialized = sourceItems.map { it in
                let target = self.resolveCurrentPath(it.sourcePath)
                let red = self.ensureRedactedCopyIfNeeded(for: it)
                return self.basketItemDict(it, resolvedSource: target, redactedPath: red)
            }
            let payload: [String: Any] = ["base_dir": baseDir, "title": "控台问题复现", "safe_redact": true, "items": serialized]
            guard let data = try? JSONSerialization.data(withJSONObject: payload), let json = String(data: data, encoding: .utf8) else { return }
            let raw = json.withCString { ptr in self.rustCall { cf_export_bug_report_json(ptr) } }
            DispatchQueue.main.async {
                guard let raw, let d = raw.data(using: .utf8), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                    self.showToast("生成 Bug 复现单失败", kind: .error, hud: true); return
                }
                guard obj["ok"] as? Bool == true, let markdown = obj["markdown"] as? String, let dir = obj["bundle_dir"] as? String else {
                    self.showToast(obj["message"] as? String ?? "生成 Bug 复现单失败", kind: .error, hud: true); return
                }
                SystemHardware.copyTextToPasteboard(markdown)
                self.flashBadge("✓ Bug单")
                self.showToast("已生成 Bug 复现单（含时间线与 OCR）并复制 Markdown ✓", kind: .success, duration: 4.2, hud: true)
                if openFolder { SystemHardware.openFolder(path: dir) }
            }
        }
    }

    func copyMCPConfigSnippet() {
        let exe = Bundle.main.executablePath ?? "/Applications/控台.app/Contents/MacOS/ControlForge"
        let snippetDict: [String: Any] = [
            "mcpServers": [
                "controlforge": [
                    "command": exe,
                    "args": ["--mcp"],
                ]
            ]
        ]
        let opts: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let snippet = (try? JSONSerialization.data(withJSONObject: snippetDict, options: opts)).flatMap { String(data: $0, encoding: .utf8) }
            ?? "{\"mcpServers\":{\"controlforge\":{\"command\":\"\(exe)\",\"args\":[\"--mcp\"]}}}"
        SystemHardware.copyTextToPasteboard(snippet)
        flashBadge("✓ MCP配置")
        showToast("已复制 MCP 配置 JSON（兼容 Claude / Cursor / Codex / Antigravity）✓", kind: .success, duration: 3.8, hud: true)
    }

    private func handleGeneric(_ raw: String?, okKind: ToastKind, hud: Bool) {
        guard let res = decode(raw, GenericActionResponse.self) else { return }
        showToast(res.message, kind: res.ok ? okKind : .error, duration: res.ok ? 2.8 : 4.5, hud: hud)
    }

    static func formatDuration(_ secs: UInt64) -> String {
        let (h, m, s) = (secs / 3600, (secs % 3600) / 60, secs % 60)
        return h > 0 ? String(format: "%02d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    static func formatYuan(_ cents: Int64) -> String {
        let sign = cents < 0 ? "-" : ""
        let absVal = cents.magnitude
        return String(format: "%@%llu.%02llu", sign, absVal / 100, absVal % 100)
    }
}
