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

// MARK: - 单路立体声软限幅实时混音器（彻底根治多音轨不兼容问题）

final class RealtimeStereoAudioMixer: @unchecked Sendable {
    private let lock = NSLock()
    private let hasSystem: Bool
    private let hasMic: Bool
    private let formatDesc: CMAudioFormatDescription?

    private var sysQueue: [Float] = []
    private var micQueue: [Float] = []
    private var basePTS: CMTime?
    private var emittedFrames: Int64 = 0
    private var lastEndPTS: CMTime = .invalid

    // 48kHz 立体声允许另一路最多滞后约 42ms（2048 帧），防单侧无声卡死；缓冲上限 0.6s 防爆内存
    private let maxLeadFrames = 2048
    private let maxQueueFloats = 48_000 * 2 * 6 / 10

    // macOS 14 麦克风采集引擎（macOS 15+ 优先由 SCStreamOutputType.microphone 供流）
    private var micEngine: AVAudioEngine?
    private var isPausedProvider: (() -> Bool)?
    private var pausedDurationProvider: (() -> CMTime)?
    private var onEmitSampleBuffer: ((CMSampleBuffer) -> Void)?

    init(
        hasSystem: Bool,
        hasMic: Bool,
        isPausedProvider: @escaping () -> Bool,
        pausedDurationProvider: @escaping () -> CMTime,
        onEmitSampleBuffer: @escaping (CMSampleBuffer) -> Void
    ) {
        self.hasSystem = hasSystem
        self.hasMic = hasMic
        self.isPausedProvider = isPausedProvider
        self.pausedDurationProvider = pausedDurationProvider
        self.onEmitSampleBuffer = onEmitSampleBuffer

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        self.formatDesc = desc
    }

