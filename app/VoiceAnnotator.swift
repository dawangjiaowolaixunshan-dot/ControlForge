import AppKit
import AVFoundation
import CoreImage
import Foundation
import Speech
import SwiftUI

enum AnnotationStyle: String, CaseIterable, Identifiable {
    case subtitleBar = "字幕批注条"
    case studioCard = "大片渐变卡"

    var id: String { rawValue }
}

enum MarkupTool: String, CaseIterable, Identifiable {
    case none = "浏览"
    case rect = "红框"
    case arrow = "箭头"
    case mosaic = "马赛克"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .none: return "cursorarrow"
        case .rect: return "rectangle"
        case .arrow: return "arrow.up.right"
        case .mosaic: return "checkerboard.rectangle"
        }
    }
}

/// 归一化图像标注项（坐标范围 0.0...1.0，左上角为原点），在任意分辨率下像素级严丝合缝。
struct ImageMarkup: Identifiable, Equatable {
    let id = UUID()
    let tool: MarkupTool
    let start: CGPoint // normalized top-left (0..1)
    let end: CGPoint   // normalized top-left (0..1)
}

/// 按需口播语音识别器：仅在点击说话时临时启动 AVAudioEngine，停说或关窗立即彻底释麦，平时零后台常驻。
@MainActor
final class OnDemandSpeechRecognizer: ObservableObject {
    @Published var isListening = false
    @Published var statusHint = "点击「开始口播」说话，或在图上拉红框/箭头/马赛克"
    @Published var transcript = ""

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var prefixBeforeSession = ""

    deinit {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionTask?.cancel()
    }

    func toggleListening() {
        if isListening {
            stopListening()
        } else {
            requestAndStart()
        }
    }

    private func requestAndStart() {
        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            DispatchQueue.main.async {
                guard let self else { return }
                switch authStatus {
                case .authorized:
                    self.requestMicAndBegin()
                case .denied, .restricted:
                    self.statusHint = "未授予语音识别权限（仍可直接打字与涂鸦标注）"
                case .notDetermined:
                    self.statusHint = "请先在系统弹窗中允许语音识别"
                @unknown default:
                    self.statusHint = "当前无法启用语音识别，可直接打字输入"
                }
            }
        }
    }

    private func requestMicAndBegin() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startAudioSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.startAudioSession()
                    } else {
                        self.statusHint = "未授予麦克风权限（仍可直接打字与画框打码）"
                    }
                }
            }
        default:
            statusHint = "麦克风权限已关闭，请去隐私设置允许「控台」或直接打字输入"
        }
    }

    private func startAudioSession() {
        stopListening()

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            statusHint = "系统中文语音引擎暂不可用，可直接手动打字输入"
            return
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            statusHint = "未检测到可用麦克风输入，请检查音频设备或直接打字"
            return
        }

        let existing = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        prefixBeforeSession = existing.isEmpty ? "" : (existing + " ")

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            statusHint = "麦克风启动失败：\(error.localizedDescription)"
            return
        }

        audioEngine = engine
        recognitionRequest = request
        isListening = true
        statusHint = recognizer.supportsOnDeviceRecognition
            ? "正在离线听写… 说完点击「停止口播」"
            : "正在听写… 说完点击「停止口播」"

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let result {
                    let spoken = result.bestTranscription.formattedString
                    self.transcript = self.prefixBeforeSession + spoken
                    if result.isFinal {
                        self.stopListening()
                    }
                }
                if let error, self.isListening {
                    let nsErr = error as NSError
                    if nsErr.code != 216 && nsErr.code != 203 {
                        self.statusHint = "口播结束：\(error.localizedDescription)"
                    }
                    self.stopListening()
                }
            }
        }
    }

    func stopListening() {
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()

        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil

        if isListening {
            isListening = false
            statusHint = "已停麦释放 · 可继续画框打码或微调文字后保存"
        }
    }
}

