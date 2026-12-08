import AppKit
import AVFoundation
import Combine
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import QuartzCore
@preconcurrency import Speech
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 公共导出工具与数据结构（供视频浮条与工坊共用）

/// 视频打码风格
enum VideoMaskStyle: String, CaseIterable, Identifiable {
    case mosaic = "马赛克"
    case blackout = "密文黑条"

    var id: String { rawValue }
}

/// 归一化视频隐私打码框（左上角原点，x/y/w/h 范围为 0...1）
struct VideoRedactionBox: Identifiable, Equatable {
    let id: UUID
    var rect: CGRect
    var style: VideoMaskStyle

    init(id: UUID = UUID(), rect: CGRect, style: VideoMaskStyle) {
        self.id = id
        self.rect = rect
        self.style = style
    }
}

/// 大片渐变背景预设
enum VideoBackdropPreset: String, CaseIterable, Identifiable {
    case none = "原片无背景"
    case midnightBlue = "极夜深蓝"
    case dawnPurple = "晨曦暮紫"
    case forestGreen = "森林青翠"
    case warmAmber = "暖阳琥珀"

    var id: String { rawValue }

    var gradientRGB: (start: (CGFloat, CGFloat, CGFloat), mid: (CGFloat, CGFloat, CGFloat), end: (CGFloat, CGFloat, CGFloat)) {
        switch self {
        case .none:
            return ((0.08, 0.09, 0.11), (0.08, 0.09, 0.11), (0.08, 0.09, 0.11))
        case .midnightBlue:
            return ((0.06, 0.10, 0.24), (0.11, 0.20, 0.42), (0.18, 0.30, 0.56))
        case .dawnPurple:
            return ((0.16, 0.10, 0.28), (0.34, 0.18, 0.44), (0.56, 0.26, 0.42))
        case .forestGreen:
            return ((0.05, 0.17, 0.16), (0.09, 0.31, 0.27), (0.16, 0.44, 0.35))
        case .warmAmber:
            return ((0.25, 0.13, 0.07), (0.48, 0.24, 0.10), (0.72, 0.40, 0.14))
        }
    }

    var swiftUIGradient: LinearGradient {
        let g = gradientRGB
        return LinearGradient(
            colors: [
                Color(red: g.start.0, green: g.start.1, blue: g.start.2),
                Color(red: g.mid.0, green: g.mid.1, blue: g.mid.2),
                Color(red: g.end.0, green: g.end.1, blue: g.end.2)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }
}

/// 导出格式
enum VideoExportFormat: String, CaseIterable, Identifiable {
    case mp4 = "高清 MP4"
    case gif = "极轻 GIF"

    var id: String { rawValue }
}

/// 离线识别或手动编辑的时间轴字幕条目（起止秒数为原片时间轴坐标）
struct VideoSubtitleCue: Identifiable, Equatable {
    let id: UUID
    var startSec: Double
    var endSec: Double
    var text: String

    init(id: UUID = UUID(), startSec: Double, endSec: Double, text: String) {
        self.id = id
        self.startSec = startSec
        self.endSec = endSec
        self.text = text
    }
}

/// 通道 B 解说文案显示模式
enum VideoNarrationMode: String, CaseIterable, Identifiable {
    case bottomSubtitle = "常驻底部字幕条"
    case introTitleCard = "片头 2 秒标题卡"

    var id: String { rawValue }
}

/// 纯苹果原生视频导出与剪贴板工具
enum VideoStudioExporter {
    /// 将真实文件 URL 写入系统剪贴板，支持在微信/飞书/访达直接 ⌘V 发送
    @discardableResult
    static func copyFileURLToPasteboard(path: String) -> Bool {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return false }
        let url = URL(fileURLWithPath: path)
        let pb = NSPasteboard.general
        pb.clearContents()
        return pb.writeObjects([url as NSURL])
    }

    /// 快速抽取视频有效封面帧（优先 0.2s 处，失败回退 0s）
    static func generateCoverThumbnail(for videoPath: String, maxSize: CGSize = CGSize(width: 240, height: 180)) -> NSImage? {
        guard FileManager.default.fileExists(atPath: videoPath) else { return nil }
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = maxSize
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)

        let preferredTime = CMTime(seconds: 0.2, preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: preferredTime, actualTime: nil) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return nil
    }

