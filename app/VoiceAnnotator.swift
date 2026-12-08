import AppKit
import AVFoundation
import CoreImage
import Foundation
import Speech
import SwiftUI

enum AnnotationStyle: String, CaseIterable, Identifiable {
    case subtitleBar = "字幕批注条"
    case studioCard = "大片渐变卡"
    case cleanOnly = "纯图无底栏"
    var id: String { rawValue }
}

enum MarkupTool: String, CaseIterable, Identifiable {
    case rect = "红框"
    case arrow = "箭头"
    case step = "序号①"
    case highlight = "荧光笔"
    case text = "便签"
    case mosaic = "马赛克"
    case blur = "模糊"
    case blackout = "黑条"
    case none = "浏览"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .rect: return "rectangle"
        case .arrow: return "arrow.up.right"
        case .step: return "1.circle.fill"
        case .highlight: return "highlighter"
        case .text: return "text.bubble"
        case .mosaic: return "checkerboard.rectangle"
        case .blur: return "drop.halffull"
        case .blackout: return "rectangle.fill"
        case .none: return "cursorarrow"
        }
    }
}

struct ImageMarkup: Identifiable, Equatable {
    let id = UUID()
    let tool: MarkupTool
    let start: CGPoint
    let end: CGPoint
    var label: String = ""
    var isAutoSensitive: Bool = false
    var sensitiveTag: String = ""
}

/// 按需离线口播语音识别器：停说或关窗立即释放麦克风，零后台常驻
@MainActor
final class OnDemandSpeechRecognizer: ObservableObject {
    @Published var isListening = false
    @Published var statusHint = "点击「开始口播」说话，或在图上画红框 / 箭头 / 序号① / 荧光笔 / 马赛克"
    @Published var transcript = ""

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var prefixBeforeSession = ""

    deinit {
        audioEngine?.stop(); audioEngine?.inputNode.removeTap(onBus: 0); recognitionTask?.cancel()
    }

    func toggleListening() { isListening ? stopListening() : requestAndStart() }

    private func requestAndStart() {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self else { return }
                if status == .authorized { self.requestMicAndBegin() }
                else { self.statusHint = "未授予语音识别权限（仍可直接打字与涂鸦标注）" }
            }
        }
    }

    private func requestMicAndBegin() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: startAudioSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async { ok ? self?.startAudioSession() : (self?.statusHint = "未授予麦克风权限（仍可直接打字与涂鸦）") }
            }
        default: statusHint = "麦克风权限已关闭，请去隐私设置允许「棱影」或直接打字输入"
        }
    }

    private func startAudioSession() {
        stopListening()
        guard let recognizer = speechRecognizer, recognizer.isAvailable else { statusHint = "系统中文语音引擎暂不可用，可直接打字输入"; return }
        let engine = AVAudioEngine()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else { statusHint = "未检测到可用麦克风输入，请直接打字"; return }
        let existing = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        prefixBeforeSession = existing.isEmpty ? "" : (existing + " ")
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in req.append(buf) }
        do { engine.prepare(); try engine.start() } catch { input.removeTap(onBus: 0); statusHint = "麦克风启动失败：\(error.localizedDescription)"; return }

        audioEngine = engine; recognitionRequest = req; isListening = true
        statusHint = recognizer.supportsOnDeviceRecognition ? "正在离线听写… 说完点击「停止口播」" : "正在听写… 说完点击「停止口播」"
        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] res, err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let res {
                    self.transcript = self.prefixBeforeSession + res.bestTranscription.formattedString
                    if res.isFinal { self.stopListening() }
                }
                if let err, self.isListening {
                    let code = (err as NSError).code
                    if code != 216 && code != 203 { self.statusHint = "口播结束：\(err.localizedDescription)" }
                    self.stopListening()
                }
            }
        }
    }

    func stopListening() {
        if let e = audioEngine { e.stop(); e.inputNode.removeTap(onBus: 0) }
        recognitionRequest?.endAudio(); recognitionTask?.cancel()
        audioEngine = nil; recognitionRequest = nil; recognitionTask = nil
        if isListening { isListening = false; statusHint = "已停麦释放 · 可继续涂鸦或微调文字后保存" }
    }
}

/// 高清无损合成器：支持马赛克、荧光笔、红框、箭头、自动递增步骤序号①②③、文字便签，及字幕条/渐变卡/纯图导出
enum AnnotationImageRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    static func bakeMarkups(onto sourceImage: NSImage, markups: [ImageMarkup]) -> NSImage {
        guard !markups.isEmpty else { return sourceImage }
        let cg = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let w = CGFloat(cg?.width ?? Int(max(sourceImage.size.width, 640)))
        let h = CGFloat(cg?.height ?? Int(max(sourceImage.size.height, 400)))
        let s = max(1.0, min(w / 1000.0, 2.8))