    func startLegacyMicEngineIfNeeded() throws {
        guard hasMic else { return }
        if #available(macOS 15.0, *) {
            return
        }
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
            throw NSError(domain: "ControlForge.Audio", code: 11, userInfo: [NSLocalizedDescriptionKey: "未检测到可用的麦克风输入通道"])
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            if self.isPausedProvider?() == true { return }
            let interleaved = Self.extractStereo48k(from: buffer)
            guard !interleaved.isEmpty else { return }
            let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
            let paused = self.pausedDurationProvider?() ?? .zero
            let shifted = CMTimeSubtract(hostNow, paused)
            self.pushMicSamples(interleaved, shiftedPTS: shifted)
        }
        try engine.start()
        micEngine = engine
    }

    func stopLegacyMicEngine() {
        if let engine = micEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            micEngine = nil
        }
    }

    func pushSystemSampleBuffer(_ sb: CMSampleBuffer, shiftedPTS: CMTime) {
        guard hasSystem else { return }
        let interleaved = Self.extractStereo48k(from: sb)
        guard !interleaved.isEmpty else { return }
        lock.lock()
        sysQueue.append(contentsOf: interleaved)
        if sysQueue.count > maxQueueFloats {
            sysQueue.removeFirst(sysQueue.count - maxQueueFloats)
        }
        let batches = drainReadyLocked(shiftedPTS: shiftedPTS, flushAll: false)
        lock.unlock()
        emit(batches)
    }

    func pushMicSampleBuffer(_ sb: CMSampleBuffer, shiftedPTS: CMTime) {
        guard hasMic else { return }
        let interleaved = Self.extractStereo48k(from: sb)
        guard !interleaved.isEmpty else { return }
        pushMicSamples(interleaved, shiftedPTS: shiftedPTS)
    }

    private func pushMicSamples(_ interleaved: [Float], shiftedPTS: CMTime) {
        lock.lock()
        micQueue.append(contentsOf: interleaved)
        if micQueue.count > maxQueueFloats {
            micQueue.removeFirst(micQueue.count - maxQueueFloats)
        }
        let batches = drainReadyLocked(shiftedPTS: shiftedPTS, flushAll: false)
        lock.unlock()
        emit(batches)
    }

    func flushRemaining(shiftedPTS: CMTime) {
        lock.lock()
        let batches = drainReadyLocked(shiftedPTS: shiftedPTS, flushAll: true)
        sysQueue.removeAll()
        micQueue.removeAll()
        lock.unlock()
        emit(batches)
    }

    func resetTiming() {
        lock.lock()
        sysQueue.removeAll()
        micQueue.removeAll()
        basePTS = nil
        emittedFrames = 0
        lastEndPTS = .invalid
        lock.unlock()
    }

    private func emit(_ batches: [([Float], CMTime)]) {
        for (samples, pts) in batches {
            if let sb = makeSampleBuffer(from: samples, pts: pts) {
                onEmitSampleBuffer?(sb)
            }
        }
    }

    private func drainReadyLocked(shiftedPTS: CMTime, flushAll: Bool) -> [([Float], CMTime)] {
        var result: [([Float], CMTime)] = []
        let sysFrames = sysQueue.count / 2
        let micFrames = micQueue.count / 2

        let emitFrames: Int
        if hasSystem && hasMic {
            let common = min(sysFrames, micFrames)
            if flushAll {
                emitFrames = max(sysFrames, micFrames)
            } else if common > 0 {
                emitFrames = common
            } else if sysFrames > maxLeadFrames {
                emitFrames = sysFrames - maxLeadFrames
            } else if micFrames > maxLeadFrames {
                emitFrames = micFrames - maxLeadFrames
            } else {
                emitFrames = 0
            }
        } else if hasSystem {
            emitFrames = sysFrames
        } else if hasMic {
            emitFrames = micFrames
        } else {
            emitFrames = 0
        }

        guard emitFrames > 0 else { return result }

        var mixed = [Float](repeating: 0, count: emitFrames * 2)
        let takeSys = min(emitFrames, sysFrames)
        let takeMic = min(emitFrames, micFrames)

        for i in 0..<(takeSys * 2) {
            mixed[i] += sysQueue[i]
        }
        for i in 0..<(takeMic * 2) {
            mixed[i] += micQueue[i]
        }
        if takeSys > 0 { sysQueue.removeFirst(takeSys * 2) }
        if takeMic > 0 { micQueue.removeFirst(takeMic * 2) }

        for i in 0..<mixed.count {
            mixed[i] = Self.softLimit(mixed[i])
        }

        let pts = nextMonotonicPTSLocked(reference: shiftedPTS, frameCount: emitFrames)
        result.append((mixed, pts))
        return result
    }

    private func nextMonotonicPTSLocked(reference: CMTime, frameCount: Int) -> CMTime {
        let validRef = reference.isValid ? reference : .zero
        if basePTS == nil {
            let start = lastEndPTS.isValid ? maxCMTime(validRef, lastEndPTS) : validRef
            basePTS = start
            emittedFrames = 0
        }
        var candidate = CMTimeAdd(basePTS!, CMTime(value: emittedFrames, timescale: 48_000))
        if lastEndPTS.isValid && CMTimeCompare(candidate, lastEndPTS) < 0 {
            basePTS = lastEndPTS
            emittedFrames = 0
            candidate = lastEndPTS
        } else if validRef.isValid {
            let drift = CMTimeGetSeconds(CMTimeSubtract(validRef, candidate))
            if drift > 0.14 {
                let reanchored = lastEndPTS.isValid ? maxCMTime(validRef, lastEndPTS) : validRef
                basePTS = reanchored
                emittedFrames = 0
                candidate = reanchored
            }
        }
        emittedFrames += Int64(frameCount)
        lastEndPTS = CMTimeAdd(candidate, CMTime(value: Int64(frameCount), timescale: 48_000))
        return candidate
    }

    private func maxCMTime(_ a: CMTime, _ b: CMTime) -> CMTime {
        CMTimeCompare(a, b) >= 0 ? a : b
    }

    @inline(__always)
    private static func softLimit(_ v: Float) -> Float {
        let a = abs(v)
        if a <= 0.8 { return v }
        let sign: Float = v >= 0 ? 1.0 : -1.0
        return sign * min(1.0, 0.8 + 0.2 * Foundation.tanh((a - 0.8) / 0.2))
    }

    private func makeSampleBuffer(from samples: [Float], pts: CMTime) -> CMSampleBuffer? {
        guard let fmt = formatDesc, !samples.isEmpty else { return nil }
        let frameCount = samples.count / 2
        let byteCount = samples.count * MemoryLayout<Float>.size

        var blockBuf: CMBlockBuffer?
        let status1 = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuf
        )
        guard status1 == kCMBlockBufferNoErr, let bb = blockBuf else { return nil }

        let copyStatus = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: bb,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var sb: CMSampleBuffer?
        let status2 = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: fmt,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sb
        )
        return status2 == noErr ? sb : nil
    }

    // MARK: - 音频提取与线性重采样至 48kHz 立体声 Float32

    private static func extractStereo48k(from sb: CMSampleBuffer) -> [Float] {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return [] }
        let asbd = asbdPtr.pointee
        let frameCount = CMSampleBufferGetNumSamples(sb)
        guard frameCount > 0, asbd.mChannelsPerFrame > 0 else { return [] }

        var neededSize = 0
        var blockBuffer: CMBlockBuffer?
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        blockBuffer = nil
        guard neededSize >= MemoryLayout<AudioBufferList>.size else { return [] }

        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.assumingMemoryBound(to: AudioBufferList.self)

        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard st == noErr else { return [] }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let chCount = Int(asbd.mChannelsPerFrame)
        var stereo = [Float](repeating: 0, count: frameCount * 2)

        if isNonInterleaved {
            let buf0 = abl[0]
            let buf1 = abl.count > 1 ? abl[1] : abl[0]
            guard let p0 = buf0.mData, let p1 = buf1.mData else { return [] }
            if isFloat && bits == 32 {
                let f0 = p0.assumingMemoryBound(to: Float.self)
                let f1 = p1.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    stereo[i * 2] = f0[i]
                    stereo[i * 2 + 1] = f1[i]
                }
            } else if !isFloat && bits == 16 {
                let s0 = p0.assumingMemoryBound(to: Int16.self)
                let s1 = p1.assumingMemoryBound(to: Int16.self)
                for i in 0..<frameCount {
                    stereo[i * 2] = Float(s0[i]) / 32768.0
                    stereo[i * 2 + 1] = Float(s1[i]) / 32768.0
                }
            } else if !isFloat && bits == 32 {
                let i0 = p0.assumingMemoryBound(to: Int32.self)
                let i1 = p1.assumingMemoryBound(to: Int32.self)
                for i in 0..<frameCount {
                    stereo[i * 2] = Float(i0[i]) / 2147483648.0
                    stereo[i * 2 + 1] = Float(i1[i]) / 2147483648.0
                }
            } else {
                return []
            }
        } else {
            guard let ptr = abl[0].mData else { return [] }
            if isFloat && bits == 32 {
                let f = ptr.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    let base = i * chCount
                    stereo[i * 2] = f[base]
                    stereo[i * 2 + 1] = chCount > 1 ? f[base + 1] : f[base]
                }
            } else if !isFloat && bits == 16 {
                let s = ptr.assumingMemoryBound(to: Int16.self)
                for i in 0..<frameCount {
                    let base = i * chCount
                    stereo[i * 2] = Float(s[base]) / 32768.0
                    stereo[i * 2 + 1] = chCount > 1 ? Float(s[base + 1]) / 32768.0 : stereo[i * 2]
                }
            } else if !isFloat && bits == 32 {
                let iv = ptr.assumingMemoryBound(to: Int32.self)
                for i in 0..<frameCount {
                    let base = i * chCount
                    stereo[i * 2] = Float(iv[base]) / 2147483648.0
                    stereo[i * 2 + 1] = chCount > 1 ? Float(iv[base + 1]) / 2147483648.0 : stereo[i * 2]
                }
            } else {
                return []
            }
        }

        return resampleStereoLinear(stereo, fromRate: asbd.mSampleRate, toRate: 48_000)
    }

    private static func extractStereo48k(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frameCount = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard frameCount > 0, chCount > 0 else { return [] }
        var stereo = [Float](repeating: 0, count: frameCount * 2)

        if let channels = buffer.floatChannelData {
            if buffer.format.isInterleaved {
                let ptr = channels[0]
                for i in 0..<frameCount {
                    let base = i * chCount
                    stereo[i * 2] = ptr[base]
                    stereo[i * 2 + 1] = chCount > 1 ? ptr[base + 1] : ptr[base]
                }
            } else {
                let c0 = channels[0]
                let c1 = chCount > 1 ? channels[1] : channels[0]
                for i in 0..<frameCount {
                    stereo[i * 2] = c0[i]
                    stereo[i * 2 + 1] = c1[i]
                }
            }
        } else if let channels = buffer.int16ChannelData {
            let c0 = channels[0]
            let c1 = chCount > 1 ? channels[1] : channels[0]
            for i in 0..<frameCount {
                stereo[i * 2] = Float(c0[i]) / 32768.0
                stereo[i * 2 + 1] = Float(c1[i]) / 32768.0
            }
        } else if let channels = buffer.int32ChannelData {
            let c0 = channels[0]
            let c1 = chCount > 1 ? channels[1] : channels[0]
            for i in 0..<frameCount {
                stereo[i * 2] = Float(c0[i]) / 2147483648.0
                stereo[i * 2 + 1] = Float(c1[i]) / 2147483648.0
            }
        } else {
            return []
        }

        return resampleStereoLinear(stereo, fromRate: buffer.format.sampleRate, toRate: 48_000)
    }

    private static func resampleStereoLinear(_ input: [Float], fromRate: Double, toRate: Double) -> [Float] {
        if abs(fromRate - toRate) < 1.0 || fromRate <= 0 {
            return input
        }
        let inFrames = input.count / 2
        guard inFrames > 1 else { return input }
        let outFrames = max(1, Int(round(Double(inFrames) * toRate / fromRate)))
        var out = [Float](repeating: 0, count: outFrames * 2)
        let ratio = Double(inFrames - 1) / Double(max(1, outFrames - 1))
        for i in 0..<outFrames {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let nextIdx = min(idx + 1, inFrames - 1)
            let l0 = input[idx * 2]
            let r0 = input[idx * 2 + 1]
            let l1 = input[nextIdx * 2]
            let r1 = input[nextIdx * 2 + 1]
            out[i * 2] = l0 + (l1 - l0) * frac
            out[i * 2 + 1] = r0 + (r1 - r0) * frac
        }
        return out
    }
}