    /// 纯原生快速导出无限循环高清 GIF（输出至同目录 <原名>.gif，自动防重名）
    static func exportQuickGIF(
        from sourcePath: String,
        maxDurationSecs: Double = 15.0,
        fps: Int = 12,
        maxWidth: CGFloat = 720,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard FileManager.default.fileExists(atPath: sourcePath) else {
                DispatchQueue.main.async {
                    completion(.failure(makeError("源视频文件不存在")))
                }
                return
            }

            let sourceURL = URL(fileURLWithPath: sourcePath)
            let directory = sourceURL.deletingLastPathComponent()
            let baseName = sourceURL.deletingPathExtension().lastPathComponent
            let destURL = uniqueOutputURL(in: directory, baseName: baseName, ext: "gif")

            let asset = AVURLAsset(url: sourceURL)
            let rawDuration = CMTimeGetSeconds(asset.duration)
            let totalDuration = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 1.0
            let clipDuration = min(max(0.2, maxDurationSecs), totalDuration)
            let safeFPS = max(1, min(30, fps))
            let frameCount = max(1, Int(round(clipDuration * Double(safeFPS))))
            let delayTime = 1.0 / Double(safeFPS)

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxWidth, height: maxWidth * 2.0)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)

            guard let destination = CGImageDestinationCreateWithURL(
                destURL as CFURL,
                UTType.gif.identifier as CFString,
                frameCount,
                nil
            ) else {
                DispatchQueue.main.async {
                    completion(.failure(makeError("无法创建 GIF 目标文件")))
                }
                return
            }

            let fileProperties: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFLoopCount: 0
                ]
            ]
            CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

            let frameProperties: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delayTime,
                    kCGImagePropertyGIFUnclampedDelayTime: delayTime
                ]
            ]

            var addedFrames = 0
            for idx in 0..<frameCount {
                autoreleasepool {
                    let sec = (Double(idx) / Double(safeFPS))
                    let cmTime = CMTime(seconds: min(sec, max(0, totalDuration - 0.02)), preferredTimescale: 600)
                    if let cgImage = try? generator.copyCGImage(at: cmTime, actualTime: nil) {
                        CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
                        addedFrames += 1
                    }
                }
            }

            if addedFrames == 0 || !CGImageDestinationFinalize(destination) {
                try? FileManager.default.removeItem(at: destURL)
                DispatchQueue.main.async {
                    completion(.failure(makeError("GIF 编码失败或未提取到有效视频帧")))
                }
                return
            }

            DispatchQueue.main.async {
                completion(.success(destURL.path))
            }
        }
    }

    static func uniqueOutputURL(in directory: URL, baseName: String, ext: String) -> URL {
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)_\(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }

    static func makeError(_ message: String, code: Int = 1) -> NSError {
        NSError(domain: "ControlForge.VideoStudio", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - 纯原生 CoreImage 硬件加速合成器（MP4 导出与 GIF 导出共用）

private struct VideoRenderProfile {
    let trimStart: Double
    let speedRate: Double
    let redactionBoxes: [VideoRedactionBox]
    let backdrop: VideoBackdropPreset
    let enableRoundedShadow: Bool
    let subtitles: [VideoSubtitleCue]
    let narrationText: String
    let narrationMode: VideoNarrationMode
    let videoDisplaySize: CGSize
    let canvasSize: CGSize
    let videoFrameInCanvas: CGRect
    let cornerRadius: CGFloat
}

/// 线程安全原子取消标记（供后台 GIF 逐帧循环无阻塞读取）
private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func setCancelled(_ value: Bool) {
        lock.lock()
        flag = value
        lock.unlock()
    }
}

/// 线程安全的核心图像合成器，内置渐变背景、圆角蒙版与字幕纹理缓存
private final class VideoFrameCompositor: @unchecked Sendable {
    let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: true])
    private let profile: VideoRenderProfile
    private let lock = NSLock()
    private var cachedBackdropWithShadow: CIImage?
    private var cachedRoundedMask: CIImage?
    private var overlayCache: [String: CIImage] = [:]

    init(profile: VideoRenderProfile) {
        self.profile = profile
    }

    /// 渲染单帧：支持原始尺寸输入并统一完成打码、圆角阴影渐变包装及字幕/标题卡合成
    func compose(sourceFrame: CIImage, outputSec: Double) -> CIImage {
        let srcExt = sourceFrame.extent
        let zeroed = sourceFrame.transformed(by: CGAffineTransform(translationX: -srcExt.origin.x, y: -srcExt.origin.y))
        let targetVideoSize = profile.videoDisplaySize
        let sx = targetVideoSize.width / max(1, srcExt.width)
        let sy = targetVideoSize.height / max(1, srcExt.height)

        var videoImg = zeroed
        if abs(sx - 1.0) > 0.001 || abs(sy - 1.0) > 0.001 {
            videoImg = videoImg.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        let videoBounds = CGRect(origin: .zero, size: targetVideoSize)
        videoImg = videoImg.cropped(to: videoBounds)

        // 1. 视频隐私打码层（严格转换 CoreImage 底部原点坐标）
        if !profile.redactionBoxes.isEmpty {
            var pixellated: CIImage?
            if profile.redactionBoxes.contains(where: { $0.style == .mosaic }),
               let filter = CIFilter(name: "CIPixellate") {
                filter.setValue(videoImg.clampedToExtent(), forKey: kCIInputImageKey)
                filter.setValue(max(12.0, round(targetVideoSize.width * 0.022)), forKey: kCIInputScaleKey)
                pixellated = filter.outputImage?.cropped(to: videoBounds)
            }

            for box in profile.redactionBoxes {
                let ciY = 1.0 - (box.rect.origin.y + box.rect.height)
                let pxRect = CGRect(
                    x: box.rect.origin.x * targetVideoSize.width,
                    y: ciY * targetVideoSize.height,
                    width: box.rect.width * targetVideoSize.width,
                    height: box.rect.height * targetVideoSize.height
                ).intersection(videoBounds)
                guard pxRect.width >= 2, pxRect.height >= 2 else { continue }

                switch box.style {
                case .mosaic:
                    if let pix = pixellated {
                        videoImg = pix.cropped(to: pxRect).composited(over: videoImg)
                    } else {
                        let fallback = CIImage(color: CIColor(red: 0.2, green: 0.22, blue: 0.25, alpha: 1.0)).cropped(to: pxRect)
                        videoImg = fallback.composited(over: videoImg)
                    }
                case .blackout:
                    let black = CIImage(color: CIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)).cropped(to: pxRect)
                    videoImg = black.composited(over: videoImg)
                }
            }
        }

        // 2. 大片渐变圆角背景包装
        let canvasBounds = CGRect(origin: .zero, size: profile.canvasSize)
        var canvas: CIImage
        if profile.backdrop != .none || profile.enableRoundedShadow {
            let vRect = profile.videoFrameInCanvas
            let translatedVideo = videoImg.transformed(by: CGAffineTransform(translationX: vRect.origin.x, y: vRect.origin.y))
            let bg = backdropAndShadowImage()
            if profile.enableRoundedShadow, let blend = CIFilter(name: "CIBlendWithAlphaMask") {
                blend.setValue(translatedVideo, forKey: kCIInputImageKey)
                blend.setValue(bg, forKey: kCIInputBackgroundImageKey)
                blend.setValue(roundedMaskImage(), forKey: kCIInputMaskImageKey)
                canvas = blend.outputImage?.cropped(to: canvasBounds) ?? translatedVideo.composited(over: bg)
            } else {
                canvas = translatedVideo.composited(over: bg).cropped(to: canvasBounds)
            }
        } else {
            canvas = videoImg.cropped(to: canvasBounds)
        }

        // 3. 字幕与片头 2 秒标题卡叠加（按换算后的原片时间匹配语音识别字幕）
        let sourceSec = profile.trimStart + outputSec * profile.speedRate
        let activeCue = profile.subtitles.first { cue in
            let text = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !text.isEmpty && sourceSec >= cue.startSec && sourceSec <= cue.endSec
        }?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let trimmedNarration = profile.narrationText.trimmingCharacters(in: .whitespacesAndNewlines)
        let showBottomNarration = profile.narrationMode == .bottomSubtitle && !trimmedNarration.isEmpty
        let showIntroCard = profile.narrationMode == .introTitleCard && !trimmedNarration.isEmpty && outputSec <= 2.0

        if !activeCue.isEmpty {
            let bottomOffset: CGFloat = showBottomNarration ? 0.14 : 0.055
            if let overlay = subtitleOverlayImage(text: activeCue, bottomRatio: bottomOffset, isTitleCard: false) {
                canvas = overlay.composited(over: canvas)
            }
        }

        if showBottomNarration {
            if let overlay = subtitleOverlayImage(text: trimmedNarration, bottomRatio: 0.045, isTitleCard: false) {
                canvas = overlay.composited(over: canvas)
            }
        }

        if showIntroCard {
            if let overlay = subtitleOverlayImage(text: trimmedNarration, bottomRatio: 0.5, isTitleCard: true) {
                canvas = overlay.composited(over: canvas)
            }
        }

        return canvas.cropped(to: canvasBounds)
    }

    private func backdropAndShadowImage() -> CIImage {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedBackdropWithShadow { return cached }

        let size = profile.canvasSize
        let w = Int(size.width)
        let h = Int(size.height)
        let ciImage = renderCGImageToCIImage(width: w, height: h) { ctx in
            let grad = profile.backdrop.gradientRGB
            let colors = [
                CGColor(srgbRed: grad.start.0, green: grad.start.1, blue: grad.start.2, alpha: 1),
                CGColor(srgbRed: grad.mid.0, green: grad.mid.1, blue: grad.mid.2, alpha: 1),
                CGColor(srgbRed: grad.end.0, green: grad.end.1, blue: grad.end.2, alpha: 1)
            ] as CFArray
            if let cgGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1]) {
                ctx.drawLinearGradient(
                    cgGrad,
                    start: CGPoint(x: 0, y: size.height),
                    end: CGPoint(x: size.width, y: 0),
                    options: []
                )
            }

            if profile.enableRoundedShadow {
                let vRect = profile.videoFrameInCanvas
                let path = CGPath(roundedRect: vRect, cornerWidth: profile.cornerRadius, cornerHeight: profile.cornerRadius, transform: nil)
                ctx.saveGState()
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -round(size.height * 0.014)),
                    blur: round(min(size.width, size.height) * 0.036),
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.52)
                )
                ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
                ctx.addPath(path)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }
        cachedBackdropWithShadow = ciImage
        return ciImage
    }

    private func roundedMaskImage() -> CIImage {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedRoundedMask { return cached }

        let size = profile.canvasSize
        let ciImage = renderCGImageToCIImage(width: Int(size.width), height: Int(size.height)) { ctx in
            ctx.clear(CGRect(origin: .zero, size: size))
            let vRect = profile.videoFrameInCanvas
            let path = CGPath(roundedRect: vRect, cornerWidth: profile.cornerRadius, cornerHeight: profile.cornerRadius, transform: nil)
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.addPath(path)
            ctx.fillPath()
        }
        cachedRoundedMask = ciImage
        return ciImage
    }

    private func subtitleOverlayImage(text: String, bottomRatio: CGFloat, isTitleCard: Bool) -> CIImage? {
        let key = "\(isTitleCard ? "T" : "S")|\(String(format: "%.3f", bottomRatio))|\(text)"
        lock.lock()
        if let cached = overlayCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let size = profile.canvasSize
        let scale = max(0.65, min(size.width / 1080.0, 1.8))
        let ciImage = renderCGImageToCIImage(width: Int(size.width), height: Int(size.height)) { ctx in
            ctx.clear(CGRect(origin: .zero, size: size))
            let nsGraphics = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsGraphics

            let para = NSMutableParagraphStyle()
            para.alignment = .center
            para.lineSpacing = round(5 * scale)

            let fontSize = isTitleCard ? round(40 * scale) : round(28 * scale)
            let font = NSFont.systemFont(ofSize: fontSize, weight: isTitleCard ? .bold : .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white,
                .paragraphStyle: para
            ]

            let maxTextWidth = max(180, size.width * (isTitleCard ? 0.72 : 0.80))
            let measured = (text as NSString).boundingRect(
                with: NSSize(width: maxTextWidth, height: size.height * 0.45),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )

            let padX = isTitleCard ? round(34 * scale) : round(22 * scale)
            let padY = isTitleCard ? round(20 * scale) : round(10 * scale)
            let pillW = min(size.width * 0.92, ceil(measured.width) + padX * 2)
            let pillH = ceil(measured.height) + padY * 2
            let pillX = (size.width - pillW) / 2.0
            let pillY = isTitleCard
                ? (size.height - pillH) / 2.0
                : max(round(14 * scale), size.height * bottomRatio)
            let pillRect = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)
            let corner = isTitleCard ? round(18 * scale) : round(12 * scale)

            let bgAlpha: CGFloat = isTitleCard ? 0.80 : 0.72
            NSColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: bgAlpha).setFill()
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: corner, yRadius: corner)
            pillPath.fill()

            NSColor.white.withAlphaComponent(isTitleCard ? 0.28 : 0.16).setStroke()
            pillPath.lineWidth = max(1.0, round(1.5 * scale))
            pillPath.stroke()

            let textRect = NSRect(
                x: pillX + padX,
                y: pillY + padY - round(1 * scale),
                width: pillW - padX * 2,
                height: ceil(measured.height) + 4
            )
            (text as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)

            NSGraphicsContext.restoreGraphicsState()
        }

        lock.lock()
        if overlayCache.count > 48 {
            overlayCache.removeAll()
        }
        overlayCache[key] = ciImage
        lock.unlock()
        return ciImage
    }

    private func renderCGImageToCIImage(width: Int, height: Int, draw: (CGContext) -> Void) -> CIImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: max(2, width),
            height: max(2, height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }
        draw(ctx)
        guard let cg = ctx.makeImage() else {
            return CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return CIImage(cgImage: cg)
    }
}