        var pix: CGImage?
        if markups.contains(where: { $0.tool == .mosaic }), let cg, let filter = CIFilter(name: "CIPixellate") {
            let ci = CIImage(cgImage: cg)
            filter.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(max(12.0, round(20.0 * s)), forKey: kCIInputScaleKey)
            if let out = filter.outputImage?.cropped(to: ci.extent) { pix = ciContext.createCGImage(out, from: ci.extent) }
        }

        var blurImg: CGImage?
        if markups.contains(where: { $0.tool == .blur }), let cg, let filter = CIFilter(name: "CIGaussianBlur") {
            let ci = CIImage(cgImage: cg)
            filter.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
            filter.setValue(max(12.0, round(18.0 * s)), forKey: kCIInputRadiusKey)
            if let out = filter.outputImage?.cropped(to: ci.extent) { blurImg = ciContext.createCGImage(out, from: ci.extent) }
        }

        return drawBitmap(width: Int(ceil(w)), height: Int(ceil(h))) { ctx in
            sourceImage.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .sourceOver, fraction: 1)
            let red = NSColor(srgbRed: 0.98, green: 0.24, blue: 0.27, alpha: 0.96)
            let sw = max(3.0, round(4.5 * s))

            for it in markups where it.tool == .mosaic || it.tool == .blur || it.tool == .blackout {
                let r = denormRect(it.start, it.end, w, h)
                guard r.width >= 4 && r.height >= 4 else { continue }
                let clipPath = NSBezierPath(roundedRect: r, xRadius: round(4 * s), yRadius: round(4 * s))
                switch it.tool {
                case .mosaic:
                    if let pix {
                        ctx.saveGState()
                        clipPath.addClip()
                        ctx.draw(pix, in: CGRect(x: 0, y: 0, width: w, height: h))
                        ctx.restoreGState()
                    } else {
                        NSColor.darkGray.setFill()
                        clipPath.fill()
                    }
                case .blur:
                    if let blurImg {
                        ctx.saveGState()
                        clipPath.addClip()
                        ctx.draw(blurImg, in: CGRect(x: 0, y: 0, width: w, height: h))
                        ctx.restoreGState()
                    } else {
                        NSColor(srgbRed: 0.20, green: 0.22, blue: 0.26, alpha: 0.92).setFill()
                        clipPath.fill()
                    }
                case .blackout:
                    NSColor(srgbRed: 0.08, green: 0.09, blue: 0.11, alpha: 1.0).setFill()
                    clipPath.fill()
                default:
                    break
                }
            }

            for it in markups where it.tool == .highlight {
                let r = denormRect(it.start, it.end, w, h)
                guard r.width >= 4 && r.height >= 4 else { continue }
                NSColor(srgbRed: 1.0, green: 0.88, blue: 0.18, alpha: 0.38).setFill()
                NSBezierPath(roundedRect: r, xRadius: round(4 * s), yRadius: round(4 * s)).fill()
            }