private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
}

// MARK: - 点击波纹与修饰键回显叠加层

@MainActor
private final class RecordingOverlayEffects {
    private var clickGlobalMonitor: Any?
    private var clickLocalMonitor: Any?
    private var keyGlobalMonitor: Any?
    private var activeRippleWindows: [NSWindow] = []
    private var keyCapsuleWindow: NSWindow?
    private var keyCapsuleLabel: NSTextField?
    private var keyHideWorkItem: DispatchWorkItem?
    private var targetRegionCG: CGRect?

    nonisolated init() {}

    func start(showClicks: Bool, showKeystrokes: Bool, region: ScreenCaptureRect?) {
        stop()
        if let r = region {
            targetRegionCG = CGRect(x: Int(r.x), y: Int(r.y), width: Int(r.width), height: Int(r.height))
        } else {
            targetRegionCG = nil
        }

        if showClicks {
            clickGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] _ in
                let pt = NSEvent.mouseLocation
                DispatchQueue.main.async { self?.spawnClickRipple(at: pt) }
            }
            clickLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                let pt = NSEvent.mouseLocation
                DispatchQueue.main.async { self?.spawnClickRipple(at: pt) }
                return event
            }
        }

        if showKeystrokes {
            keyGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let combo = Self.formatModifierShortcut(event) else { return }
                DispatchQueue.main.async { self?.showKeyCapsule(combo) }
            }
        }
    }

    func stop() {
        if let m = clickGlobalMonitor { NSEvent.removeMonitor(m); clickGlobalMonitor = nil }
        if let m = clickLocalMonitor { NSEvent.removeMonitor(m); clickLocalMonitor = nil }
        if let m = keyGlobalMonitor { NSEvent.removeMonitor(m); keyGlobalMonitor = nil }
        keyHideWorkItem?.cancel(); keyHideWorkItem = nil
        for w in activeRippleWindows { w.orderOut(nil) }
        activeRippleWindows.removeAll()
        keyCapsuleWindow?.orderOut(nil)
        keyCapsuleWindow = nil
        keyCapsuleLabel = nil
    }

    private func spawnClickRipple(at appKitPoint: NSPoint) {
        if let cgReg = targetRegionCG {
            let appReg = DisplayCoordinateMapper.appKitRect(fromCGRect: cgReg)
            if !appReg.insetBy(dx: -8, dy: -8).contains(appKitPoint) { return }
        }
        let side: CGFloat = 68
        let frame = NSRect(x: appKitPoint.x - side / 2, y: appKitPoint.y - side / 2, width: side, height: side)
        let win = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.level = .statusBar
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.sharingType = .readOnly
        win.collectionBehavior = [.canJoinAllSpaces, .stationary]

        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        let ring = CAShapeLayer()
        let startRect = CGRect(x: side / 2 - 6, y: side / 2 - 6, width: 12, height: 12)
        let endRect = CGRect(x: 4, y: 4, width: side - 8, height: side - 8)
        ring.path = CGPath(ellipseIn: endRect, transform: nil)
        ring.strokeColor = NSColor.systemRed.withAlphaComponent(0.9).cgColor
        ring.fillColor = NSColor.systemRed.withAlphaComponent(0.14).cgColor
        ring.lineWidth = 2.6

        let pathAnim = CABasicAnimation(keyPath: "path")
        pathAnim.fromValue = CGPath(ellipseIn: startRect, transform: nil)
        pathAnim.toValue = CGPath(ellipseIn: endRect, transform: nil)
        pathAnim.duration = 0.32
        pathAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let alphaAnim = CABasicAnimation(keyPath: "opacity")
        alphaAnim.fromValue = 0.92
        alphaAnim.toValue = 0.0
        alphaAnim.duration = 0.32
        alphaAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.opacity = 0

        view.layer?.addSublayer(ring)
        ring.add(pathAnim, forKey: "expand")
        ring.add(alphaAnim, forKey: "fade")

        win.contentView = view
        win.orderFrontRegardless()
        activeRippleWindows.append(win)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.34) { [weak self, weak win] in
            win?.orderOut(nil)
            self?.activeRippleWindows.removeAll(where: { $0 === win })
        }
    }

    private func showKeyCapsule(_ text: String) {
        keyHideWorkItem?.cancel()

        let screen = targetRegionCG.map { DisplayCoordinateMapper.screenContaining(cgRect: $0) }
            ?? DisplayCoordinateMapper.screenContainingMouse()
        let vis = screen.visibleFrame
        let capsuleH: CGFloat = 38
        let font = NSFont.monospacedSystemFont(ofSize: 15, weight: .semibold)
        let textW = (text as NSString).size(withAttributes: [.font: font]).width
        let capsuleW = max(90, ceil(textW) + 32)
        let origin = NSPoint(x: vis.minX + 24, y: vis.minY + 24)
        let frame = NSRect(origin: origin, size: NSSize(width: capsuleW, height: capsuleH))

        let win: NSWindow
        let label: NSTextField
        if let existingWin = keyCapsuleWindow, let existingLabel = keyCapsuleLabel {
            win = existingWin
            label = existingLabel
            win.setFrame(frame, display: true)
            label.frame = NSRect(x: 16, y: 8, width: capsuleW - 32, height: 22)
        } else {
            win = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.level = .statusBar
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = true
            win.ignoresMouseEvents = true
            win.sharingType = .readOnly
            win.collectionBehavior = [.canJoinAllSpaces, .stationary]

            let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
            bg.autoresizingMask = [.width, .height]
            bg.material = .hudWindow
            bg.blendingMode = .behindWindow
            bg.state = .active
            bg.wantsLayer = true
            bg.layer?.cornerRadius = 10
            bg.layer?.borderWidth = 1
            bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
            bg.layer?.masksToBounds = true

            label = NSTextField(labelWithString: "")
            label.font = font
            label.textColor = .white
            label.alignment = .center
            label.frame = NSRect(x: 16, y: 8, width: capsuleW - 32, height: 22)
            bg.addSubview(label)
            win.contentView = bg
            keyCapsuleWindow = win
            keyCapsuleLabel = label
        }

        label.stringValue = text
        win.alphaValue = 1.0
        win.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            self?.keyCapsuleWindow?.orderOut(nil)
        }
        keyHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private static func formatModifierShortcut(_ event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 仅在按下含 ⌘/⌥/⌃ 的组合键时显示，绝不记录或显示普通文本或密码
        guard !mods.isDisjoint(with: [.command, .option, .control]) else { return nil }
        var parts: [String] = []
        if mods.contains(.control) { parts.append("⌃") }
        if mods.contains(.option) { parts.append("⌥") }
        if mods.contains(.shift) { parts.append("⇧") }
        if mods.contains(.command) { parts.append("⌘") }

        let keyName: String
        switch event.keyCode {
        case 36, 76: keyName = "Return"
        case 48: keyName = "Tab"
        case 49: keyName = "Space"
        case 51: keyName = "Delete"
        case 53: keyName = "Esc"
        case 123: keyName = "←"
        case 124: keyName = "→"
        case 125: keyName = "↓"
        case 126: keyName = "↑"
        default:
            let ch = (event.charactersIgnoringModifiers ?? "").trimmingCharacters(in: .controlCharacters).uppercased()
            guard !ch.isEmpty else { return nil }
            keyName = ch
        }
        parts.append(keyName)
        return parts.joined(separator: " + ")
    }
}