// MARK: - 独立窗口控制器（零后台残留与零内存泄漏）

@MainActor
final class VideoStudioController {
    private var window: NSWindow?
    private var viewModel: VideoStudioViewModel?
    private var windowDelegate: StudioWindowDelegate?

    func open(
        videoPath: String,
        saveDirectory: String,
        onExported: @escaping (_ savedPath: String, _ isGIF: Bool, _ addToBasket: Bool) -> Void
    ) {
        close()
        guard FileManager.default.fileExists(atPath: videoPath) else { return }

        let vm = VideoStudioViewModel(
            videoPath: videoPath,
            saveDirectory: saveDirectory,
            onExported: { [weak self] savedPath, isGIF, addToBasket in
                onExported(savedPath, isGIF, addToBasket)
                self?.close()
            },
            onCloseRequested: { [weak self] in
                self?.close()
            }
        )
        viewModel = vm

        let rootView = VideoStudioRootView(vm: vm)
        let hostingController = NSHostingController(rootView: rootView)
        let win = NSWindow(contentViewController: hostingController)
        win.title = "棱影 PrismCap · 极速视频工坊"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.isMovableByWindowBackground = false
        win.minSize = NSSize(width: 760, height: 540)
        win.setContentSize(NSSize(width: 900, height: 640))
        win.center()

        let delegate = StudioWindowDelegate { [weak self] in
            self?.performCleanupOnClose()
        }
        win.delegate = delegate
        windowDelegate = delegate
        window = win

        vm.attachWindow(win)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        let win = window
        performCleanupOnClose()
        win?.orderOut(nil)
        win?.close()
    }

    private func performCleanupOnClose() {
        viewModel?.teardown()
        viewModel = nil
        window?.delegate = nil
        window?.contentViewController = nil
        windowDelegate = nil
        window = nil
    }

    private final class StudioWindowDelegate: NSObject, NSWindowDelegate {
        private var onWillClose: (() -> Void)?

        init(onWillClose: @escaping () -> Void) {
            self.onWillClose = onWillClose
        }

        func windowWillClose(_ notification: Notification) {
            let callback = onWillClose
            onWillClose = nil
            callback?()
        }
    }
}

// MARK: - 工坊核心状态与导出引擎

@MainActor
private final class VideoStudioViewModel: ObservableObject {
    let videoPath: String
    let videoURL: URL
    let saveDirectory: String
    let onExported: (_ savedPath: String, _ isGIF: Bool, _ addToBasket: Bool) -> Void
    let onCloseRequested: () -> Void

    let player: AVPlayer
    let speech = OnDemandSpeechRecognizer()

    @Published var durationSec: Double = 1.0
    @Published var naturalSize: CGSize = CGSize(width: 1280, height: 720)
    @Published var hasAudioTrack: Bool = false
    @Published var filmstripThumbs: [NSImage] = []

    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0.0

    @Published var trimStart: Double = 0.0
    @Published var trimEnd: Double = 1.0
    @Published var speedRate: Double = 1.0
    @Published var isMuted: Bool = false
    @Published var audioGain: Float = 1.0

    @Published var backdrop: VideoBackdropPreset = .none
    @Published var enableRoundedShadow: Bool = true
    @Published var isRedactingMode: Bool = false
    @Published var maskStyle: VideoMaskStyle = .mosaic
    @Published var redactionBoxes: [VideoRedactionBox] = []
    @Published var draftBox: VideoRedactionBox?

    @Published var subtitles: [VideoSubtitleCue] = []
    @Published var isTranscribingAudio: Bool = false
    @Published var transcribeHint: String = "点击下方按钮离线识别原声，或手动/口播添加字幕"

    @Published var narrationText: String = ""
    @Published var narrationMode: VideoNarrationMode = .bottomSubtitle

    @Published var exportFormat: VideoExportFormat = .mp4
    @Published var addToBasket: Bool = false
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0.0
    @Published var exportStatus: String = "就绪"

    private weak var hostWindow: NSWindow?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var speechCancellable: AnyCancellable?
    private var isTornDown: Bool = false
    private let gifCancelFlag = AtomicCancelFlag()
    private var activeExportSession: AVAssetExportSession?
    private var exportProgressTimer: DispatchSourceTimer?
    private var tempAudioExportSession: AVAssetExportSession?

    init(
        videoPath: String,
        saveDirectory: String,
        onExported: @escaping (_ savedPath: String, _ isGIF: Bool, _ addToBasket: Bool) -> Void,
        onCloseRequested: @escaping () -> Void
    ) {
        self.videoPath = videoPath
        self.videoURL = URL(fileURLWithPath: videoPath)
        self.saveDirectory = saveDirectory
        self.onExported = onExported
        self.onCloseRequested = onCloseRequested

        let item = AVPlayerItem(url: self.videoURL)
        self.player = AVPlayer(playerItem: item)
        self.speech.statusHint = "点击右侧「口播」按钮说话，自动转中文解说或标题"

        self.speechCancellable = speech.$transcript
            .dropFirst()
            .sink { [weak self] newText in
                guard let self, !self.isTornDown else { return }
                self.narrationText = newText
            }

        loadVideoMetadataAndFilmstrip()
        installPlayerObservers()
    }

    func attachWindow(_ window: NSWindow) {
        hostWindow = window
        installKeyboardMonitor()
    }

    /// 彻底清理播放器、时间观察者、键盘监听、口播麦克风与后台任务，确保 0 残留 0 泄漏
    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        gifCancelFlag.setCancelled(true)

        player.pause()
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        player.replaceCurrentItem(with: nil)

        speech.stopListening()
        speechCancellable?.cancel()
        speechCancellable = nil