/// 高清无损合成器：先烘焙红框/箭头/真实像素马赛克到原图，再渲染「字幕批注条」或「大片渐变卡」。
enum AnnotationImageRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func bakeMarkups(onto sourceImage: NSImage, markups: [ImageMarkup]) -> NSImage {
        guard !markups.isEmpty else { return sourceImage }
        let cgSource = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let pixelW = CGFloat(cgSource?.width ?? Int(max(sourceImage.size.width, 640)))
        let pixelH = CGFloat(cgSource?.height ?? Int(max(sourceImage.size.height, 400)))
        let baseScale = max(1.0, min(pixelW / 1000.0, 2.8))

        // 若包含马赛克，先生成一次整图马赛克底图，再按区域精准裁贴，边缘干脆且完全不可还原原字
        var pixelatedImage: CGImage? = nil
        if markups.contains(where: { $0.tool == .mosaic }), let cgSource {
            let ciInput = CIImage(cgImage: cgSource)
            if let filter = CIFilter(name: "CIPixellate") {
                filter.setValue(ciInput, forKey: kCIInputImageKey)
                filter.setValue(max(12.0, round(20.0 * baseScale)), forKey: kCIInputScaleKey)
                if let out = filter.outputImage?.cropped(to: ciInput.extent) {
                    pixelatedImage = ciContext.createCGImage(out, from: ciInput.extent)
                }
            }
        }

        return drawBitmap(width: Int(ceil(pixelW)), height: Int(ceil(pixelH))) { ctx in
            sourceImage.draw(
                in: NSRect(x: 0, y: 0, width: pixelW, height: pixelH),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )

            // 第一层：马赛克打码
            for item in markups where item.tool == .mosaic {
                let rect = denormalizeRect(start: item.start, end: item.end, width: pixelW, height: pixelH)
                guard rect.width >= 4 && rect.height >= 4 else { continue }
                if let pix = pixelatedImage {
                    ctx.saveGState()
                    let clip = NSBezierPath(roundedRect: rect, xRadius: round(4 * baseScale), yRadius: round(4 * baseScale))
                    clip.addClip()
                    ctx.draw(pix, in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
                    ctx.restoreGState()
                } else {
                    NSColor.darkGray.setFill()
                    rect.fill()
                }
            }

            // 第二层：红框与箭头
            let strokeW = max(3.0, round(4.5 * baseScale))
            let accentRed = NSColor(srgbRed: 0.98, green: 0.24, blue: 0.27, alpha: 0.96)

            for item in markups {
                switch item.tool {
                case .rect:
                    let rect = denormalizeRect(start: item.start, end: item.end, width: pixelW, height: pixelH)
                    guard rect.width >= 4 && rect.height >= 4 else { continue }
                    let path = NSBezierPath(roundedRect: rect, xRadius: round(6 * baseScale), yRadius: round(6 * baseScale))
                    path.lineWidth = strokeW
                    accentRed.setStroke()
                    path.stroke()

                case .arrow:
                    let p1 = denormalizePoint(item.start, width: pixelW, height: pixelH)
                    let p2 = denormalizePoint(item.end, width: pixelW, height: pixelH)
                    drawArrow(from: p1, to: p2, lineWidth: strokeW, color: accentRed)

                case .mosaic, .none:
                    break
                }
            }
        }
    }

    static func render(
        sourceImage: NSImage,
        markups: [ImageMarkup] = [],
        note: String,
        style: AnnotationStyle
    ) -> NSImage {
        let marked = bakeMarkups(onto: sourceImage, markups: markups)
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let cgSource = marked.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let pixelW = CGFloat(cgSource?.width ?? Int(max(marked.size.width, 640)))
        let pixelH = CGFloat(cgSource?.height ?? Int(max(marked.size.height, 400)))

        switch style {
        case .subtitleBar:
            return renderSubtitleBar(source: marked, width: pixelW, height: pixelH, note: trimmed)
        case .studioCard:
            return renderStudioCard(source: marked, width: pixelW, height: pixelH, note: trimmed)
        }
    }

    private static func denormalizePoint(_ norm: CGPoint, width: CGFloat, height: CGFloat) -> CGPoint {
        // 归一化坐标原点在左上角，AppKit 绘图原点在左下角
        CGPoint(x: norm.x * width, y: (1.0 - norm.y) * height)
    }