// MARK: - 苹果原生 ScreenCaptureKit 统一全功能录屏引擎

final class NativeSystemAudioRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "com.controlforge.sck.sample", qos: .userInitiated)
    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var audioMixer: RealtimeStereoAudioMixer?
    private let overlayEffects = RecordingOverlayEffects()

    private var sessionStarted = false
    private var isStopping = false
    private var outputURL: URL?
    private var startedAt: Date?
    private var activeMode = "fullscreen"
    private var activeRegion: ScreenCaptureRect?
    private var activeWithMic = false
    private var activeCaptureSysAudio = true

    private(set) var isPaused = false
    private var pauseStartedDate: Date?
    private var pauseStartedHostPTS: CMTime = .invalid
    private var pausedDuration: CMTime = .zero
    private var accumulatedPausedSeconds: TimeInterval = 0
    private var lastVideoWrittenPTS: CMTime = .invalid

    var onUnexpectedStop: ((String) -> Void)?
    var isRecording: Bool { stream != nil && !isStopping }
    var elapsedSecs: UInt64 {
        guard let startedAt else { return 0 }
        var paused = accumulatedPausedSeconds
        if isPaused, let p = pauseStartedDate {
            paused += max(0, Date().timeIntervalSince(p))
        }
        return UInt64(max(0, Date().timeIntervalSince(startedAt) - paused))
    }
    var currentMode: String { activeMode }
    var currentRegion: ScreenCaptureRect? { activeRegion }
    var currentWithMic: Bool { activeWithMic }

    func start(
        mode: String,
        region: ScreenCaptureRect?,
        outputDir: String,
        withMic: Bool,
        preset: RecordingQualityPreset = .balanced,
        captureSystemAudio: Bool = true,
        showClicks: Bool = false,
        showKeystrokes: Bool = false
    ) async throws -> String {
        guard stream == nil else {
            throw NSError(domain: "ControlForge.SCK", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前正在录屏中，请先停止"])
        }
        let fm = FileManager.default
        try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"
        let prefix = captureSystemAudio ? "内录录屏_" : "录屏_"
        let fileURL = URL(fileURLWithPath: outputDir).appendingPathComponent("\(prefix)\(df.string(from: Date())).mp4")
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
        cfg.queueDepth = 5
        cfg.showsCursor = true
        cfg.capturesAudio = captureSystemAudio
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2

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

        var scMicEnabled = false
        if withMic, #available(macOS 15.0, *) {
            cfg.captureMicrophone = true
            scMicEnabled = true
        }

        let writer = try AVAssetWriter(outputURL: fileURL, fileType: .mp4)
        let (minBR, maxBR, mult) = preset.bitRateBounds
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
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

        var singleAudioIn: AVAssetWriterInput?
        var mixer: RealtimeStereoAudioMixer?
        if captureSystemAudio || withMic {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aIn.expectsMediaDataInRealTime = true
            if writer.canAdd(aIn) {
                writer.add(aIn)
                singleAudioIn = aIn
                mixer = RealtimeStereoAudioMixer(
                    hasSystem: captureSystemAudio,
                    hasMic: withMic,
                    isPausedProvider: { [weak self] in self?.isPaused ?? false },
                    pausedDurationProvider: { [weak self] in self?.pausedDuration ?? .zero },
                    onEmitSampleBuffer: { [weak self] sb in
                        let boxed = UncheckedBox(value: sb)
                        self?.sampleQueue.async { [weak self] in
                            guard let self, !self.isStopping, !self.isPaused, self.sessionStarted,
                                  let writer = self.assetWriter, writer.status == .writing,
                                  let input = self.audioInput, input.isReadyForMoreMediaData else { return }
                            input.append(boxed.value)
                        }
                    }
                )
            }
        }

        guard writer.startWriting() else {
            throw NSError(domain: "ControlForge.SCK", code: 4, userInfo: [NSLocalizedDescriptionKey: "启动视频写入器失败：\(writer.error?.localizedDescription ?? "未知错误")"])
        }

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        if captureSystemAudio {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
        }
        if scMicEnabled, #available(macOS 15.0, *) {
            try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: sampleQueue)
        }

        assetWriter = writer
        videoInput = vIn
        audioInput = singleAudioIn
        audioMixer = mixer
        outputURL = fileURL
        sessionStarted = false
        isStopping = false
        isPaused = false
        pauseStartedDate = nil
        pauseStartedHostPTS = .invalid
        pausedDuration = .zero
        accumulatedPausedSeconds = 0
        lastVideoWrittenPTS = .invalid
        activeMode = mode
        activeRegion = region
        activeWithMic = withMic
        activeCaptureSysAudio = captureSystemAudio

        do {
            try mixer?.startLegacyMicEngineIfNeeded()
            try await scStream.startCapture()
        } catch {
            cleanupState()
            try? fm.removeItem(at: fileURL)
            throw error
        }

        stream = scStream
        startedAt = Date()
        if showClicks || showKeystrokes {
            await MainActor.run {
                self.overlayEffects.start(showClicks: showClicks, showKeystrokes: showKeystrokes, region: region)
            }
        }
        return fileURL.path
    }

    func pause() {
        guard isRecording, !isPaused else { return }
        isPaused = true
        let nowDate = Date()
        let nowPTS = CMClockGetTime(CMClockGetHostTimeClock())
        sampleQueue.async { [weak self] in
            self?.pauseStartedDate = nowDate
            self?.pauseStartedHostPTS = nowPTS
        }
    }

    func resume() {
        guard isRecording, isPaused else { return }
        let nowDate = Date()
        let nowPTS = CMClockGetTime(CMClockGetHostTimeClock())
        sampleQueue.async { [weak self] in
            guard let self else { return }
            if let pd = self.pauseStartedDate {
                self.accumulatedPausedSeconds += max(0, nowDate.timeIntervalSince(pd))
            }
            if self.pauseStartedHostPTS.isValid {
                let delta = CMTimeSubtract(nowPTS, self.pauseStartedHostPTS)
                if CMTimeCompare(delta, .zero) > 0 {
                    self.pausedDuration = CMTimeAdd(self.pausedDuration, delta)
                }
            }
            self.pauseStartedDate = nil
            self.pauseStartedHostPTS = .invalid
            self.isPaused = false
        }
    }

    func stop() async -> NativeRecordingOutcome {
        let (mode, dur, url) = (activeMode, elapsedSecs, outputURL)
        isStopping = true
        audioMixer?.stopLegacyMicEngine()
        await MainActor.run { self.overlayEffects.stop() }
        try? await stream?.stopCapture()

        let flushPTS = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pausedDuration)
        audioMixer?.flushRemaining(shiftedPTS: flushPTS)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sampleQueue.async { [weak self] in
                guard let self, let writer = self.assetWriter else {
                    self?.cleanupState()
                    cont.resume()
                    return
                }
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                if writer.status == .writing && self.sessionStarted {
                    writer.finishWriting {
                        self.cleanupState()
                        cont.resume()
                    }
                } else {
                    writer.cancelWriting()
                    self.cleanupState()
                    cont.resume()
                }
            }
        }
        var size: UInt64 = 0
        var validPath: String?
        if let url, let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64, bytes > 0 {
            size = bytes
            validPath = url.path
        } else if let url {
            try? FileManager.default.removeItem(at: url)
        }
        return NativeRecordingOutcome(path: validPath, sizeBytes: size, durationSecs: dur, mode: mode)
    }

    func forceAbort() {
        let cur = stream
        isStopping = true
        audioMixer?.stopLegacyMicEngine()
        DispatchQueue.main.async { [weak self] in self?.overlayEffects.stop() }
        Task { try? await cur?.stopCapture() }
        sampleQueue.async { [weak self] in
            self?.assetWriter?.cancelWriting()
            self?.cleanupState()
        }
    }

    private func cleanupState() {
        audioMixer?.stopLegacyMicEngine()
        audioMixer?.resetTiming()
        audioMixer = nil
        stream = nil
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        sessionStarted = false
        isStopping = false
        isPaused = false
        pauseStartedDate = nil
        pauseStartedHostPTS = .invalid
        pausedDuration = .zero
        accumulatedPausedSeconds = 0
        lastVideoWrittenPTS = .invalid
        startedAt = nil
        activeRegion = nil
        DispatchQueue.main.async { [weak self] in self?.overlayEffects.stop() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopping, !isPaused, CMSampleBufferDataIsReady(sb),
              let writer = assetWriter, writer.status == .writing else { return }

        switch type {
        case .screen:
            if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sb)
            guard rawPTS.isValid else { return }

            let shiftedPTS = CMTimeSubtract(rawPTS, pausedDuration)
            if lastVideoWrittenPTS.isValid && CMTimeCompare(shiftedPTS, lastVideoWrittenPTS) <= 0 { return }

            if !sessionStarted {
                writer.startSession(atSourceTime: shiftedPTS)
                sessionStarted = true
            }
            if let v = videoInput, v.isReadyForMoreMediaData {
                if let shiftedSB = Self.shiftSampleTimingIfNeeded(sb, offset: pausedDuration) {
                    v.append(shiftedSB)
                    lastVideoWrittenPTS = shiftedPTS
                }
            }
        case .audio:
            guard sessionStarted else { return }
            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sb)
            let shifted = rawPTS.isValid ? CMTimeSubtract(rawPTS, pausedDuration) : CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pausedDuration)
            audioMixer?.pushSystemSampleBuffer(sb, shiftedPTS: shifted)
        default:
            if #available(macOS 15.0, *), type == .microphone, sessionStarted {
                let rawPTS = CMSampleBufferGetPresentationTimeStamp(sb)
                let shifted = rawPTS.isValid ? CMTimeSubtract(rawPTS, pausedDuration) : CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pausedDuration)
                audioMixer?.pushMicSampleBuffer(sb, shiftedPTS: shifted)
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isStopping else { return }
        audioMixer?.stopLegacyMicEngine()
        sampleQueue.async { [weak self] in
            self?.assetWriter?.cancelWriting()
            self?.cleanupState()
        }
        DispatchQueue.main.async { [weak self] in
            self?.overlayEffects.stop()
            self?.onUnexpectedStop?("系统录屏流已中断：\(error.localizedDescription)")
        }
    }

    private static func shiftSampleTimingIfNeeded(_ sb: CMSampleBuffer, offset: CMTime) -> CMSampleBuffer? {
        if CMTimeCompare(offset, .zero) == 0 { return sb }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else { return sb }
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timings, entriesNeededOut: nil) == noErr else {
            return sb
        }
        for i in 0..<timings.count {
            if timings[i].presentationTimeStamp.isValid {
                timings[i].presentationTimeStamp = CMTimeSubtract(timings[i].presentationTimeStamp, offset)
            }
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeSubtract(timings[i].decodeTimeStamp, offset)
            }
        }
        var copy: CMSampleBuffer?
        let st = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sb, sampleTimingEntryCount: timings.count, sampleTimingArray: &timings, sampleBufferOut: &copy)
        return st == noErr ? copy : sb
    }
}