        exportProgressTimer?.cancel()
        exportProgressTimer = nil
        activeExportSession?.cancelExport()
        activeExportSession = nil
        tempAudioExportSession?.cancelExport()
        tempAudioExportSession = nil
    }

    // MARK: - 元数据与胶片缩略图加载

    private func loadVideoMetadataAndFilmstrip() {
        let asset = AVURLAsset(url: videoURL)
        let rawDuration = CMTimeGetSeconds(asset.duration)
        let safeDuration = (rawDuration.isFinite && rawDuration > 0.1) ? rawDuration : 1.0
        durationSec = safeDuration
        trimStart = 0.0
        trimEnd = safeDuration

        if let vTrack = asset.tracks(withMediaType: .video).first {
            let transformed = vTrack.naturalSize.applying(vTrack.preferredTransform)
            let w = max(64, abs(transformed.width))
            let h = max(64, abs(transformed.height))
            naturalSize = CGSize(width: w, height: h)
        }
        hasAudioTrack = !asset.tracks(withMediaType: .audio).isEmpty

        let url = videoURL
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let bgAsset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: bgAsset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 160, height: 120)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)

            var thumbs: [NSImage] = []
            let count = 10
            for idx in 0..<count {
                let ratio = Double(idx) / Double(max(1, count - 1))
                let t = min(max(0, ratio * safeDuration), max(0, safeDuration - 0.02))
                if let cg = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) {
                    thumbs.append(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)))
                }
            }
            DispatchQueue.main.async {
                guard let self, !self.isTornDown else { return }
                self.filmstripThumbs = thumbs
            }
        }
    }

    private func installPlayerObservers() {
        let interval = CMTime(seconds: 0.04, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                let sec = CMTimeGetSeconds(time)
                guard sec.isFinite else { return }
                self.currentTime = sec
                if self.isPlaying && sec >= self.trimEnd - 0.02 {
                    self.pause()
                    self.seek(to: self.trimStart)
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                self.isPlaying = false
                self.seek(to: self.trimStart)
            }
        }
    }

    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isTornDown else { return event }
            guard let win = self.hostWindow, win.isKeyWindow, event.window === win else { return event }
            if event.keyCode == 49 {
                if win.firstResponder is NSTextView {
                    return event
                }
                self.togglePlayPause()
                return nil
            }
            return event
        }
    }

    // MARK: - 播放与时间轴交互

    var videoAspectRatio: CGFloat {
        max(0.2, naturalSize.width / max(1, naturalSize.height))
    }

    var trimmedDurationSec: Double {
        max(0.1, trimEnd - trimStart)
    }

    var finalOutputDurationSec: Double {
        trimmedDurationSec / max(0.25, speedRate)
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func play() {
        if currentTime < trimStart || currentTime >= trimEnd - 0.05 {
            seek(to: trimStart)
        }
        applyPlayerAudioSettings()
        player.play()
        player.rate = Float(speedRate)
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(to seconds: Double) {
        let clamped = min(max(0, seconds), durationSec)
        currentTime = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    func jumpToTrimStartAndPlay() {
        seek(to: trimStart)
        play()
    }

    func smartTrimEndsOneSecond() {
        guard durationSec > 2.4 else {
            exportStatus = "视频总长不足 2.4 秒，暂不支持自动去头尾各 1s"
            return
        }
        trimStart = 1.0
        trimEnd = max(1.2, durationSec - 1.0)
        seek(to: trimStart)
        exportStatus = "已智能裁去片头片尾各 1.0 秒"
    }

    func resetFullTrim() {
        trimStart = 0.0
        trimEnd = durationSec
        seek(to: 0.0)
        exportStatus = "已还原全片时长"
    }

    func adjustTrimStart(delta: Double) {
        let next = min(max(0.0, trimStart + delta), max(0.0, trimEnd - 0.2))
        trimStart = (next * 10).rounded() / 10.0
        if currentTime < trimStart { seek(to: trimStart) }
    }

    func adjustTrimEnd(delta: Double) {
        let next = max(min(durationSec, trimEnd + delta), min(durationSec, trimStart + 0.2))
        trimEnd = (next * 10).rounded() / 10.0
        if currentTime > trimEnd { seek(to: trimEnd) }
    }

    func updateSpeedRate(_ rate: Double) {
        speedRate = rate
        if isPlaying {
            player.rate = Float(rate)
        }
    }

    func applyPlayerAudioSettings() {
        player.isMuted = isMuted
        player.volume = min(1.0, max(0.0, audioGain))
        guard let item = player.currentItem else { return }
        if audioGain > 1.01 && !isMuted, let audioTrack = item.asset.tracks(withMediaType: .audio).first {
            let params = AVMutableAudioMixInputParameters(track: audioTrack)
            params.setVolume(audioGain, at: .zero)
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            item.audioMix = mix
        } else {
            item.audioMix = nil
        }
    }

    // MARK: - 字幕展示与双通道生成

    var activePreviewSubtitleText: String {
        let matched = subtitles.first { cue in
            let txt = cue.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !txt.isEmpty && currentTime >= cue.startSec && currentTime <= cue.endSec
        }?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return matched ?? ""
    }

    var shouldShowIntroTitleCardInPreview: Bool {
        let txt = narrationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard narrationMode == .introTitleCard, !txt.isEmpty else { return false }
        let elapsedOut = max(0, currentTime - trimStart) / max(0.25, speedRate)
        return currentTime >= trimStart && elapsedOut <= 2.0
    }

    var shouldShowBottomNarrationInPreview: Bool {
        narrationMode == .bottomSubtitle && !narrationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func toggleNarrationSpeech() {
        if !speech.isListening {
            speech.transcript = narrationText
        }
        speech.toggleListening()
    }

    func addManualSubtitleCue() {
        let start = (min(max(trimStart, currentTime), max(trimStart, trimEnd - 0.5)) * 10).rounded() / 10.0
        let end = (min(durationSec, start + 2.5) * 10).rounded() / 10.0
        subtitles.append(VideoSubtitleCue(startSec: start, endSec: end, text: "新字幕内容"))
        subtitles.sort { $0.startSec < $1.startSec }
    }

    func removeSubtitleCue(id: UUID) {
        subtitles.removeAll { $0.id == id }
    }

    /// 通道 A：提取音轨并使用苹果离线 SFSpeechURLRecognitionRequest 自动按停顿切片转写中文字幕
    func transcribeVideoAudioToSubtitles() {
        guard !isTranscribingAudio else { return }
        let asset = AVURLAsset(url: videoURL)
        guard !asset.tracks(withMediaType: .audio).isEmpty else {
            transcribeHint = "原视频无音轨，可直接手打或口播添加解说字幕"
            return
        }

        isTranscribingAudio = true
        transcribeHint = "正在请求语音识别权限…"

        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self, !self.isTornDown else { return }
                guard status == .authorized else {
                    self.isTranscribingAudio = false
                    self.transcribeHint = "未授予语音识别权限，仍可手动添加或编辑字幕"
                    return
                }
                self.extractM4AAndRecognize(asset: asset)
            }
        }
    }

    private func extractM4AAndRecognize(asset: AVURLAsset) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), recognizer.isAvailable else {
            isTranscribingAudio = false
            transcribeHint = "系统中文离线语音识别引擎暂不可用"
            return
        }

        let tempM4A = FileManager.default.temporaryDirectory
            .appendingPathComponent("cf_vs_audio_\(UUID().uuidString).m4a")

        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            isTranscribingAudio = false
            transcribeHint = "无法创建音频提取会话"
            return
        }

        transcribeHint = "正在提取原片音轨…"
        exportSession.outputURL = tempM4A
        exportSession.outputFileType = .m4a
        tempAudioExportSession = exportSession

        exportSession.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                guard let self, !self.isTornDown, let session = self.tempAudioExportSession else {
                    try? FileManager.default.removeItem(at: tempM4A)
                    return
                }
                self.tempAudioExportSession = nil
                guard session.status == .completed else {
                    try? FileManager.default.removeItem(at: tempM4A)
                    self.isTranscribingAudio = false
                    self.transcribeHint = "音轨提取失败：\(session.error?.localizedDescription ?? "未知原因")"
                    return
                }

                guard let activeRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
                      activeRecognizer.isAvailable else {
                    try? FileManager.default.removeItem(at: tempM4A)
                    self.isTranscribingAudio = false
                    self.transcribeHint = "系统中文离线语音识别引擎暂不可用"
                    return
                }

                self.transcribeHint = activeRecognizer.supportsOnDeviceRecognition
                    ? "正在纯离线识别原声字幕…"
                    : "正在识别原声字幕…"

                let req = SFSpeechURLRecognitionRequest(url: tempM4A)
                req.shouldReportPartialResults = false
                if activeRecognizer.supportsOnDeviceRecognition {
                    req.requiresOnDeviceRecognition = true
                }

                activeRecognizer.recognitionTask(with: req) { [weak self] result, error in
                    DispatchQueue.main.async {
                        guard let self, !self.isTornDown else {
                            try? FileManager.default.removeItem(at: tempM4A)
                            return
                        }
                        if let result, result.isFinal {
                            let cues = Self.buildSubtitleCues(from: result.bestTranscription)
                            try? FileManager.default.removeItem(at: tempM4A)
                            self.isTranscribingAudio = false
                            if cues.isEmpty {
                                self.transcribeHint = "未识别到清晰人声，可点击「+ 手动添一句」"
                            } else {
                                self.subtitles = cues
                                self.transcribeHint = "已识别 \(cues.count) 条字幕，可直接修改时间与文字"
                            }
                        } else if let error {
                            try? FileManager.default.removeItem(at: tempM4A)
                            self.isTranscribingAudio = false
                            self.transcribeHint = "识别结束：\(error.localizedDescription)"
                        }
                    }
                }
            }
        }
    }

    /// 按停顿 >0.45s 或长度超过 16 字切分中文字幕条目
    private static func buildSubtitleCues(from transcription: SFTranscription) -> [VideoSubtitleCue] {
        let segments = transcription.segments
        if segments.isEmpty {
            let raw = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? [] : [VideoSubtitleCue(startSec: 0.0, endSec: 3.0, text: raw)]
        }

        var result: [VideoSubtitleCue] = []
        var bufText = ""
        var bufStart = segments[0].timestamp
        var bufEnd = segments[0].timestamp + max(0.3, segments[0].duration)

        for seg in segments {
            let piece = seg.substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            let segStart = seg.timestamp
            let segEnd = seg.timestamp + max(0.25, seg.duration)
            let gap = segStart - bufEnd

            if !bufText.isEmpty && (gap > 0.45 || (bufText.count + piece.count) > 16) {
                result.append(VideoSubtitleCue(
                    startSec: (bufStart * 10).rounded() / 10.0,
                    endSec: (max(bufStart + 0.4, bufEnd) * 10).rounded() / 10.0,
                    text: bufText
                ))
                bufText = piece
                bufStart = segStart
                bufEnd = segEnd
            } else {
                bufText += piece
                bufEnd = max(bufEnd, segEnd)
            }
        }

        if !bufText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            result.append(VideoSubtitleCue(
                startSec: (bufStart * 10).rounded() / 10.0,
                endSec: (max(bufStart + 0.5, bufEnd) * 10).rounded() / 10.0,
                text: bufText
            ))
        }
        return result
    }

    // MARK: - 打码操作

    func undoLastRedaction() {
        guard !redactionBoxes.isEmpty else { return }
        redactionBoxes.removeLast()
    }

    func clearAllRedactions() {
        redactionBoxes.removeAll()
    }

    // MARK: - 零故障导出调度（直切 / 全特效 MP4 / 全特效 GIF）

    func startExport() {
        guard !isExporting else { return }
        pause()
        speech.stopListening()
        gifCancelFlag.setCancelled(false)
        isExporting = true
        exportProgress = 0.02

        let saveDirURL = URL(fileURLWithPath: saveDirectory)
        try? FileManager.default.createDirectory(at: saveDirURL, withIntermediateDirectories: true)
        let baseName = videoURL.deletingPathExtension().lastPathComponent + "_工坊"

        if exportFormat == .gif {
            let destURL = VideoStudioExporter.uniqueOutputURL(in: saveDirURL, baseName: baseName, ext: "gif")
            exportStatus = "正在硬件渲染并打包 GIF…"
            exportStudioGIF(to: destURL)
            return
        }

        let destURL = VideoStudioExporter.uniqueOutputURL(in: saveDirURL, baseName: baseName, ext: "mp4")
        let canPassthrough =
            backdrop == .none &&
            !enableRoundedShadow &&
            redactionBoxes.isEmpty &&
            subtitles.isEmpty &&
            narrationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            abs(speedRate - 1.0) < 0.001 &&
            !isMuted &&
            abs(audioGain - 1.0) < 0.01

        if canPassthrough {
            exportStatus = "正在极速无损直切 MP4…"
            exportPassthroughMP4(to: destURL)
        } else {
            exportStatus = "正在硬件加速合成特效 MP4…"
            exportEffectsMP4(to: destURL)
        }
    }

    func cancelExport() {
        gifCancelFlag.setCancelled(true)
        exportProgressTimer?.cancel()
        exportProgressTimer = nil
        activeExportSession?.cancelExport()
        activeExportSession = nil
        isExporting = false
        exportProgress = 0.0
        exportStatus = "已取消导出"
    }

    private func buildRenderProfile(maxVideoWidth: CGFloat) -> VideoRenderProfile {
        let baseW = max(64, naturalSize.width)
        let baseH = max(64, naturalSize.height)
        let scale = baseW > maxVideoWidth ? (maxVideoWidth / baseW) : 1.0
        let vW = makeEven(baseW * scale)
        let vH = makeEven(baseH * scale)
        let videoDisplaySize = CGSize(width: vW, height: vH)

        let hasWrapper = (backdrop != .none || enableRoundedShadow)
        let pad = hasWrapper ? makeEven(min(vW, vH) * 0.065) : 0
        let canvasW = makeEven(vW + pad * 2)
        let canvasH = makeEven(vH + pad * 2)
        let videoFrame = CGRect(x: pad, y: pad, width: vW, height: vH)
        let corner = enableRoundedShadow ? round(min(vW, vH) * 0.026) : 0

        return VideoRenderProfile(
            trimStart: trimStart,
            speedRate: speedRate,
            redactionBoxes: redactionBoxes,
            backdrop: backdrop,
            enableRoundedShadow: enableRoundedShadow,
            subtitles: subtitles,
            narrationText: narrationText,
            narrationMode: narrationMode,
            videoDisplaySize: videoDisplaySize,
            canvasSize: CGSize(width: canvasW, height: canvasH),
            videoFrameInCanvas: videoFrame,
            cornerRadius: corner
        )
    }

    private func makeEven(_ value: CGFloat) -> CGFloat {
        let iv = max(2, Int(round(value)))
        return CGFloat(iv & ~1)
    }

    private func exportPassthroughMP4(to destURL: URL) {
        let asset = AVURLAsset(url: videoURL)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            finishExportWithFailure("无法创建无损直切导出会话")
            return
        }
        let startCM = CMTime(seconds: trimStart, preferredTimescale: 600)
        let endCM = CMTime(seconds: trimEnd, preferredTimescale: 600)
        session.timeRange = CMTimeRange(start: startCM, end: endCM)
        session.outputURL = destURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        runExportSession(session, destURL: destURL, isGIF: false)
    }

    private func exportEffectsMP4(to destURL: URL) {
        let asset = AVURLAsset(url: videoURL)
        guard let srcVideo = asset.tracks(withMediaType: .video).first else {
            finishExportWithFailure("原视频缺少视频轨道")
            return
        }

        let comp = AVMutableComposition()
        guard let compVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            finishExportWithFailure("无法创建合成视频轨道")
            return
        }
        compVideo.preferredTransform = srcVideo.preferredTransform

        let startCM = CMTime(seconds: trimStart, preferredTimescale: 600)
        let durationCM = CMTime(seconds: max(0.1, trimEnd - trimStart), preferredTimescale: 600)
        let clipRange = CMTimeRange(start: startCM, duration: durationCM)

        do {
            try compVideo.insertTimeRange(clipRange, of: srcVideo, at: .zero)
        } catch {
            finishExportWithFailure("写入视频片段失败：\(error.localizedDescription)")
            return
        }

        var compAudioTrack: AVMutableCompositionTrack?
        if !isMuted, let srcAudio = asset.tracks(withMediaType: .audio).first,
           let cAudio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? cAudio.insertTimeRange(clipRange, of: srcAudio, at: .zero)
            compAudioTrack = cAudio
        }

        if abs(speedRate - 1.0) > 0.001 {
            let scaledSeconds = max(0.1, durationCM.seconds / speedRate)
            let scaledDuration = CMTime(seconds: scaledSeconds, preferredTimescale: 600)
            comp.scaleTimeRange(CMTimeRange(start: .zero, duration: durationCM), toDuration: scaledDuration)
        }

        let profile = buildRenderProfile(maxVideoWidth: 1920)
        let compositor = VideoFrameCompositor(profile: profile)

        let videoComp = AVMutableVideoComposition(asset: comp) { request in
            let outputSec = request.compositionTime.seconds
            let composed = compositor.compose(sourceFrame: request.sourceImage, outputSec: outputSec)
            request.finish(with: composed, context: compositor.ciContext)
        }
        videoComp.renderSize = profile.canvasSize

        let nominalFPS = srcVideo.nominalFrameRate > 5 ? min(60, Double(srcVideo.nominalFrameRate)) : 30.0
        videoComp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(15, Int32(round(nominalFPS)))))

        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
            finishExportWithFailure("无法创建硬件加速导出会话")
            return
        }
        session.videoComposition = videoComp
        session.outputURL = destURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        if let audioTrack = compAudioTrack, abs(audioGain - 1.0) > 0.01 {
            let params = AVMutableAudioMixInputParameters(track: audioTrack)
            params.setVolume(audioGain, at: .zero)
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            session.audioMix = mix
        }

        runExportSession(session, destURL: destURL, isGIF: false)
    }

    private func runExportSession(_ session: AVAssetExportSession, destURL: URL, isGIF: Bool) {
        activeExportSession = session
        startProgressPolling(session: session)

        session.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.exportProgressTimer?.cancel()
                self.exportProgressTimer = nil
                let completedSession = self.activeExportSession
                self.activeExportSession = nil

                if self.gifCancelFlag.isCancelled || self.isTornDown || completedSession?.status == .cancelled {
                    try? FileManager.default.removeItem(at: destURL)
                    self.isExporting = false
                    self.exportStatus = "已取消导出"
                    return
                }

                if completedSession?.status == .completed {
                    self.exportProgress = 1.0
                    self.isExporting = false
                    _ = VideoStudioExporter.copyFileURLToPasteboard(path: destURL.path)
                    self.exportStatus = "导出并复制完成"
                    self.onExported(destURL.path, isGIF, self.addToBasket)
                } else {
                    try? FileManager.default.removeItem(at: destURL)
                    self.finishExportWithFailure(completedSession?.error?.localizedDescription ?? "导出失败")
                }
            }
        }
    }

    private func startProgressPolling(session: AVAssetExportSession) {
        exportProgressTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self, weak session] in
            guard let self, let session, !self.isTornDown else { return }
            self.exportProgress = Double(session.progress)
        }
        timer.resume()
        exportProgressTimer = timer
    }

    private func exportStudioGIF(to destURL: URL) {
        let profile = buildRenderProfile(maxVideoWidth: 720)
        let compositor = VideoFrameCompositor(profile: profile)
        let sourceURL = videoURL
        let trimS = trimStart
        let trimE = trimEnd
        let speed = speedRate
        let shouldAddToBasket = addToBasket
        let cancelFlag = gifCancelFlag

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let asset = AVURLAsset(url: sourceURL)
            let clippedOutputSecs = min(15.0, max(0.2, (trimE - trimS) / max(0.25, speed)))
            let fps = 12
            let frameCount = max(1, Int(round(clippedOutputSecs * Double(fps))))
            let delayTime = 1.0 / Double(fps)

            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: profile.videoDisplaySize.width, height: profile.videoDisplaySize.height * 1.5)
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.04, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.04, preferredTimescale: 600)

            guard let destination = CGImageDestinationCreateWithURL(
                destURL as CFURL,
                UTType.gif.identifier as CFString,
                frameCount,
                nil
            ) else {
                DispatchQueue.main.async {
                    self?.finishExportWithFailure("无法创建 GIF 文件")
                }
                return
            }

            CGImageDestinationSetProperties(
                destination,
                [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
            )
            let frameProps = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delayTime,
                    kCGImagePropertyGIFUnclampedDelayTime: delayTime
                ]
            ] as CFDictionary

            var written = 0
            for idx in 0..<frameCount {
                if cancelFlag.isCancelled {
                    try? FileManager.default.removeItem(at: destURL)
                    return
                }

                autoreleasepool {
                    let outSec = Double(idx) / Double(fps)
                    let srcSec = min(trimE - 0.01, trimS + outSec * speed)
                    let cmTime = CMTime(seconds: max(0, srcSec), preferredTimescale: 600)
                    if let rawCG = try? generator.copyCGImage(at: cmTime, actualTime: nil) {
                        let ciIn = CIImage(cgImage: rawCG)
                        let composed = compositor.compose(sourceFrame: ciIn, outputSec: outSec)
                        if let finalCG = compositor.ciContext.createCGImage(composed, from: composed.extent) {
                            CGImageDestinationAddImage(destination, finalCG, frameProps)
                            written += 1
                        }
                    }
                }

                let progress = 0.05 + 0.90 * (Double(idx + 1) / Double(frameCount))
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.exportProgress = progress
                }
            }

            if written == 0 || !CGImageDestinationFinalize(destination) {
                try? FileManager.default.removeItem(at: destURL)
                DispatchQueue.main.async {
                    self?.finishExportWithFailure("GIF 合成失败")
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.exportProgress = 1.0
                self.isExporting = false
                _ = VideoStudioExporter.copyFileURLToPasteboard(path: destURL.path)
                self.exportStatus = "GIF 导出并复制完成"
                self.onExported(destURL.path, true, shouldAddToBasket)
            }
        }
    }

    private func finishExportWithFailure(_ message: String) {
        isExporting = false
        exportProgress = 0.0
        exportStatus = message
    }
}