    private static func denormalizeRect(start: CGPoint, end: CGPoint, width: CGFloat, height: CGFloat) -> NSRect {
        let p1 = denormalizePoint(start, width: width, height: height)
        let p2 = denormalizePoint(end, width: width, height: height)
        return NSRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )
    }

    private static func drawArrow(from p1: CGPoint, to p2: CGPoint, lineWidth: CGFloat, color: NSColor) {
        let dx = p2.x - p1.x
        let dy = p2.y - p1.y
        let length = hypot(dx, dy)
        guard length >= 8 else { return }

        let angle = atan2(dy, dx)
        let headLength = min(length * 0.45, max(lineWidth * 4.2, 16))
        let headAngle: CGFloat = .pi / 6.5

        let shaftEnd = CGPoint(
            x: p2.x - cos(angle) * headLength * 0.65,
            y: p2.y - sin(angle) * headLength * 0.65
        )
        let line = NSBezierPath()
        line.move(to: p1)
        line.line(to: shaftEnd)
        line.lineWidth = lineWidth
        line.lineCapStyle = .round
        color.setStroke()
        line.stroke()

        let wing1 = CGPoint(
            x: p2.x - cos(angle - headAngle) * headLength,
            y: p2.y - sin(angle - headAngle) * headLength
        )
        let wing2 = CGPoint(
            x: p2.x - cos(angle + headAngle) * headLength,
            y: p2.y - sin(angle + headAngle) * headLength
        )
        let head = NSBezierPath()
        head.move(to: p2)
        head.line(to: wing1)
        head.line(to: wing2)
        head.close()
        color.setFill()
        head.fill()
    }

    private static func renderSubtitleBar(source: NSImage, width: CGFloat, height: CGFloat, note: String) -> NSImage {
        let baseScale = max(1.0, min(width / 1000.0, 2.6))
        let fontSize = round(26 * baseScale)
        let padX = round(34 * baseScale)
        let padY = round(24 * baseScale)
        let accentBarW = round(6 * baseScale)
        let accentGap = round(16 * baseScale)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = round(8 * baseScale)
        paragraph.alignment = .left

        let displayText = note.isEmpty ? "（未填写口播说明）" : note
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: note.isEmpty ? NSColor.white.withAlphaComponent(0.55) : NSColor.white,
            .paragraphStyle: paragraph
        ]

        let maxTextW = max(160, width - padX * 2 - accentBarW - accentGap)
        let textBounds = (displayText as NSString).boundingRect(
            with: NSSize(width: maxTextW, height: 1200),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )

        let footerH = max(round(88 * baseScale), ceil(textBounds.height) + padY * 2 + round(22 * baseScale))
        let totalW = ceil(width)
        let totalH = ceil(height + footerH)

        return drawBitmap(width: Int(totalW), height: Int(totalH)) { _ in
            NSColor(srgbRed: 0.09, green: 0.11, blue: 0.16, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()

            source.draw(
                in: NSRect(x: 0, y: footerH, width: totalW, height: height),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )

            NSColor.white.withAlphaComponent(0.14).setFill()
            NSRect(x: 0, y: footerH - 1, width: totalW, height: max(1, round(1.5 * baseScale))).fill()

            let barH = max(round(28 * baseScale), ceil(textBounds.height))
            let barY = (footerH - barH) / 2 + round(6 * baseScale)
            let barPath = NSBezierPath(
                roundedRect: NSRect(x: padX, y: barY, width: accentBarW, height: barH),
                xRadius: accentBarW / 2,
                yRadius: accentBarW / 2
            )
            NSColor(srgbRed: 0.98, green: 0.32, blue: 0.34, alpha: 1).setFill()
            barPath.fill()

            let textRect = NSRect(
                x: padX + accentBarW + accentGap,
                y: (footerH - ceil(textBounds.height)) / 2 + round(6 * baseScale),
                width: maxTextW,
                height: ceil(textBounds.height) + 4
            )
            (displayText as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)

            let stamp = currentTimeBadge() as NSString
            let stampAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: round(14 * baseScale), weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.42)
            ]
            let sSize = stamp.size(withAttributes: stampAttrs)
            stamp.draw(
                at: NSPoint(x: totalW - padX - sSize.width, y: round(10 * baseScale)),
                withAttributes: stampAttrs
            )
        }
    }

    private static func renderStudioCard(source: NSImage, width: CGFloat, height: CGFloat, note: String) -> NSImage {
        let baseScale = max(1.0, min(width / 1000.0, 2.6))
        let outerPad = round(54 * baseScale)
        let cornerRadius = round(20 * baseScale)
        let fontSize = round(25 * baseScale)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = round(8 * baseScale)
        paragraph.alignment = .center

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]

        let maxTextW = max(200, width)
        let captionHeight: CGFloat
        if note.isEmpty {
            captionHeight = 0
        } else {
            let bounds = (note as NSString).boundingRect(
                with: NSSize(width: maxTextW, height: 900),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            captionHeight = ceil(bounds.height) + round(36 * baseScale)
        }

        let totalW = ceil(width + outerPad * 2)
        let totalH = ceil(height + outerPad * 2 + captionHeight)

        return drawBitmap(width: Int(totalW), height: Int(totalH)) { ctx in
            let colors = [
                NSColor(srgbRed: 0.10, green: 0.14, blue: 0.28, alpha: 1).cgColor,
                NSColor(srgbRed: 0.19, green: 0.25, blue: 0.48, alpha: 1).cgColor,
                NSColor(srgbRed: 0.30, green: 0.24, blue: 0.54, alpha: 1).cgColor,
            ] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: totalW, y: totalH),
                options: []
            )

            let imageRect = NSRect(x: outerPad, y: outerPad + captionHeight, width: width, height: height)
            let clipPath = NSBezierPath(roundedRect: imageRect, xRadius: cornerRadius, yRadius: cornerRadius)

            ctx.saveGState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.42)
            shadow.shadowOffset = NSSize(width: 0, height: -round(16 * baseScale))
            shadow.shadowBlurRadius = round(34 * baseScale)
            shadow.set()
            NSColor.black.setFill()
            clipPath.fill()
            ctx.restoreGState()

            ctx.saveGState()
            clipPath.addClip()
            source.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            ctx.restoreGState()

            clipPath.lineWidth = max(1.5, round(2 * baseScale))
            NSColor.white.withAlphaComponent(0.24).setStroke()
            clipPath.stroke()

            if !note.isEmpty {
                let textRect = NSRect(
                    x: outerPad,
                    y: round(outerPad * 0.65),
                    width: maxTextW,
                    height: captionHeight
                )
                (note as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
            }
        }
    }

    private static func drawBitmap(width: Int, height: Int, body: (CGContext) -> Void) -> NSImage {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        let gctx = NSGraphicsContext(bitmapImageRep: rep)!
        NSGraphicsContext.current = gctx
        body(gctx.cgContext)
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: NSSize(width: width, height: height))
        img.addRepresentation(rep)
        return img
    }

    static func savePNG(image: NSImage, toDirectory dir: String) throws -> String {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "口播批注_\(df.string(from: Date())).png"
        let targetURL = URL(fileURLWithPath: dir).appendingPathComponent(fileName)

        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ControlForge.Annotator", code: 2, userInfo: [NSLocalizedDescriptionKey: "导出批注 PNG 失败"])
        }
        try png.write(to: targetURL, options: .atomic)
        return targetURL.path
    }

    private static func currentTimeBadge() -> String {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm"
        return "控台 · \(df.string(from: Date()))"
    }
}

