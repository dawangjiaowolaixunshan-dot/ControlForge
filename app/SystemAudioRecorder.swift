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

/// 苹果原生 ScreenCaptureKit + AVAssetWriter 录屏引擎：
/// 免装任何虚拟声卡直接录制电脑内部声音，macOS 15+ 支持同步收录麦克风双音轨。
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
    private var activeMode: String = "fullscreen"
    private var activeRegion: ScreenCaptureRect?
    private var activeWithMic = false

    var onUnexpectedStop: ((String) -> Void)?

    var isRecording: Bool {
        stream != nil && !isStopping
    }

    var elapsedSecs: UInt64 {
        guard let startedAt else { return 0 }
        return UInt64(max(0, Date().timeIntervalSince(startedAt)))
    }

    var currentMode: String { activeMode }
    var currentRegion: ScreenCaptureRect? { activeRegion }
    var currentWithMic: Bool { activeWithMic }

    func start(
        mode: String,
        region: ScreenCaptureRect?,
        outputDir: String,
        withMic: Bool
    ) async throws -> String {
        if stream != nil {
            throw NSError(domain: "ControlForge.SCK", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前正在内录录屏中，请先停止"])
        }

        let fm = FileManager.default
        try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "内录录屏_\(df.string(from: Date())).mov"
        let fileURL = URL(fileURLWithPath: outputDir).appendingPathComponent(fileName)
        if fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: fileURL)
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = shareable.displays.first else {
            throw NSError(domain: "ControlForge.SCK", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到可录制的显示器"])
        }

        // 排除本应用悬浮条自身窗口，画面更纯净
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = shareable.applications.filter { $0.processID == selfPID }
        let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

        let scale = Int(NSScreen.main?.backingScaleFactor ?? 2.0)
        let config = SCStreamConfiguration()
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 5
        config.showsCursor = true
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2

        var captureW: Int
        var captureH: Int
        if let r = region {
            config.sourceRect = CGRect(x: Int(r.x), y: Int(r.y), width: Int(r.width), height: Int(r.height))
            captureW = Int(r.width) * scale
            captureH = Int(r.height) * scale
        } else {
            captureW = display.width * scale
            captureH = display.height * scale
        }

        // H.264 硬件编码要求宽高均为偶数，且限制在合理高清上限内保证流畅
        if captureW > 3840 {
            let ratio = 3840.0 / Double(captureW)
            captureW = 3840
            captureH = Int(Double(captureH) * ratio)
        }
        captureW = max(64, captureW - (captureW % 2))
        captureH = max(64, captureH - (captureH % 2))
        config.width = captureW
        config.height = captureH

        var micEnabled = false
        if withMic {
            if #available(macOS 15.0, *) {
                config.captureMicrophone = true
                micEnabled = true
            }
        }

        let writer = try AVAssetWriter(outputURL: fileURL, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: captureW,
            AVVideoHeightKey: captureH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(4_000_000, min(14_000_000, captureW * captureH * 4)),
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw NSError(domain: "ControlForge.SCK", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法初始化视频编码轨道"])
        }
        writer.add(vInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        let sysAudioIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        sysAudioIn.expectsMediaDataInRealTime = true
        if writer.canAdd(sysAudioIn) {
            writer.add(sysAudioIn)
        }

        var micIn: AVAssetWriterInput? = nil
        if micEnabled {
            let mIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            mIn.expectsMediaDataInRealTime = true
            if writer.canAdd(mIn) {
                writer.add(mIn)
                micIn = mIn
            }
        }

        guard writer.startWriting() else {
            let detail = writer.error?.localizedDescription ?? "未知写入错误"
            throw NSError(domain: "ControlForge.SCK", code: 4, userInfo: [NSLocalizedDescriptionKey: "启动视频写入器失败：\(detail)"])
        }

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        if micEnabled {
            if #available(macOS 15.0, *) {
                try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue)
            }
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.systemAudioInput = sysAudioIn
        self.micAudioInput = micIn
        self.outputURL = fileURL
        self.sessionStarted = false
        self.isStopping = false
        self.activeMode = mode
        self.activeRegion = region
        self.activeWithMic = micEnabled

        do {
            try await scStream.startCapture()
        } catch {
            self.cleanupState()
            try? fm.removeItem(at: fileURL)
            throw error
        }

        self.stream = scStream
        self.startedAt = Date()
        return fileURL.path
    }

    func stop() async -> NativeRecordingOutcome {
        let mode = activeMode
        let duration = elapsedSecs
        let url = outputURL
        isStopping = true

        if let activeStream = stream {
            try? await activeStream.stopCapture()
        }

        // 在样本队列同步收尾，避免并发写崩溃
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sampleQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                guard let writer = self.assetWriter else {
                    self.cleanupState()
                    continuation.resume()
                    return
                }

                self.videoInput?.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micAudioInput?.markAsFinished()

                if writer.status == .writing && self.sessionStarted {
                    writer.finishWriting {
                        self.cleanupState()
                        continuation.resume()
                    }
                } else {
                    writer.cancelWriting()
                    self.cleanupState()
                    continuation.resume()
                }
            }
        }

        var size: UInt64 = 0
        var validPath: String? = nil
        if let url,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let bytes = attrs[.size] as? UInt64,
           bytes > 0 {
            size = bytes
            validPath = url.path
        } else if let url {
            try? FileManager.default.removeItem(at: url)
        }

        return NativeRecordingOutcome(
            path: validPath,
            sizeBytes: size,
            durationSecs: duration,
            mode: mode
        )
    }

    func forceAbort() {
        let currentStream = stream
        isStopping = true
        Task {
            try? await currentStream?.stopCapture()
        }
        sampleQueue.async { [weak self] in
            self?.assetWriter?.cancelWriting()
            self?.cleanupState()
        }
    }

    private func cleanupState() {
        stream = nil
        assetWriter = nil
        videoInput = nil
        systemAudioInput = nil
        micAudioInput = nil
        sessionStarted = false
        isStopping = false
        startedAt = nil
        activeRegion = nil
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopping,
              CMSampleBufferDataIsReady(sampleBuffer),
              let writer = assetWriter,
              writer.status == .writing else {
            return
        }

        switch type {
        case .screen:
            // 仅写入完整有效画面帧，过滤掉空闲空帧
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let statusRaw = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw),
               status != .complete {
                return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
            }
            if let vIn = videoInput, vIn.isReadyForMoreMediaData {
                vIn.append(sampleBuffer)
            }

        case .audio:
            guard sessionStarted,
                  let aIn = systemAudioInput,
                  aIn.isReadyForMoreMediaData else {
                return
            }
            aIn.append(sampleBuffer)

        default:
            if #available(macOS 15.0, *), type == .microphone {
                guard sessionStarted,
                      let mIn = micAudioInput,
                      mIn.isReadyForMoreMediaData else {
                    return
                }
                mIn.append(sampleBuffer)
            }
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isStopping else { return }
        sampleQueue.async { [weak self] in
            self?.assetWriter?.cancelWriting()
            self?.cleanupState()
        }
        DispatchQueue.main.async { [weak self] in
            self?.onUnexpectedStop?("系统内录流已中断：\(error.localizedDescription)")
        }
    }
}