// MARK: - 主界面视图

private struct VideoStudioRootView: View {
    @ObservedObject var vm: VideoStudioViewModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 8) {
                    VideoPreviewStageView(vm: vm)
                    playbackControlBar
                    FilmstripTrimmerView(vm: vm)
                }
                .padding(12)
                .frame(minWidth: 430, maxWidth: .infinity, maxHeight: .infinity)

                Divider()

                SidebarParametersView(vm: vm)
                    .frame(width: 336)
            }

            Divider()
            bottomExportBar
        }
        .frame(minWidth: 760, minHeight: 540)
    }

    private var playbackControlBar: some View {
        HStack(spacing: 10) {
            Button {
                vm.togglePlayPause()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .bold))
                    Text(vm.isPlaying ? "暂停" : "播放")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.accentColor)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("空格键播放 / 暂停")

            Text("\(formatTime(vm.currentTime)) / \(formatTime(vm.durationSec))")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundColor(.primary)

            if abs(vm.speedRate - 1.0) > 0.01 {
                Text("\(String(format: "%.2g", vm.speedRate))x")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14))
                    .clipShape(Capsule())
            }

            if vm.isMuted {
                Text("静音")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14))
                    .clipShape(Capsule())
            }

            Spacer()

            Button("跳至起点试播") {
                vm.jumpToTrimStartAndPlay()
            }
            .font(.system(size: 11))
            .controlSize(.small)
        }
        .padding(.horizontal, 4)
    }

    private var bottomExportBar: some View {
        HStack(spacing: 12) {
            Picker("", selection: $vm.exportFormat) {
                ForEach(VideoExportFormat.allCases) { fmt in
                    Text(fmt.rawValue).tag(fmt)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 176)
            .disabled(vm.isExporting)

            Toggle("同时加入 AI 素材篮", isOn: $vm.addToBasket)
                .font(.system(size: 11.5))
                .disabled(vm.isExporting)

            Spacer(minLength: 8)

            if vm.isExporting {
                HStack(spacing: 8) {
                    ProgressView(value: vm.exportProgress)
                        .frame(width: 110)
                    Text("\(Int(round(vm.exportProgress * 100)))%")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    Text(vm.exportStatus)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Button("取消导出") {
                        vm.cancelExport()
                    }
                    .controlSize(.small)
                }
            } else {
                Text(vm.exportStatus)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Button("关闭") {
                    vm.onCloseRequested()
                }
                .keyboardShortcut(.cancelAction)

                Button("导出并复制文件") {
                    vm.startExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - 顶部预览画布 + 打码捕获层 + 字幕预览叠加

private struct VideoPreviewStageView: View {
    @ObservedObject var vm: VideoStudioViewModel

    var body: some View {
        GeometryReader { geo in
            let hasWrapper = (vm.backdrop != .none || vm.enableRoundedShadow)
            let padRatio: CGFloat = hasWrapper ? 0.065 : 0.0
            let availW = max(80, geo.size.width - 16)
            let availH = max(80, geo.size.height - 16)
            let videoFit = fitVideoRect(aspect: vm.videoAspectRatio, in: CGSize(width: availW * (1 - padRatio * 2), height: availH * (1 - padRatio * 2)))
            let padPx = hasWrapper ? round(min(videoFit.width, videoFit.height) * 0.065) : 0
            let stageW = videoFit.width + padPx * 2
            let stageH = videoFit.height + padPx * 2
            let corner: CGFloat = vm.enableRoundedShadow ? round(min(videoFit.width, videoFit.height) * 0.026) : 0
            let fontScale = max(0.45, min(stageW / 860.0, 1.15))

            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.88))

                ZStack {
                    if vm.backdrop != .none {
                        vm.backdrop.swiftUIGradient
                    } else if vm.enableRoundedShadow {
                        Color(red: 0.09, green: 0.10, blue: 0.12)
                    }

                    ZStack {
                        PlayerLayerRepresentable(player: vm.player)
                        redactionOverlay(size: videoFit)

                        if let draft = vm.draftBox {
                            singleRedactionShape(box: draft, size: videoFit, isDraft: true)
                        }

                        VideoRedactionCaptureView(
                            enabled: vm.isRedactingMode,
                            onDragChanged: { s, c in
                                let r = normalizedRect(from: s, to: c, in: videoFit)
                                vm.draftBox = VideoRedactionBox(rect: r, style: vm.maskStyle)
                            },
                            onDragEnded: { s, e in
                                let r = normalizedRect(from: s, to: e, in: videoFit)
                                vm.draftBox = nil
                                if r.width >= 0.012 && r.height >= 0.012 {
                                    vm.redactionBoxes.append(VideoRedactionBox(rect: r, style: vm.maskStyle))
                                }
                            }
                        )
                    }
                    .frame(width: videoFit.width, height: videoFit.height)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .shadow(
                        color: vm.enableRoundedShadow ? Color.black.opacity(0.48) : .clear,
                        radius: vm.enableRoundedShadow ? 14 : 0,
                        x: 0,
                        y: vm.enableRoundedShadow ? 6 : 0
                    )

                    subtitlePreviewOverlay(stageSize: CGSize(width: stageW, height: stageH), fontScale: fontScale)
                }
                .frame(width: stageW, height: stageH)
                .clipShape(RoundedRectangle(cornerRadius: hasWrapper ? 8 : 4, style: .continuous))

                if vm.isRedactingMode {
                    VStack {
                        HStack {
                            Spacer()
                            Label("拖拽框选打码（\(vm.maskStyle.rawValue)）", systemImage: "viewfinder")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.orange.opacity(0.88))
                                .clipShape(Capsule())
                                .padding(10)
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(minHeight: 250, maxHeight: .infinity)
    }

    @ViewBuilder
    private func redactionOverlay(size: CGSize) -> some View {
        ZStack {
            ForEach(vm.redactionBoxes) { box in
                singleRedactionShape(box: box, size: size, isDraft: false)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func singleRedactionShape(box: VideoRedactionBox, size: CGSize, isDraft: Bool) -> some View {
        let pxRect = CGRect(
            x: box.rect.origin.x * size.width,
            y: box.rect.origin.y * size.height,
            width: box.rect.width * size.width,
            height: box.rect.height * size.height
        )
        ZStack {
            if box.style == .mosaic {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.18))
                    .background(.ultraThinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(Color.white.opacity(isDraft ? 0.95 : 0.65), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                    )
            } else {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.black.opacity(0.92))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(Color.white.opacity(isDraft ? 0.8 : 0.3), lineWidth: 1)
                    )
            }
        }
        .frame(width: max(2, pxRect.width), height: max(2, pxRect.height))
        .position(x: pxRect.midX, y: pxRect.midY)
    }

    @ViewBuilder
    private func subtitlePreviewOverlay(stageSize: CGSize, fontScale: CGFloat) -> some View {
        let cueText = vm.activePreviewSubtitleText
        let narration = vm.narrationText.trimmingCharacters(in: .whitespacesAndNewlines)

        ZStack {
            if vm.shouldShowIntroTitleCardInPreview {
                Text(narration)
                    .font(.system(size: round(28 * fontScale), weight: .bold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, round(24 * fontScale))
                    .padding(.vertical, round(14 * fontScale))
                    .background(Color.black.opacity(0.78))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.28), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: stageSize.width * 0.76)
            }

            VStack(spacing: 6) {
                Spacer()
                if !cueText.isEmpty {
                    subtitlePill(text: cueText, fontScale: fontScale)
                }
                if vm.shouldShowBottomNarrationInPreview {
                    subtitlePill(text: narration, fontScale: fontScale)
                }
            }
            .padding(.bottom, max(8, stageSize.height * 0.045))
            .frame(maxWidth: stageSize.width * 0.84)
        }
        .allowsHitTesting(false)
    }

    private func subtitlePill(text: String, fontScale: CGFloat) -> some View {
        Text(text)
            .font(.system(size: round(20 * fontScale), weight: .semibold))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, round(16 * fontScale))
            .padding(.vertical, round(7 * fontScale))
            .background(Color.black.opacity(0.72))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.18), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func fitVideoRect(aspect: CGFloat, in container: CGSize) -> CGSize {
        let cw = max(60, container.width)
        let ch = max(60, container.height)
        if cw / ch > aspect {
            return CGSize(width: ch * aspect, height: ch)
        } else {
            return CGSize(width: cw, height: cw / aspect)
        }
    }

    private func normalizedRect(from p1: CGPoint, to p2: CGPoint, in size: CGSize) -> CGRect {
        let x0 = min(max(p1.x / max(1, size.width), 0), 1)
        let y0 = min(max(p1.y / max(1, size.height), 0), 1)
        let x1 = min(max(p2.x / max(1, size.width), 0), 1)
        let y1 = min(max(p2.y / max(1, size.height), 0), 1)
        return CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
    }
}

/// 封装原生 AVPlayerLayer 播放画布
private struct PlayerLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: PlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class PlayerLayerHostView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = playerLayer
        }

        required init?(coder: NSCoder) {
            nil
        }

        override func layout() {
            super.layout()
            playerLayer.frame = bounds
        }
    }
}

/// 原生 AppKit 防拖窗捕获层（参考 VoiceAnnotator.swift），彻底拦截窗口拖动并切换十字准星
private struct VideoRedactionCaptureView: NSViewRepresentable {
    let enabled: Bool
    let onDragChanged: (CGPoint, CGPoint) -> Void
    let onDragEnded: (CGPoint, CGPoint) -> Void

    func makeNSView(context: Context) -> CaptureNSView {
        CaptureNSView()
    }

    func updateNSView(_ nsView: CaptureNSView, context: Context) {
        nsView.isCaptureEnabled = enabled
        nsView.onDragChanged = onDragChanged
        nsView.onDragEnded = onDragEnded
        nsView.window?.invalidateCursorRects(for: nsView)
    }

    final class CaptureNSView: NSView {
        var isCaptureEnabled = false
        var onDragChanged: ((CGPoint, CGPoint) -> Void)?
        var onDragEnded: ((CGPoint, CGPoint) -> Void)?
        private var startPoint: CGPoint?

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() {
            if isCaptureEnabled {
                addCursorRect(bounds, cursor: .crosshair)
            }
        }
        override func hitTest(_ point: NSPoint) -> NSView? {
            isCaptureEnabled ? super.hitTest(point) : nil
        }

        override func mouseDown(with event: NSEvent) {
            guard isCaptureEnabled else { super.mouseDown(with: event); return }
            let pt = convert(event.locationInWindow, from: nil)
            startPoint = pt
            onDragChanged?(pt, pt)
        }

        override func mouseDragged(with event: NSEvent) {
            guard isCaptureEnabled, let s = startPoint else { return }
            onDragChanged?(s, convert(event.locationInWindow, from: nil))
        }

        override func mouseUp(with event: NSEvent) {
            guard isCaptureEnabled, let s = startPoint else { return }
            startPoint = nil
            onDragEnded?(s, convert(event.locationInWindow, from: nil))
        }
    }
}

// MARK: - 可视化胶片时间轴裁剪条

private struct FilmstripTrimmerView: View {
    @ObservedObject var vm: VideoStudioViewModel

    var body: some View {
        VStack(spacing: 7) {
            GeometryReader { geo in
                let width = max(120, geo.size.width)
                let dur = max(0.1, vm.durationSec)
                let startX = CGFloat(vm.trimStart / dur) * width
                let endX = CGFloat(vm.trimEnd / dur) * width
                let playX = min(max(0, CGFloat(vm.currentTime / dur) * width), width)
                let handleW: CGFloat = 12

                ZStack(alignment: .leading) {
                    // 10 格胶片缩略图条
                    HStack(spacing: 0) {
                        if vm.filmstripThumbs.isEmpty {
                            Color.secondary.opacity(0.16)
                        } else {
                            ForEach(Array(vm.filmstripThumbs.enumerated()), id: \.offset) { _, img in
                                Image(nsImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: width / CGFloat(vm.filmstripThumbs.count), height: 48)
                                    .clipped()
                            }
                        }
                    }
                    .frame(width: width, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    // 左右裁剪遮罩
                    Rectangle()
                        .fill(Color.black.opacity(0.58))
                        .frame(width: max(0, startX), height: 48)
                        .allowsHitTesting(false)

                    Rectangle()
                        .fill(Color.black.opacity(0.58))
                        .frame(width: max(0, width - endX), height: 48)
                        .offset(x: endX)
                        .allowsHitTesting(false)

                    // 保留区间高亮边框
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(Color.accentColor, lineWidth: 2.5)
                        .frame(width: max(8, endX - startX), height: 48)
                        .offset(x: startX)
                        .allowsHitTesting(false)

                    // 点击轨道任意处寻址
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { val in
                                    let ratio = min(max(0, val.location.x / width), 1)
                                    vm.seek(to: Double(ratio) * dur)
                                }
                        )

                    // 播放头指针
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: 2, height: 54)
                        .shadow(color: .black.opacity(0.6), radius: 1.5)
                        .offset(x: max(0, min(width - 2, playX - 1)))
                        .allowsHitTesting(false)

                    // 左裁切把手
                    trimHandle(isLeft: true)
                        .frame(width: handleW, height: 48)
                        .offset(x: max(0, min(endX - handleW, startX)))
                        .gesture(
                            DragGesture()
                                .onChanged { val in
                                    let ratio = min(max(0, val.location.x / width), 1)
                                    let sec = min(Double(ratio) * dur, vm.trimEnd - 0.2)
                                    vm.trimStart = (max(0, sec) * 10).rounded() / 10.0
                                    vm.seek(to: vm.trimStart)
                                }
                        )

                    // 右裁切把手
                    trimHandle(isLeft: false)
                        .frame(width: handleW, height: 48)
                        .offset(x: max(startX + handleW, min(width - handleW, endX - handleW)))
                        .gesture(
                            DragGesture()
                                .onChanged { val in
                                    let ratio = min(max(0, val.location.x / width), 1)
                                    let sec = max(Double(ratio) * dur, vm.trimStart + 0.2)
                                    vm.trimEnd = (min(dur, sec) * 10).rounded() / 10.0
                                    vm.seek(to: vm.trimEnd)
                                }
                        )
                }
            }
            .frame(height: 52)

            // 精细 0.1s 微调与快捷操作行
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    Text("起点")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                    Button("−0.1") { vm.adjustTrimStart(delta: -0.1) }.controlSize(.mini)
                    Text(formatTime(vm.trimStart))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .frame(width: 48)
                    Button("+0.1") { vm.adjustTrimStart(delta: 0.1) }.controlSize(.mini)
                }

                HStack(spacing: 3) {
                    Text("终点")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                    Button("−0.1") { vm.adjustTrimEnd(delta: -0.1) }.controlSize(.mini)
                    Text(formatTime(vm.trimEnd))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .frame(width: 48)
                    Button("+0.1") { vm.adjustTrimEnd(delta: 0.1) }.controlSize(.mini)
                }

                Spacer()

                Text("原 \(formatTime(vm.durationSec)) · 裁 \(formatTime(vm.trimmedDurationSec)) · 终 \(formatTime(vm.finalOutputDurationSec))")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(.secondary)

                Button("去头尾1s") { vm.smartTrimEndsOneSecond() }
                    .font(.system(size: 10.5))
                    .controlSize(.mini)
                Button("还原全片") { vm.resetFullTrim() }
                    .font(.system(size: 10.5))
                    .controlSize(.mini)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func trimHandle(isLeft: Bool) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(Color.accentColor)
            .overlay(
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 2, height: 18)
            )
            .contentShape(Rectangle())
    }
}