            for it in markups {
                switch it.tool {
                case .rect:
                    let r = denormRect(it.start, it.end, w, h)
                    guard r.width >= 4 && r.height >= 4 else { continue }
                    let p = NSBezierPath(roundedRect: r, xRadius: round(6 * s), yRadius: round(6 * s))
                    p.lineWidth = sw; red.setStroke(); p.stroke()
                case .arrow:
                    drawArrow(from: denormPt(it.start, w, h), to: denormPt(it.end, w, h), lineWidth: sw, color: red)
                case .step:
                    let pt = denormPt(it.start, w, h)
                    let rad = max(14, round(18 * s))
                    let circle = NSRect(x: pt.x - rad, y: pt.y - rad, width: rad * 2, height: rad * 2)
                    red.setFill(); NSBezierPath(ovalIn: circle).fill()
                    let border = NSBezierPath(ovalIn: circle); border.lineWidth = max(2, round(2.5 * s))
                    NSColor.white.setStroke(); border.stroke()
                    let str = (it.label.isEmpty ? "1" : it.label) as NSString
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: round(rad * 1.15), weight: .bold), .foregroundColor: NSColor.white]
                    let ts = str.size(withAttributes: attrs)
                    str.draw(at: NSPoint(x: pt.x - ts.width / 2, y: pt.y - ts.height / 2), withAttributes: attrs)
                case .text:
                    let txt = it.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !txt.isEmpty else { continue }
                    let pt = denormPt(it.start, w, h)
                    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: round(18 * s), weight: .semibold), .foregroundColor: NSColor.white]
                    let ts = (txt as NSString).size(withAttributes: attrs)
                    let padX = round(12 * s), padY = round(6 * s)
                    let box = NSRect(x: min(max(pt.x - ts.width / 2 - padX, 8), max(8, w - ts.width - padX * 2 - 8)),
                                     y: min(max(pt.y - ts.height / 2 - padY, 8), max(8, h - ts.height - padY * 2 - 8)),
                                     width: ts.width + padX * 2, height: ts.height + padY * 2)
                    red.withAlphaComponent(0.92).setFill(); NSBezierPath(roundedRect: box, xRadius: round(8 * s), yRadius: round(8 * s)).fill()
                    (txt as NSString).draw(at: NSPoint(x: box.minX + padX, y: box.minY + padY), withAttributes: attrs)
                case .mosaic, .blur, .blackout, .highlight, .none: break
                }
            }
        }
    }

    static func render(sourceImage: NSImage, markups: [ImageMarkup] = [], note: String, style: AnnotationStyle) -> NSImage {
        let marked = bakeMarkups(onto: sourceImage, markups: markups)
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if style == .cleanOnly { return marked }
        let cg = marked.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let w = CGFloat(cg?.width ?? Int(max(marked.size.width, 640)))
        let h = CGFloat(cg?.height ?? Int(max(marked.size.height, 400)))
        return style == .subtitleBar ? renderSubtitleBar(marked, w, h, trimmed) : renderStudioCard(marked, w, h, trimmed)
    }

    private static func denormPt(_ n: CGPoint, _ w: CGFloat, _ h: CGFloat) -> CGPoint { CGPoint(x: n.x * w, y: (1 - n.y) * h) }
    private static func denormRect(_ a: CGPoint, _ b: CGPoint, _ w: CGFloat, _ h: CGFloat) -> NSRect {
        let p1 = denormPt(a, w, h), p2 = denormPt(b, w, h)
        return NSRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
    }

    private static func drawArrow(from p1: CGPoint, to p2: CGPoint, lineWidth: CGFloat, color: NSColor) {
        let dx = p2.x - p1.x, dy = p2.y - p1.y, len = hypot(dx, dy)
        guard len >= 8 else { return }
        let ang = atan2(dy, dx), hl = min(len * 0.45, max(lineWidth * 4.2, 16)), ha: CGFloat = .pi / 6.5
        let line = NSBezierPath(); line.move(to: p1); line.line(to: CGPoint(x: p2.x - cos(ang) * hl * 0.65, y: p2.y - sin(ang) * hl * 0.65))
        line.lineWidth = lineWidth; line.lineCapStyle = .round; color.setStroke(); line.stroke()
        let head = NSBezierPath(); head.move(to: p2)
        head.line(to: CGPoint(x: p2.x - cos(ang - ha) * hl, y: p2.y - sin(ang - ha) * hl))
        head.line(to: CGPoint(x: p2.x - cos(ang + ha) * hl, y: p2.y - sin(ang + ha) * hl))
        head.close(); color.setFill(); head.fill()
    }

    private static func renderSubtitleBar(_ src: NSImage, _ w: CGFloat, _ h: CGFloat, _ note: String) -> NSImage {
        let s = max(1.0, min(w / 1000.0, 2.6)), padX = round(34 * s), padY = round(24 * s), barW = round(6 * s), gap = round(16 * s)
        let para = NSMutableParagraphStyle(); para.lineSpacing = round(8 * s)
        let text = note.isEmpty ? "（未填写口播说明）" : note
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: round(26 * s), weight: .semibold), .foregroundColor: note.isEmpty ? NSColor.white.withAlphaComponent(0.55) : .white, .paragraphStyle: para]
        let maxW = max(160, w - padX * 2 - barW - gap)
        let tb = (text as NSString).boundingRect(with: NSSize(width: maxW, height: 1200), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
        let footH = max(round(88 * s), ceil(tb.height) + padY * 2 + round(22 * s))
        let totalW = ceil(w), totalH = ceil(h + footH)
        return drawBitmap(width: Int(totalW), height: Int(totalH)) { _ in
            NSColor(srgbRed: 0.09, green: 0.11, blue: 0.16, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()
            src.draw(in: NSRect(x: 0, y: footH, width: totalW, height: h), from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.white.withAlphaComponent(0.14).setFill(); NSRect(x: 0, y: footH - 1, width: totalW, height: max(1, round(1.5 * s))).fill()
            let barH = max(round(28 * s), ceil(tb.height))
            NSColor(srgbRed: 0.98, green: 0.32, blue: 0.34, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: padX, y: (footH - barH) / 2 + round(6 * s), width: barW, height: barH), xRadius: barW / 2, yRadius: barW / 2).fill()
            (text as NSString).draw(with: NSRect(x: padX + barW + gap, y: (footH - ceil(tb.height)) / 2 + round(6 * s), width: maxW, height: ceil(tb.height) + 4), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
            let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm"
            let stamp = "棱影 · \(df.string(from: Date()))" as NSString
            let sa: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: round(14 * s), weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.42)]
            stamp.draw(at: NSPoint(x: totalW - padX - stamp.size(withAttributes: sa).width, y: round(10 * s)), withAttributes: sa)
        }
    }

    private static func renderStudioCard(_ src: NSImage, _ w: CGFloat, _ h: CGFloat, _ note: String) -> NSImage {
        let s = max(1.0, min(w / 1000.0, 2.6)), pad = round(54 * s), cr = round(20 * s)
        let para = NSMutableParagraphStyle(); para.lineSpacing = round(8 * s); para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: round(25 * s), weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: para]
        let capH: CGFloat = note.isEmpty ? 0 : ceil((note as NSString).boundingRect(with: NSSize(width: max(200, w), height: 900), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs).height) + round(36 * s)
        let totalW = ceil(w + pad * 2), totalH = ceil(h + pad * 2 + capH)
        return drawBitmap(width: Int(totalW), height: Int(totalH)) { ctx in
            let colors = [NSColor(srgbRed: 0.10, green: 0.14, blue: 0.28, alpha: 1).cgColor, NSColor(srgbRed: 0.19, green: 0.25, blue: 0.48, alpha: 1).cgColor, NSColor(srgbRed: 0.30, green: 0.24, blue: 0.54, alpha: 1).cgColor] as CFArray
            ctx.drawLinearGradient(CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!, start: .zero, end: CGPoint(x: totalW, y: totalH), options: [])
            let imgR = NSRect(x: pad, y: pad + capH, width: w, height: h), clip = NSBezierPath(roundedRect: imgR, xRadius: cr, yRadius: cr)
            ctx.saveGState(); let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(0.42); sh.shadowOffset = NSSize(width: 0, height: -round(16 * s)); sh.shadowBlurRadius = round(34 * s); sh.set(); NSColor.black.setFill(); clip.fill(); ctx.restoreGState()
            ctx.saveGState(); clip.addClip(); src.draw(in: imgR, from: .zero, operation: .sourceOver, fraction: 1); ctx.restoreGState()
            clip.lineWidth = max(1.5, round(2 * s)); NSColor.white.withAlphaComponent(0.24).setStroke(); clip.stroke()
            if !note.isEmpty { (note as NSString).draw(with: NSRect(x: pad, y: round(pad * 0.65), width: max(200, w), height: capH), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs) }
        }
    }

    private static func drawBitmap(width: Int, height: Int, body: (CGContext) -> Void) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState(); let g = NSGraphicsContext(bitmapImageRep: rep)!; NSGraphicsContext.current = g; body(g.cgContext); NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: NSSize(width: width, height: height)); img.addRepresentation(rep); return img
    }

    static func savePNG(image: NSImage, toDirectory dir: String) throws -> String {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd_HHmmss"
        let url = URL(fileURLWithPath: dir).appendingPathComponent("口播批注_\(df.string(from: Date())).png")
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ControlForge.Annotator", code: 2, userInfo: [NSLocalizedDescriptionKey: "导出批注 PNG 失败"])
        }
        try png.write(to: url, options: .atomic)
        return url.path
    }
}