// MARK: - 20 秒回放时光机（滚动分段临时缓冲，默认关闭 0 开销）

final class ReplayBufferController: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "com.controlforge.replay.sample", qos: .utility)
    private let stateLock = NSLock()
    private let tempDirURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ControlForgeReplay", isDirectory: true)

    private var stream: SCStream?
    private var currentWriter: AVAssetWriter?
    private var currentVideoInput: AVAssetWriterInput?
    private var currentAudioInput: AVAssetWriterInput?
    private var currentSegmentURL: URL?
    private var currentSegmentStartPTS: CMTime = .invalid
    private var currentSegmentStarted = false

    private var segmentIndex: Int = 0
    private var completedSegments: [URL] = []
    private var pendingFinishingWriters: [AVAssetWriter] = []

    private var videoWidth = 1920
    private var videoHeight = 1080
    private var videoSettings: [String: Any] = [:]
    private var audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2,
        AVEncoderBitRateKey: 128_000,
    ]
    private var isStopping = false
    private var isSaving = false
    private var isHandlingSystemAutoStop = false
    private var sleepObserver: NSObjectProtocol?
    private var screenLockObserver: NSObjectProtocol?

    var onAutoStoppedBySystem: ((String) -> Void)?

    deinit {
        unregisterSystemPowerAndLockObservers()
    }

    var isActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stream != nil && !isStopping
    }

    func start(preset: RecordingQualityPreset = .compact) async throws {
        guard !isActive else { return }

        let fm = FileManager.default
        try? fm.removeItem(at: tempDirURL)
        try fm.createDirectory(at: tempDirURL, withIntermediateDirectories: true)

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let (targetID, scale): (CGDirectDisplayID?, Int) = await MainActor.run {
            let screen = DisplayCoordinateMapper.screenContainingMouse()
            return (DisplayCoordinateMapper.displayID(for: screen), max(1, Int(screen.backingScaleFactor)))
        }
        guard let display = (targetID.flatMap { id in shareable.displays.first(where: { $0.displayID == id }) } ?? shareable.displays.first) else {
            throw NSError(domain: "ControlForge.Replay", code: 2, userInfo: [NSLocalizedDescriptionKey: "未找到可用显示器开启回放缓冲"])
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let filter = SCContentFilter(display: display, excludingApplications: shareable.applications.filter { $0.processID == selfPID }, exceptingWindows: [])

        var w = display.width * scale
        var h = display.height * scale
        if w > preset.maxWidth { let ratio = Double(preset.maxWidth) / Double(w); w = preset.maxWidth; h = Int(Double(h) * ratio) }
        w = max(64, w - (w % 2)); h = max(64, h - (h % 2))
        let (minBR, maxBR, mult) = preset.bitRateBounds

        videoWidth = w
        videoHeight = h
        videoSettings = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(minBR, min(maxBR, w * h * mult)),
                AVVideoMaxKeyFrameIntervalKey: Int(preset.fps * 2),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]

        let cfg = SCStreamConfiguration()
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: preset.fps)
        cfg.queueDepth = 4
        cfg.showsCursor = true
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48_000
        cfg.channelCount = 2
        cfg.width = w
        cfg.height = h

        segmentIndex = 0
        completedSegments.removeAll()
        isStopping = false
        isSaving = false

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)

        try openNextSegmentSync()
        try await scStream.startCapture()

        stateLock.withLock {
            stream = scStream
            isHandlingSystemAutoStop = false
        }
        registerSystemPowerAndLockObservers()
    }

    func stop() async {
        unregisterSystemPowerAndLockObservers()
        let curStream: SCStream? = stateLock.withLock {
            let s = stream
            isStopping = true
            stream = nil
            return s
        }

        try? await curStream?.stopCapture()

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sampleQueue.async { [weak self] in
                guard let self else { cont.resume(); return }
                self.currentVideoInput?.markAsFinished()
                self.currentAudioInput?.markAsFinished()
                if let w = self.currentWriter {
                    if w.status == .writing && self.currentSegmentStarted {
                        w.finishWriting {
                            self.cleanupTempAndState()
                            cont.resume()
                        }
                        return
                    }
                    w.cancelWriting()
                }
                self.cleanupTempAndState()
                cont.resume()
            }
        }
    }

    func saveLastReplay(to outputDir: String) async throws -> String {
        guard isActive else {
            throw NSError(domain: "ControlForge.Replay", code: 3, userInfo: [NSLocalizedDescriptionKey: "回放时光机未开启"])
        }

        // 立刻封存当前在写段并开新段，收集最近 5 段路径
        let segmentURLs: [URL] = await withCheckedContinuation { cont in
            sampleQueue.async { [weak self] in
                guard let self else { cont.resume(returning: []); return }
                self.isSaving = true
                let oldWriter = self.currentWriter
                let oldV = self.currentVideoInput
                let oldA = self.currentAudioInput
                let oldURL = self.currentSegmentURL
                let oldStarted = self.currentSegmentStarted

                // 立即切开下一段继续接流
                self.currentWriter = nil
                self.currentVideoInput = nil
                self.currentAudioInput = nil
                self.currentSegmentURL = nil
                self.currentSegmentStartPTS = .invalid
                self.currentSegmentStarted = false
                try? self.openNextSegmentSync()

                let finishAndCollect = {
                    if let oldURL, FileManager.default.fileExists(atPath: oldURL.path) {
                        self.completedSegments.append(oldURL)
                        self.trimOldSegments()
                    }
                    let list = Array(self.completedSegments.suffix(5))
                    self.isSaving = false
                    cont.resume(returning: list)
                }

                if let oldWriter, oldWriter.status == .writing && oldStarted {
                    oldV?.markAsFinished()
                    oldA?.markAsFinished()
                    oldWriter.finishWriting { finishAndCollect() }
                } else {
                    oldWriter?.cancelWriting()
                    if let oldURL { try? FileManager.default.removeItem(at: oldURL) }
                    finishAndCollect()
                }
            }
        }

        guard !segmentURLs.isEmpty else {
            throw NSError(domain: "ControlForge.Replay", code: 4, userInfo: [NSLocalizedDescriptionKey: "当前尚未累积可导出的回放画面"])
        }

        let fm = FileManager.default
        try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"
        let outURL = URL(fileURLWithPath: outputDir).appendingPathComponent("回放时光机_\(df.string(from: Date())).mp4")
        try? fm.removeItem(at: outURL)

        let composition = AVMutableComposition()
        let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        var insertedAny = false
        for url in segmentURLs {
            let asset = AVURLAsset(url: url)
            guard let dur = try? await asset.load(.duration), dur.isValid, CMTimeGetSeconds(dur) > 0.05 else { continue }
            let vTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            guard let vt = vTracks.first else { continue }
            let range = CMTimeRange(start: .zero, duration: dur)
            try compVideo?.insertTimeRange(range, of: vt, at: cursor)
            if let at = ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).first {
                try? compAudio?.insertTimeRange(range, of: at, at: cursor)
            }
            cursor = CMTimeAdd(cursor, dur)
            insertedAny = true
        }

        guard insertedAny,
              let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "ControlForge.Replay", code: 5, userInfo: [NSLocalizedDescriptionKey: "回放片段拼接失败"])
        }
        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        await exporter.export()
        if exporter.status == .completed {
            return outURL.path
        }
        throw exporter.error ?? NSError(domain: "ControlForge.Replay", code: 6, userInfo: [NSLocalizedDescriptionKey: "导出回放视频失败"])
    }

    private func openNextSegmentSync() throws {
        segmentIndex += 1
        let url = tempDirURL.appendingPathComponent("seg_\(segmentIndex).mp4")
        try? FileManager.default.removeItem(at: url)

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vIn.expectsMediaDataInRealTime = true
        guard writer.canAdd(vIn) else {
            throw NSError(domain: "ControlForge.Replay", code: 7, userInfo: [NSLocalizedDescriptionKey: "创建回放视频轨失败"])
        }
        writer.add(vIn)

        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aIn.expectsMediaDataInRealTime = true
        let addedAudio: AVAssetWriterInput? = writer.canAdd(aIn) ? { writer.add(aIn); return aIn }() : nil

        guard writer.startWriting() else {
            throw NSError(domain: "ControlForge.Replay", code: 8, userInfo: [NSLocalizedDescriptionKey: "回放写入器启动失败"])
        }

        currentWriter = writer
        currentVideoInput = vIn
        currentAudioInput = addedAudio
        currentSegmentURL = url
        currentSegmentStartPTS = .invalid
        currentSegmentStarted = false
    }

    private func rotateSegmentIfNeeded(pts: CMTime) {
        guard !isSaving, currentSegmentStarted, currentSegmentStartPTS.isValid else { return }
        if CMTimeGetSeconds(CMTimeSubtract(pts, currentSegmentStartPTS)) < 5.0 { return }

        let oldWriter = currentWriter
        let oldV = currentVideoInput
        let oldA = currentAudioInput
        let oldURL = currentSegmentURL

        currentWriter = nil
        currentVideoInput = nil
        currentAudioInput = nil
        currentSegmentURL = nil
        currentSegmentStartPTS = .invalid
        currentSegmentStarted = false

        try? openNextSegmentSync()

        if let oldWriter, oldWriter.status == .writing {
            pendingFinishingWriters.append(oldWriter)
            oldV?.markAsFinished()
            oldA?.markAsFinished()
            oldWriter.finishWriting { [weak self, weak oldWriter] in
                self?.sampleQueue.async {
                    guard let self else { return }
                    if let ow = oldWriter { self.pendingFinishingWriters.removeAll(where: { $0 === ow }) }
                    if let oldURL, FileManager.default.fileExists(atPath: oldURL.path) {
                        self.completedSegments.append(oldURL)
                        self.trimOldSegments()
                    }
                }
            }
        }
    }

    private func trimOldSegments() {
        while completedSegments.count > 5 {
            let old = completedSegments.removeFirst()
            try? FileManager.default.removeItem(at: old)
        }
    }

    private func cleanupTempAndState() {
        currentWriter = nil
        currentVideoInput = nil
        currentAudioInput = nil
        currentSegmentURL = nil
        currentSegmentStartPTS = .invalid
        currentSegmentStarted = false
        completedSegments.removeAll()
        pendingFinishingWriters.removeAll()
        try? FileManager.default.removeItem(at: tempDirURL)
        isStopping = false
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopping, CMSampleBufferDataIsReady(sb) else { return }

        switch type {
        case .screen:
            if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let raw = att.first?[.status] as? Int, SCFrameStatus(rawValue: raw) != .complete { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isValid else { return }

            rotateSegmentIfNeeded(pts: pts)

            guard let writer = currentWriter, writer.status == .writing else { return }
            if !currentSegmentStarted {
                writer.startSession(atSourceTime: pts)
                currentSegmentStartPTS = pts
                currentSegmentStarted = true
            }
            if let v = currentVideoInput, v.isReadyForMoreMediaData {
                v.append(sb)
            }
        case .audio:
            guard currentSegmentStarted, let writer = currentWriter, writer.status == .writing,
                  let a = currentAudioInput, a.isReadyForMoreMediaData else { return }
            a.append(sb)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        unregisterSystemPowerAndLockObservers()
        stateLock.withLock {
            self.stream = nil
            self.isStopping = true
        }
        sampleQueue.async { [weak self] in
            self?.currentWriter?.cancelWriting()
            self?.cleanupTempAndState()
        }
    }

    private func registerSystemPowerAndLockObservers() {
        stateLock.lock()
        let needSleep = sleepObserver == nil
        let needLock = screenLockObserver == nil
        if needSleep {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleSystemPauseTrigger(reason: "系统休眠")
            }
        }
        if needLock {
            screenLockObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.handleSystemPauseTrigger(reason: "屏幕锁定")
            }
        }
        stateLock.unlock()
    }

    private func unregisterSystemPowerAndLockObservers() {
        let (sleepObs, lockObs): (NSObjectProtocol?, NSObjectProtocol?) = stateLock.withLock {
            let s = sleepObserver
            let l = screenLockObserver
            sleepObserver = nil
            screenLockObserver = nil
            return (s, l)
        }
        if let sleepObs {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObs)
        }
        if let lockObs {
            DistributedNotificationCenter.default().removeObserver(lockObs)
        }
    }

    private func handleSystemPauseTrigger(reason: String) {
        let shouldStop = stateLock.withLock { () -> Bool in
            guard stream != nil, !isStopping, !isHandlingSystemAutoStop else { return false }
            isHandlingSystemAutoStop = true
            return true
        }
        guard shouldStop else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.stop()
            self.stateLock.withLock {
                self.isHandlingSystemAutoStop = false
            }
            await MainActor.run {
                self.onAutoStoppedBySystem?(reason)
            }
        }
    }
}