/// 独立口播与轻量涂鸦批注窗口管理器：关闭立刻停麦并销毁窗口，零后台驻留。
@MainActor
final class VoiceAnnotatorController {
    private var window: NSWindow?
    private var activeSpeech: OnDemandSpeechRecognizer?

    func open(
        imagePath: String,
        saveDirectory: String,
        deleteSourceAfterClose: Bool,
        onSaved: @escaping (_ savedPath: String, _ note: String, _ shouldPin: Bool, _ addToBasket: Bool) -> Void
    ) {
        close()
        guard let sourceImage = NSImage(contentsOfFile: imagePath) else {
            return
        }

        let speech = OnDemandSpeechRecognizer()
        self.activeSpeech = speech

        let contentView = VoiceAnnotatorView(
            sourceImage: sourceImage,
            speech: speech,
            onFinish: { [weak self] style, markups, note, shouldPin, addToBasket in
                guard let self else { return }
                speech.stopListening()
                let rendered = AnnotationImageRenderer.render(
                    sourceImage: sourceImage,
                    markups: markups,
                    note: note,
                    style: style
                )
                if let savedPath = try? AnnotationImageRenderer.savePNG(image: rendered, toDirectory: saveDirectory) {
                    _ = SystemHardware.copyImageFileToPasteboard(path: savedPath)
                    onSaved(savedPath, note, shouldPin, addToBasket)
                }
                if deleteSourceAfterClose {
                    try? FileManager.default.removeItem(atPath: imagePath)
                }
                self.close()
            },
            onCancel: { [weak self] in
                speech.stopListening()
                if deleteSourceAfterClose {
                    try? FileManager.default.removeItem(atPath: imagePath)
                }
                self?.close()
            }
        )

        let host = NSHostingController(rootView: contentView)
        let win = NSWindow(contentViewController: host)
        win.title = "口播与涂鸦批注 · 控台"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.level = .floating
        win.setContentSize(NSSize(width: 620, height: 590))
        win.center()

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }

    func close() {
        activeSpeech?.stopListening()
        activeSpeech = nil
        window?.orderOut(nil)
        window = nil
    }
}

private struct VoiceAnnotatorView: View {
    let sourceImage: NSImage
    @ObservedObject var speech: OnDemandSpeechRecognizer
    let onFinish: (AnnotationStyle, [ImageMarkup], String, Bool, Bool) -> Void
    let onCancel: () -> Void

    @State private var style: AnnotationStyle = .subtitleBar
    @State private var activeTool: MarkupTool = .rect
    @State private var markups: [ImageMarkup] = []
    @State private var draftMarkup: ImageMarkup? = nil
    @State private var alsoAddToBasket = false

    private var bakedImage: NSImage {
        AnnotationImageRenderer.bakeMarkups(onto: sourceImage, markups: markups)
    }

    var body: some View {
        VStack(spacing: 11) {
            // 顶部涂鸦工具条：红框 / 箭头 / 马赛克 / 撤销 / 清空
            HStack(spacing: 6) {
                ForEach(MarkupTool.allCases) { tool in
                    Button {
                        activeTool = tool
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tool.symbol)
                                .font(.system(size: 11, weight: .semibold))
                            Text(tool.rawValue)
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundColor(activeTool == tool ? .white : .primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(activeTool == tool ? Color.accentColor : Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    if !markups.isEmpty { markups.removeLast() }
                } label: {
                    Label("撤销", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 11.5))
                }
                .disabled(markups.isEmpty)
                .controlSize(.small)

                Button("清空涂鸦") {
                    markups.removeAll()
                }
                .disabled(markups.isEmpty)
                .controlSize(.small)
            }

            // 中央可交互涂鸦画布（在原图上精准拖拽拉框/画箭头/打马赛克）
            GeometryReader { geo in
                let fitRect = aspectFitRect(imageSize: sourceImage.size, containerSize: geo.size)
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.black.opacity(0.10))

                    Image(nsImage: bakedImage)
                        .resizable()
                        .frame(width: fitRect.width, height: fitRect.height)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .position(x: fitRect.midX, y: fitRect.midY)

                    // 拖拽中的实时预览层
                    if let draft = draftMarkup {
                        DraftMarkupOverlay(markup: draft, imageRect: fitRect)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 3)
                        .onChanged { value in
                            guard activeTool != .none, fitRect.width > 4, fitRect.height > 4 else { return }
                            let start = normalize(point: value.startLocation, in: fitRect)
                            let end = normalize(point: value.location, in: fitRect)
                            draftMarkup = ImageMarkup(tool: activeTool, start: start, end: end)
                        }
                        .onEnded { value in
                            guard activeTool != .none, fitRect.width > 4, fitRect.height > 4 else {
                                draftMarkup = nil
                                return
                            }
                            let start = normalize(point: value.startLocation, in: fitRect)
                            let end = normalize(point: value.location, in: fitRect)
                            if hypot(end.x - start.x, end.y - start.y) > 0.012 {
                                markups.append(ImageMarkup(tool: activeTool, start: start, end: end))
                            }
                            draftMarkup = nil
                        }
                )
            }
            .frame(height: 290)

            // 模板切换 + 口播录制主按钮
            HStack(spacing: 10) {
                Picker("成图风格", selection: $style) {
                    ForEach(AnnotationStyle.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 204)

                Spacer()

                Button {
                    speech.toggleListening()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: speech.isListening ? "stop.circle.fill" : "mic.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text(speech.isListening ? "停止口播" : "开始口播说话")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(speech.isListening ? Color.red : Color.accentColor)
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            // 状态提示与可编辑口播文本框
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Circle()
                        .fill(speech.isListening ? Color.red : Color.green)
                        .frame(width: 6, height: 6)
                    Text(speech.statusHint)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                    if !speech.transcript.isEmpty {
                        Button("清空文字") {
                            speech.transcript = ""
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                    }
                }

                TextEditor(text: $speech.transcript)
                    .font(.system(size: 13))
                    .frame(height: 66)
                    .padding(6)
                    .background(Color.primary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(speech.isListening ? Color.red.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            // 底部交付动作栏
            HStack(spacing: 10) {
                Toggle("同时加入 AI Agent 素材篮", isOn: $alsoAddToBasket)
                    .font(.system(size: 11.5))

                Spacer()

                Button("取消") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button("保存并钉屏") {
                    onFinish(style, markups, speech.transcript, true, alsoAddToBasket)
                }

                Button("保存并复制") {
                    onFinish(style, markups, speech.transcript, false, alsoAddToBasket)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 620, height: 590)
    }

    private func aspectFitRect(imageSize: CGSize, containerSize: CGSize) -> CGRect {
        let pad: CGFloat = 10
        let availW = max(20, containerSize.width - pad * 2)
        let availH = max(20, containerSize.height - pad * 2)
        let imgW = max(1, imageSize.width)
        let imgH = max(1, imageSize.height)
        let scale = min(availW / imgW, availH / imgH)
        let w = imgW * scale
        let h = imgH * scale
        return CGRect(
            x: (containerSize.width - w) / 2,
            y: (containerSize.height - h) / 2,
            width: w,
            height: h
        )
    }

    private func normalize(point: CGPoint, in rect: CGRect) -> CGPoint {
        let nx = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let ny = min(max((point.y - rect.minY) / rect.height, 0), 1)
        return CGPoint(x: nx, y: ny)
    }
}

private struct DraftMarkupOverlay: View {
    let markup: ImageMarkup
    let imageRect: CGRect

    var body: some View {
        let p1 = CGPoint(
            x: imageRect.minX + markup.start.x * imageRect.width,
            y: imageRect.minY + markup.start.y * imageRect.height
        )
        let p2 = CGPoint(
            x: imageRect.minX + markup.end.x * imageRect.width,
            y: imageRect.minY + markup.end.y * imageRect.height
        )
        let box = CGRect(
            x: min(p1.x, p2.x),
            y: min(p1.y, p2.y),
            width: abs(p2.x - p1.x),
            height: abs(p2.y - p1.y)
        )

        Canvas { ctx, _ in
            switch markup.tool {
            case .rect:
                let path = Path(roundedRect: box, cornerRadius: 4)
                ctx.stroke(path, with: .color(.red), lineWidth: 2.5)
            case .mosaic:
                let path = Path(roundedRect: box, cornerRadius: 3)
                ctx.fill(path, with: .color(.black.opacity(0.45)))
                ctx.stroke(path, with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
            case .arrow:
                var line = Path()
                line.move(to: p1)
                line.addLine(to: p2)
                ctx.stroke(line, with: .color(.red), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                let angle = atan2(p2.y - p1.y, p2.x - p1.x)
                let len: CGFloat = 13
                var head = Path()
                head.move(to: p2)
                head.addLine(to: CGPoint(x: p2.x - cos(angle - 0.5) * len, y: p2.y - sin(angle - 0.5) * len))
                head.addLine(to: CGPoint(x: p2.x - cos(angle + 0.5) * len, y: p2.y - sin(angle + 0.5) * len))
                head.closeSubpath()
                ctx.fill(head, with: .color(.red))
            case .none:
                break
            }
        }
        .allowsHitTesting(false)
    }
}