@MainActor
final class VoiceAnnotatorController {
    private var window: NSWindow?
    private var activeSpeech: OnDemandSpeechRecognizer?

    func open(imagePath: String, saveDirectory: String, deleteSourceAfterClose: Bool,
              initialSensitiveBoxes: [SensitiveBox] = [],
              onSaved: @escaping (_ savedPath: String, _ note: String, _ shouldPin: Bool, _ addToBasket: Bool) -> Void) {
        close()
        guard let sourceImage = NSImage(contentsOfFile: imagePath) else { return }
        let speech = OnDemandSpeechRecognizer()
        activeSpeech = speech
        let view = VoiceAnnotatorView(
            sourceImage: sourceImage,
            imagePath: imagePath,
            initialSensitiveBoxes: initialSensitiveBoxes,
            speech: speech,
            onFinish: { [weak self] style, markups, note, shouldPin, addToBasket in
                guard let self else { return }
                speech.stopListening()
                let rendered = AnnotationImageRenderer.render(sourceImage: sourceImage, markups: markups, note: note, style: style)
                if let saved = try? AnnotationImageRenderer.savePNG(image: rendered, toDirectory: saveDirectory) {
                    _ = SystemHardware.copyImageFileToPasteboard(path: saved)
                    onSaved(saved, note, shouldPin, addToBasket)
                }
                if deleteSourceAfterClose { try? FileManager.default.removeItem(atPath: imagePath) }
                self.close()
            },
            onCancel: { [weak self] in
                speech.stopListening()
                if deleteSourceAfterClose { try? FileManager.default.removeItem(atPath: imagePath) }
                self?.close()
            }
        )
        let win = NSWindow(contentViewController: NSHostingController(rootView: view))
        win.title = "口播与涂鸦批注 · 棱影 PrismCap"
        win.styleMask = [.titled, .closable, .resizable]
        win.isMovableByWindowBackground = false
        win.level = .floating
        win.minSize = NSSize(width: 660, height: 600)
        win.setContentSize(NSSize(width: 740, height: 660)); win.center()
        NSApp.activate(ignoringOtherApps: true); win.makeKeyAndOrderFront(nil)
        window = win
    }

