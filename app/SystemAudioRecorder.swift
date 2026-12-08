import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

struct NativeRecordingOutcome {
    let path: String?
    let sizeBytes: UInt64
    let durationSecs: UInt64
    let mode: String
}

enum RecordingQualityPreset: String, CaseIterable, Identifiable {
    case high = "high"
    case balanced = "balanced"
    case compact = "compact"

    var id: String { rawValue }
    var label: String {
        switch self { case .high: return "清晰 60帧"; case .balanced: return "均衡 30帧"; case .compact: return "长录省流" }
    }
    var fps: Int32 { switch self { case .high: return 60; case .balanced: return 30; case .compact: return 24 } }
    var maxWidth: Int { switch self { case .high: return 3840; case .balanced: return 2560; case .compact: return 1920 } }
    var bitRateBounds: (Int, Int, Int) {
        switch self { case .high: return (6_000_000, 18_000_000, 6); case .balanced: return (4_000_000, 12_000_000, 4); case .compact: return (1_800_000, 5_000_000, 2) }
    }
    static func from(_ raw: String) -> Self { Self(rawValue: raw) ?? .balanced }
}

/// 苹果原生 ScreenCaptureKit + AVAssetWriter 免虚拟声卡系统内录引擎（macOS 15+ 支持叠加麦克风双音轨）
final class NativeSystemAudioRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "com.controlforge.sck.sample", qos: .userInitiated)
    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    private var micAudioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var isStopping = false
    private var outputURL: URL?
    private var startedAt: Date?
    private var activeMode = "fullscreen"
    private var activeRegion: ScreenCaptureRect?
    private var activeWithMic = false

    var onUnexpectedStop: ((String) -> Void)?
    var isRecording: Bool { stream != nil && !isStopping }
    var elapsedSecs: UInt64 { startedAt.map { UInt64(max(0, Date().timeIntervalSince($0))) } ?? 0 }
    var currentMode: String { activeMode }
    var currentRegion: ScreenCaptureRect? { activeRegion }
    var currentWithMic: Bool { activeWithMic }

    func start(mode: String, region: ScreenCaptureRect?, outputDir: String, withMic: Bool, preset: RecordingQualityPreset = .balanced) async throws -> String {
        guard stream == nil else {
            throw NSError(domain: "ControlForge.SCK", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前正在内录录屏中，请先停止"])
        }
        let fm = FileManager.default
        try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"
        let fileURL = URL(fileURLWithPath: outputDir).appendingPathComponent("内录录屏_\(df.string(from: Date())).mov")
        try? fm.removeItem(at: fileURL)

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let (targetID, scale): (CGDirectDisplayID?, Int) = await MainActor.run {
            let screen = region.map {
                DisplayCoordinateMapper.screenContaining(cgRect: CGRect(x: Int($0.x), y: Int($0.y), width: Int($0.width), height: Int($0.height)))
            } ?? DisplayCoordinateMapper.screenContainingMouse()
            return (DisplayCoordinateMapper.displayID(for: screen), max(1, Int(screen.backingScaleFactor)))
        }
        guard let display = (targetID.flatMap { id in shareable.displays.first(where: { $0.displayID == id }) } ?? shareable.displays.first) else {
            throw NSError(domain: "ControlForge.SCK", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到可录制的显示器"])
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let filter = SCContentFilter(display: display, excludingApplications: shareable.applications.filter { $0.processID == selfPID }, exceptingWindows: [])

        let cfg = SCStreamConfiguration()
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: preset.fps)
        cfg.queueDepth = 5; cfg.showsCursor = true; cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true; cfg.sampleRate = 48_000; cfg.channelCount = 2

        let displayRect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
        var w = display.width * scale
        var h = display.height * scale
        if let r = region {
            let origin = CGDisplayBounds(display.displayID).origin
            let localRect = CGRect(
                x: CGFloat(r.x) - origin.x,
                y: CGFloat(r.y) - origin.y,
                width: CGFloat(r.width),
                height: CGFloat(r.height)
            )
            let clipped = localRect.intersection(displayRect)
            guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else {
                throw NSError(domain: "ControlForge.SCK", code: 5, userInfo: [NSLocalizedDescriptionKey: "选区不在有效显示器范围内"])
            }
            cfg.sourceRect = clipped
            w = Int(round(clipped.width)) * scale
            h = Int(round(clipped.height)) * scale
        }
        if w > preset.maxWidth { let ratio = Double(preset.maxWidth) / Double(w); w = preset.maxWidth; h = Int(Double(h) * ratio) }
        w = max(64, w - (w % 2)); h = max(64, h - (h % 2))
        cfg.width = w; cfg.height = h

        var micEnabled = false
        if withMic, #available(macOS 15.0, *) { cfg.captureMicrophone = true; micEnabled = true }

        let writer = try AVAssetWriter(outputURL: fileURL, fileType: .mov)
        let (minBR, maxBR, mult) = preset.bitRateBounds
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(minBR, min(maxBR, w * h * mult)),
                AVVideoMaxKeyFrameIntervalKey: Int(preset.fps * 2),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        vIn.expectsMediaDataInRealTime = true
        guard writer.canAdd(vIn) else {
            throw NSError(domain: "ControlForge.SCK", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法初始化视频编码轨道"])
        }
        writer.add(vIn)

        let audioSettings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000]
        let sysIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        sysIn.expectsMediaDataInRealTime = true
        if writer.canAdd(sysIn) { writer.add(sysIn) }

        var micIn: AVAssetWriterInput?
        if micEnabled {
            let mIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            mIn.expectsMediaDataInRealTime = true
            if writer.canAdd(mIn) { writer.add(mIn); micIn = mIn }
        }
        guard writer.startWriting() else {
            throw NSError(domain: "ControlForge.SCK", code: 4, userInfo: [NSLocalizedDescriptionKey: "启动视频写入器失败：\(writer.error?.localizedDescription ?? "未知错误")"])
        }

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        if micEnabled, #available(macOS 15.0, *) { try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue) }

        assetWriter = writer; videoInput = vIn; systemAudioInput = sysIn; micAudioInput = micIn
        outputURL = fileURL; sessionStarted = false; isStopping = false
        activeMode = mode; activeRegion = region; activeWithMic = micEnabled

        do { try await scStream.startCapture() } catch { cleanupState(); try? fm.removeItem(at: fileURL); throw error }
        stream = scStream; startedAt = Date()
        return fileURL.path
    }

    func stop() async -> NativeRecordingOutcome {
        let (mode, dur, url) = (activeMode, elapsedSecs, outputURL)
        isStopping = true
        try? await stream?.stopCapture()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sampleQueue.async { [weak self] in
                guard let self, let writer = self.assetWriter else { self?.cleanupState(); cont.resume(); return }
                self.videoInput?.markAsFinished(); self.systemAudioInput?.markAsFinished(); self.micAudioInput?.markAsFinished()
                if writer.status == .writing && self.sessionStarted {
                    writer.finishWriting { self.cleanupState(); cont.resume() }
                } else {
                    writer.cancelWriting(); self.cleanupState(); cont.resume()
                }
            }
        }
        var size: UInt64 = 0; var validPath: String?
        if let url, let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64, bytes > 0 {
            size = bytes; validPath = url.path
        } else if let url { try? FileManager.default.removeItem(at: url) }
        return NativeRecordingOutcome(path: validPath, sizeBytes: size, durationSecs: dur, mode: mode)
    }

    func forceAbort() {
        let cur = stream; isStopping = true
        Task { try? await cur?.stopCapture() }
        sampleQueue.async { [weak self] in self?.assetWriter?.cancelWriting(); self?.cleanupState() }
    }

    private func cleanupState() {
        stream = nil; assetWriter = nil; videoInput = nil; systemAudioInput = nil; micAudioInput = nil
        sessionStarted = false; isStopping = false; startedAt = nil; activeRegion = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopping, CMSampleBufferDataIsReady(sb), let writer = assetWriter, writer.status == .writing else { return }
        switch type {
        case .screen:
            if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isValid else { return }
            if !sessionStarted { writer.startSession(atSourceTime: pts); sessionStarted = true }
            if let v = videoInput, v.isReadyForMoreMediaData { v.append(sb) }
        case .audio:
            if sessionStarted, let a = systemAudioInput, a.isReadyForMoreMediaData { a.append(sb) }
        default:
            if #available(macOS 15.0, *), type == .microphone, sessionStarted, let m = micAudioInput, m.isReadyForMoreMediaData { m.append(sb) }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isStopping else { return }
        sampleQueue.async { [weak self] in self?.assetWriter?.cancelWriting(); self?.cleanupState() }
        DispatchQueue.main.async { [weak self] in self?.onUnexpectedStop?("系统内录流已中断：\(error.localizedDescription)") }
    }
}