// MARK: - 0.5 秒无损首尾快剪

enum QuickVideoTrimmer {
    static func trimVideo(
        at sourcePath: String,
        trimHeadSecs: Double,
        trimTailSecs: Double,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard FileManager.default.fileExists(atPath: srcURL.path) else {
            DispatchQueue.main.async {
                completion(.failure(NSError(domain: "ControlForge.Trimmer", code: 1, userInfo: [NSLocalizedDescriptionKey: "源视频文件不存在"])))
            }
            return
        }

        Task {
            do {
                let asset = AVURLAsset(url: srcURL)
                let duration = try await asset.load(.duration)
                let total = CMTimeGetSeconds(duration)
                guard total.isFinite, total > 0 else {
                    throw NSError(domain: "ControlForge.Trimmer", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法读取源视频时长"])
                }

                let startSec = max(0, trimHeadSecs)
                let endSec = total - max(0, trimTailSecs)
                let kept = endSec - startSec
                guard kept >= 0.5 else {
                    throw NSError(domain: "ControlForge.Trimmer", code: 3, userInfo: [NSLocalizedDescriptionKey: "裁剪后剩余时长不足 0.5 秒，无法完成快剪"])
                }

                let dir = srcURL.deletingLastPathComponent()
                let baseName = srcURL.deletingPathExtension().lastPathComponent
                let candidate = dir.appendingPathComponent("\(baseName)_剪辑.mp4")
                let outURL: URL
                if candidate.path == srcURL.path {
                    outURL = dir.appendingPathComponent("\(baseName)_剪辑_\(Int(Date().timeIntervalSince1970)).mp4")
                } else {
                    try? FileManager.default.removeItem(at: candidate)
                    outURL = candidate
                }

                guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
                    throw NSError(domain: "ControlForge.Trimmer", code: 4, userInfo: [NSLocalizedDescriptionKey: "系统不支持无损快剪导出"])
                }
                exporter.outputURL = outURL
                exporter.outputFileType = .mp4
                exporter.shouldOptimizeForNetworkUse = true
                exporter.timeRange = CMTimeRange(
                    start: CMTime(seconds: startSec, preferredTimescale: 600),
                    duration: CMTime(seconds: kept, preferredTimescale: 600)
                )

                await exporter.export()
                if exporter.status == .completed {
                    await MainActor.run { completion(.success(outURL.path)) }
                } else {
                    throw exporter.error ?? NSError(domain: "ControlForge.Trimmer", code: 5, userInfo: [NSLocalizedDescriptionKey: "快剪导出失败"])
                }
            } catch {
                await MainActor.run { completion(.failure(error)) }
            }
        }
    }
}