    func close() { activeSpeech?.stopListening(); activeSpeech = nil; window?.orderOut(nil); window = nil }
}

private struct VoiceAnnotatorView: View {
    private static let redactionTools: [MarkupTool] = [.mosaic, .blur, .blackout]

    let sourceImage: NSImage
    let imagePath: String
    @ObservedObject var speech: OnDemandSpeechRecognizer
    let onFinish: (AnnotationStyle, [ImageMarkup], String, Bool, Bool) -> Void
    let onCancel: () -> Void

    @State private var style: AnnotationStyle = .subtitleBar
    @State private var activeTool: MarkupTool = .rect
    @State private var autoRedactStyle: MarkupTool = .mosaic
    @State private var markups: [ImageMarkup]
    @State private var redoStack: [ImageMarkup] = []
    @State private var draftMarkup: ImageMarkup?
    @State private var previewImage: NSImage
    @State private var stampText = "重点"
    @State private var alsoAddToBasket = false
    @State private var isScanningSensitive = false
    @State private var hasScannedSensitive: Bool
    @State private var cachedSensitiveBoxes: [SensitiveBox]

    init(sourceImage: NSImage, imagePath: String, initialSensitiveBoxes: [SensitiveBox], speech: OnDemandSpeechRecognizer,
         onFinish: @escaping (AnnotationStyle, [ImageMarkup], String, Bool, Bool) -> Void,
         onCancel: @escaping () -> Void) {
        self.sourceImage = sourceImage
        self.imagePath = imagePath
        self.speech = speech
        self.onFinish = onFinish
        self.onCancel = onCancel
        let initialMarkups = Self.makeSensitiveMarkups(from: initialSensitiveBoxes, style: .mosaic)
        _markups = State(initialValue: initialMarkups)
        _previewImage = State(initialValue: AnnotationImageRenderer.bakeMarkups(onto: sourceImage, markups: initialMarkups))
        _hasScannedSensitive = State(initialValue: !initialSensitiveBoxes.isEmpty)
        _cachedSensitiveBoxes = State(initialValue: initialSensitiveBoxes)
    }

    private static func makeSensitiveMarkups(from boxes: [SensitiveBox], style: MarkupTool) -> [ImageMarkup] {
        boxes.compactMap { box in
            // Vision 归一化坐标 y 轴自底向上，ImageMarkup 归一化坐标 y 轴自顶向下
            let x0 = max(0, min(1, box.x))
            let x1 = max(0, min(1, box.x + box.w))
            let y0 = max(0, min(1, 1.0 - (box.y + box.h)))
            let y1 = max(0, min(1, 1.0 - box.y))
            guard x1 - x0 > 0.002, y1 - y0 > 0.002 else { return nil }
            return ImageMarkup(
                tool: style,
                start: CGPoint(x: x0, y: y0),
                end: CGPoint(x: x1, y: y1),
                label: box.label,
                isAutoSensitive: true,
                sensitiveTag: box.kind
            )
        }
    }