// MARK: - 右侧专业参数区

private struct SidebarParametersView: View {
    @ObservedObject var vm: VideoStudioViewModel

    private let speedOptions: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]
    private let gainOptions: [Float] = [1.0, 1.5, 2.0]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sectionCard(title: "大片包装（渐变圆角阴影）") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 6)], spacing: 6) {
                        ForEach(VideoBackdropPreset.allCases) { preset in
                            Button {
                                vm.backdrop = preset
                            } label: {
                                HStack(spacing: 5) {
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(preset.swiftUIGradient)
                                        .frame(width: 14, height: 14)
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.35), lineWidth: 0.8))
                                    Text(preset.rawValue)
                                        .font(.system(size: 10.5, weight: .medium))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .background(vm.backdrop == preset ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.05))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(vm.backdrop == preset ? Color.accentColor : Color.clear, lineWidth: 1.2)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Toggle("开启圆角与柔和投影", isOn: $vm.enableRoundedShadow)
                        .font(.system(size: 11.5))
                }

                sectionCard(title: "速度与音频") {
                    HStack(spacing: 4) {
                        Text("倍速")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Spacer()
                        ForEach(speedOptions, id: \.self) { rate in
                            Button {
                                vm.updateSpeedRate(rate)
                            } label: {
                                Text("\(String(format: "%.2g", rate))x")
                                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                    .foregroundColor(abs(vm.speedRate - rate) < 0.01 ? .white : .primary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(abs(vm.speedRate - rate) < 0.01 ? Color.accentColor : Color.primary.opacity(0.07))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack {
                        Toggle("导出静音", isOn: $vm.isMuted)
                            .font(.system(size: 11.5))
                            .onChange(of: vm.isMuted) { _, _ in
                                vm.applyPlayerAudioSettings()
                            }
                        Spacer()
                        HStack(spacing: 4) {
                            Text("音量")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            ForEach(gainOptions, id: \.self) { gain in
                                Button {
                                    vm.audioGain = gain
                                    vm.applyPlayerAudioSettings()
                                } label: {
                                    Text("\(Int(gain * 100))%")
                                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                        .foregroundColor(abs(vm.audioGain - gain) < 0.01 ? .white : .primary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(abs(vm.audioGain - gain) < 0.01 ? Color.accentColor : Color.primary.opacity(0.07))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(vm.isMuted)
                            }
                        }
                    }
                }

                sectionCard(title: "视频隐私打码") {
                    HStack(spacing: 6) {
                        Button {
                            vm.isRedactingMode.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: vm.isRedactingMode ? "checkmark.circle.fill" : "plus.viewfinder")
                                Text(vm.isRedactingMode ? "画框中（点此退出）" : "开启画打码框")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(vm.isRedactingMode ? Color.orange : Color.accentColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Picker("", selection: $vm.maskStyle) {
                            ForEach(VideoMaskStyle.allCases) { s in
                                Text(s.rawValue).tag(s)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 132)
                    }

                    HStack {
                        Text("已画打码框：\(vm.redactionBoxes.count) 个")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("撤销一框") { vm.undoLastRedaction() }
                            .disabled(vm.redactionBoxes.isEmpty)
                            .controlSize(.mini)
                        Button("清空全部") { vm.clearAllRedactions() }
                            .disabled(vm.redactionBoxes.isEmpty)
                            .controlSize(.mini)
                    }
                }

                sectionCard(title: "通道 A · 智能离线语音转字幕") {
                    HStack(spacing: 6) {
                        Button {
                            vm.transcribeVideoAudioToSubtitles()
                        } label: {
                            HStack(spacing: 4) {
                                if vm.isTranscribingAudio {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "waveform.and.magnifyingglass")
                                }
                                Text(vm.isTranscribingAudio ? "识别中…" : "离线识别原声字幕")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.accentColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.isTranscribingAudio)

                        Button("+ 手动添一句") {
                            vm.addManualSubtitleCue()
                        }
                        .controlSize(.small)
                    }

                    Text(vm.transcribeHint)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)

                    if !vm.subtitles.isEmpty {
                        VStack(spacing: 6) {
                            ForEach($vm.subtitles) { $cue in
                                VStack(spacing: 4) {
                                    HStack(spacing: 4) {
                                        TextField("起", value: $cue.startSec, format: .number.precision(.fractionLength(1)))
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 48)
                                            .font(.system(size: 10.5).monospacedDigit())
                                        Text("→")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                        TextField("止", value: $cue.endSec, format: .number.precision(.fractionLength(1)))
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 48)
                                            .font(.system(size: 10.5).monospacedDigit())
                                        Text("秒")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Button {
                                            vm.seek(to: cue.startSec)
                                        } label: {
                                            Image(systemName: "play.circle")
                                        }
                                        .buttonStyle(.plain)
                                        .help("跳至该句")

                                        Button {
                                            vm.removeSubtitleCue(id: cue.id)
                                        } label: {
                                            Image(systemName: "trash")
                                                .foregroundColor(.red.opacity(0.8))
                                        }
                                        .buttonStyle(.plain)
                                        .help("删除此句")
                                    }
                                    TextField("字幕文字", text: $cue.text)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 11.5))
                                }
                                .padding(6)
                                .background(Color.primary.opacity(0.04))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }
                }

                sectionCard(title: "通道 B · 常驻解说条 / 片头标题卡") {
                    Picker("", selection: $vm.narrationMode) {
                        ForEach(VideoNarrationMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 6) {
                        TextField("输入常驻解说或片头 2 秒大字标题", text: $vm.narrationText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                            .onChange(of: vm.narrationText) { _, newVal in
                                if !vm.speech.isListening && vm.speech.transcript != newVal {
                                    vm.speech.transcript = newVal
                                }
                            }

                        Button {
                            vm.toggleNarrationSpeech()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: vm.speech.isListening ? "stop.circle.fill" : "mic.fill")
                                Text(vm.speech.isListening ? "停麦" : "口播")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(vm.speech.isListening ? Color.red : Color.accentColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Text(vm.speech.statusHint)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            .padding(12)
        }
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.primary)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private func formatTime(_ seconds: Double) -> String {
    let safe = max(0, seconds.isFinite ? seconds : 0)
    let mins = Int(safe) / 60
    let secs = safe.truncatingRemainder(dividingBy: 60)
    return String(format: "%02d:%04.1f", mins, secs)
}