    private var nextStepNumber: Int { markups.filter { $0.tool == .step }.count + 1 }
    private var autoSensitiveCount: Int { markups.filter(\.isAutoSensitive).count }
    private func rebake() { previewImage = AnnotationImageRenderer.bakeMarkups(onto: sourceImage, markups: markups) }

    private func switchAutoRedactStyle(to newStyle: MarkupTool) {
        autoRedactStyle = newStyle
        var changed = false
        markups = markups.map { m in
            guard m.isAutoSensitive, m.tool != newStyle else { return m }
            changed = true
            return ImageMarkup(tool: newStyle, start: m.start, end: m.end, label: m.label, isAutoSensitive: true, sensitiveTag: m.sensitiveTag)
        }
        if changed { rebake() }
    }

    private func triggerSmartRedaction() {
        guard !isScanningSensitive else { return }
        if hasScannedSensitive {
            let fresh = Self.makeSensitiveMarkups(from: cachedSensitiveBoxes, style: autoRedactStyle)
            if fresh.isEmpty {
                speech.statusHint = "未检测到手机号、身份证、密钥或金额等敏感信息"
                return
            }
            markups.removeAll { $0.isAutoSensitive }
            markups.insert(contentsOf: fresh, at: 0)
            redoStack.removeAll()
            rebake()
            speech.statusHint = "已自动遮罩 \(fresh.count) 处敏感信息（可切换样式或逐笔撤销）"
            return
        }

        isScanningSensitive = true
        speech.statusHint = "正在离线扫描敏感文本坐标…"
        let targetURL = URL(fileURLWithPath: imagePath)
        DispatchQueue.global(qos: .userInitiated).async {
            let scan = CaptureAnalyzer.quickScanImage(at: targetURL)
            DispatchQueue.main.async {
                self.isScanningSensitive = false
                self.hasScannedSensitive = true
                self.cachedSensitiveBoxes = scan.sensitiveBoxes
                let added = Self.makeSensitiveMarkups(from: scan.sensitiveBoxes, style: self.autoRedactStyle)
                if added.isEmpty {
                    self.speech.statusHint = "未检测到手机号、身份证、密钥或金额等敏感信息"
                } else {
                    self.markups.removeAll { $0.isAutoSensitive }
                    self.markups.insert(contentsOf: added, at: 0)
                    self.redoStack.removeAll()
                    self.rebake()
                    self.speech.statusHint = "已自动遮罩 \(added.count) 处敏感信息（可切换样式或逐笔撤销）"
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 9) {
            VStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(MarkupTool.allCases) { tool in
                        Button { activeTool = tool } label: {
                            HStack(spacing: 3) {
                                Image(systemName: tool.symbol).font(.system(size: 10, weight: .semibold))
                                Text(tool.rawValue).font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundColor(activeTool == tool ? .white : .primary)
                            .padding(.horizontal, 6.5).padding(.vertical, 4.5)
                            .background(activeTool == tool ? Color.accentColor : Color.primary.opacity(0.08))
                            .clipShape(Capsule())
                        }.buttonStyle(.plain)
                    }
                    Spacer(minLength: 4)
                    Button { if let last = markups.popLast() { redoStack.append(last); rebake() } } label: { Image(systemName: "arrow.uturn.backward") }
                        .keyboardShortcut("z", modifiers: .command).disabled(markups.isEmpty).controlSize(.small).help("撤销 (⌘Z)")
                    Button { if let next = redoStack.popLast() { markups.append(next); rebake() } } label: { Image(systemName: "arrow.uturn.forward") }
                        .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(redoStack.isEmpty).controlSize(.small).help("重做 (⇧⌘Z)")
                    Button("清空") { markups.removeAll(); redoStack.removeAll(); rebake() }.disabled(markups.isEmpty).controlSize(.small)
                }

                HStack(spacing: 8) {
                    Button { triggerSmartRedaction() } label: {
                        HStack(spacing: 4) {
                            if isScanningSensitive {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "eye.slash.fill").font(.system(size: 10.5, weight: .semibold))
                            }
                            Text(isScanningSensitive ? "扫描中…" : "智能脱敏").font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.orange.opacity(0.92))
                        .clipShape(Capsule())
                    }.buttonStyle(.plain).disabled(isScanningSensitive)

                    HStack(spacing: 3) {
                        Text("遮罩样式:").font(.system(size: 10.5)).foregroundColor(.secondary)
                        ForEach(Self.redactionTools) { t in
                            Button { switchAutoRedactStyle(to: t) } label: {
                                Text(t.rawValue)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundColor(autoRedactStyle == t ? .white : .primary)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(autoRedactStyle == t ? Color.secondary.opacity(0.85) : Color.primary.opacity(0.07))
                                    .clipShape(Capsule())
                            }.buttonStyle(.plain)
                        }
                    }

                    if autoSensitiveCount > 0 {
                        Text("已自动遮罩 \(autoSensitiveCount) 处")
                            .font(.system(size: 10.5)).foregroundColor(.orange)
                        Button("清空脱敏层") {
                            markups.removeAll { $0.isAutoSensitive }
                            redoStack.removeAll { $0.isAutoSensitive }
                            rebake()
                        }.font(.system(size: 10.5)).controlSize(.small)
                    }
                    Spacer()
                }
            }

            if activeTool == .text {
                HStack(spacing: 8) {
                    Text("便签内容:").font(.system(size: 11)).foregroundColor(.secondary)
                    TextField("输入文字后点击图中任意位置贴上", text: $stampText).textFieldStyle(.roundedBorder).font(.system(size: 11.5))
                }
            }

            GeometryReader { geo in
                let fit = aspectFitRect(sourceImage.size, geo.size)
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.10))
                    Image(nsImage: previewImage).resizable().frame(width: fit.width, height: fit.height).clipShape(RoundedRectangle(cornerRadius: 6)).position(x: fit.midX, y: fit.midY)
                    if let d = draftMarkup { DraftMarkupOverlay(markup: d, imageRect: fit) }
                    MarkupInputCaptureView(
                        enabled: activeTool != .none,
                        onDragChanged: { startPt, curPt in
                            guard activeTool != .none, fit.width > 4, fit.height > 4 else { return }
                            if activeTool == .step || activeTool == .text { return }
                            draftMarkup = ImageMarkup(tool: activeTool, start: norm(startPt, fit), end: norm(curPt, fit))
                        },
                        onDragEnded: { startPt, endPt in
                            guard activeTool != .none, fit.width > 4, fit.height > 4 else { draftMarkup = nil; return }
                            let s = norm(startPt, fit), e = norm(endPt, fit)
                            if activeTool == .step {
                                markups.append(ImageMarkup(tool: .step, start: e, end: e, label: "\(nextStepNumber)"))
                                redoStack.removeAll(); rebake()
                            } else if activeTool == .text {
                                let txt = stampText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !txt.isEmpty { markups.append(ImageMarkup(tool: .text, start: e, end: e, label: txt)); redoStack.removeAll(); rebake() }
                            } else if hypot(e.x - s.x, e.y - s.y) > 0.01 {
                                markups.append(ImageMarkup(tool: activeTool, start: s, end: e)); redoStack.removeAll(); rebake()
                            }
                            draftMarkup = nil
                        }
                    )
                }
            }.frame(minHeight: 300, maxHeight: .infinity)

            HStack(spacing: 10) {
                Picker("成图风格", selection: $style) { ForEach(AnnotationStyle.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).frame(width: 268)
                Spacer()
                Button { speech.toggleListening() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: speech.isListening ? "stop.circle.fill" : "mic.fill").font(.system(size: 13, weight: .semibold))
                        Text(speech.isListening ? "停止口播" : "开始口播说话").font(.system(size: 12, weight: .semibold))
                    }.foregroundColor(.white).padding(.horizontal, 13).padding(.vertical, 6.5)
                        .background(speech.isListening ? Color.red : Color.accentColor).clipShape(Capsule())
                }.buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Circle().fill(speech.isListening ? Color.red : Color.green).frame(width: 6, height: 6)
                    Text(speech.statusHint).font(.system(size: 11)).foregroundColor(.secondary)
                    Spacer()
                    if !speech.transcript.isEmpty {
                        Button("清空文字") { speech.transcript = "" }.font(.system(size: 11)).buttonStyle(.plain).foregroundColor(.secondary)
                    }
                }
                TextEditor(text: $speech.transcript).font(.system(size: 13)).frame(height: 62).padding(6)
                    .background(Color.primary.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(speech.isListening ? Color.red.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 10) {
                Toggle("同时加入 AI Agent 素材篮", isOn: $alsoAddToBasket).font(.system(size: 11.5))
                Spacer()
                Button("取消", action: onCancel).keyboardShortcut(.cancelAction)
                Button("保存并钉屏") { onFinish(style, markups, speech.transcript, true, alsoAddToBasket) }
                Button("保存并复制") { onFinish(style, markups, speech.transcript, false, alsoAddToBasket) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(15).frame(minWidth: 640, minHeight: 580)
    }

    private func aspectFitRect(_ img: CGSize, _ box: CGSize) -> CGRect {
        let sc = min(max(20, box.width - 20) / max(1, img.width), max(20, box.height - 20) / max(1, img.height))
        let w = img.width * sc, h = img.height * sc
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }
    private func norm(_ p: CGPoint, _ r: CGRect) -> CGPoint {
        CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
    }
}

private struct DraftMarkupOverlay: View {
    let markup: ImageMarkup
    let imageRect: CGRect
    var body: some View {
        let p1 = CGPoint(x: imageRect.minX + markup.start.x * imageRect.width, y: imageRect.minY + markup.start.y * imageRect.height)
        let p2 = CGPoint(x: imageRect.minX + markup.end.x * imageRect.width, y: imageRect.minY + markup.end.y * imageRect.height)
        let box = CGRect(x: min(p1.x, p2.x), y: min(p1.y, p2.y), width: abs(p2.x - p1.x), height: abs(p2.y - p1.y))
        Canvas { ctx, _ in
            switch markup.tool {
            case .rect: ctx.stroke(Path(roundedRect: box, cornerRadius: 4), with: .color(.red), lineWidth: 2.5)
            case .highlight: ctx.fill(Path(roundedRect: box, cornerRadius: 3), with: .color(.yellow.opacity(0.4)))
            case .mosaic, .blur:
                let p = Path(roundedRect: box, cornerRadius: 3)
                ctx.fill(p, with: .color(.black.opacity(markup.tool == .blur ? 0.30 : 0.45)))
                ctx.stroke(p, with: .color(.white.opacity(0.8)), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
            case .blackout:
                let p = Path(roundedRect: box, cornerRadius: 3)
                ctx.fill(p, with: .color(.black.opacity(0.86)))
                ctx.stroke(p, with: .color(.white.opacity(0.45)), lineWidth: 1)
            case .arrow:
                var l = Path(); l.move(to: p1); l.addLine(to: p2)
                ctx.stroke(l, with: .color(.red), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                let a = atan2(p2.y - p1.y, p2.x - p1.x), len: CGFloat = 13
                var h = Path(); h.move(to: p2)
                h.addLine(to: CGPoint(x: p2.x - cos(a - 0.5) * len, y: p2.y - sin(a - 0.5) * len))
                h.addLine(to: CGPoint(x: p2.x - cos(a + 0.5) * len, y: p2.y - sin(a + 0.5) * len)); h.closeSubpath()
                ctx.fill(h, with: .color(.red))
            case .step, .text, .none: break
            }
        }.allowsHitTesting(false)
    }
}

/// 原生 AppKit 画布鼠标捕获层：彻底拦截窗口拖动并切换十字准星，保证涂鸦拖拽零干扰
private struct MarkupInputCaptureView: NSViewRepresentable {
    let enabled: Bool
    let onDragChanged: (CGPoint, CGPoint) -> Void
    let onDragEnded: (CGPoint, CGPoint) -> Void

    func makeNSView(context: Context) -> CaptureNSView { CaptureNSView() }
    func updateNSView(_ v: CaptureNSView, context: Context) {
        v.isCaptureEnabled = enabled; v.onDragChanged = onDragChanged; v.onDragEnded = onDragEnded
        v.window?.invalidateCursorRects(for: v)
    }

    final class CaptureNSView: NSView {
        var isCaptureEnabled = true
        var onDragChanged: ((CGPoint, CGPoint) -> Void)?
        var onDragEnded: ((CGPoint, CGPoint) -> Void)?
        private var startPt: CGPoint?

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { if isCaptureEnabled { addCursorRect(bounds, cursor: .crosshair) } }
        override func hitTest(_ point: NSPoint) -> NSView? { isCaptureEnabled ? super.hitTest(point) : nil }

        override func mouseDown(with event: NSEvent) {
            guard isCaptureEnabled else { super.mouseDown(with: event); return }
            let p = convert(event.locationInWindow, from: nil)
            startPt = p
            onDragChanged?(p, p)
        }
        override func mouseDragged(with event: NSEvent) {
            guard isCaptureEnabled, let s = startPt else { return }
            onDragChanged?(s, convert(event.locationInWindow, from: nil))
        }
        override func mouseUp(with event: NSEvent) {
            guard isCaptureEnabled, let s = startPt else { return }
            startPt = nil
            onDragEnded?(s, convert(event.locationInWindow, from: nil))
        }
    }
}
