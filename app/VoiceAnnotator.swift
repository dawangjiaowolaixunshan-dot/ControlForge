import AppKit
import AVFoundation
import Foundation
import Speech
import SwiftUI

enum AnnotationStyle: String, CaseIterable, Identifiable {
    case subtitleBar = "字幕批注条"
    case studioCard = "大片渐变卡"

    var id: String { rawValue }
}

/// 按需口播语音识别器：仅在点击说话时临时启动 AVAudioEngine，停说或关窗立即彻底释麦，平时零后台常驻。
@MainActor
final class OnDemandSpeechRecognizer: ObservableObject {
    @Published var isListening = false
    @Published var statusHint = "点击下方「开始口播」说话，或直接打字输入批注"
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
                    self.statusHint = "未授予语音识别权限（仍可直接打字批注，或去系统设置开启语音识别）"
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
                        self.statusHint = "未授予麦克风权限（仍可直接手动输入批注文字）"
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
                    // 正常取消不报错误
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
            statusHint = "已停麦释放 · 可微调文字后保存或一键复制"
        }
    }
}

/// 高清无损合成器：把口播文字渲染成精致的「字幕批注条」或「大片渐变卡」。
enum AnnotationImageRenderer {
    static func render(sourceImage: NSImage, note: String, style: AnnotationStyle) -> NSImage {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let cgSource = sourceImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let pixelW = CGFloat(cgSource?.width ?? Int(max(sourceImage.size.width, 640)))
        let pixelH = CGFloat(cgSource?.height ?? Int(max(sourceImage.size.height, 400)))

        switch style {
        case .subtitleBar:
            return renderSubtitleBar(source: sourceImage, width: pixelW, height: pixelH, note: trimmed)
        case .studioCard:
            return renderStudioCard(source: sourceImage, width: pixelW, height: pixelH, note: trimmed)
        }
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
            // 底部深邃字幕背板
            NSColor(srgbRed: 0.09, green: 0.11, blue: 0.16, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()

            // 原图完整无损绘制在上方
            source.draw(
                in: NSRect(x: 0, y: footerH, width: totalW, height: height),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )

            // 顶部分隔微光细线
            NSColor.white.withAlphaComponent(0.14).setFill()
            NSRect(x: 0, y: footerH - 1, width: totalW, height: max(1, round(1.5 * baseScale))).fill()

            // 左侧珊瑚红强调竖条
            let barH = max(round(28 * baseScale), ceil(textBounds.height))
            let barY = (footerH - barH) / 2 + round(6 * baseScale)
            let barPath = NSBezierPath(
                roundedRect: NSRect(x: padX, y: barY, width: accentBarW, height: barH),
                xRadius: accentBarW / 2,
                yRadius: accentBarW / 2
            )
            NSColor(srgbRed: 0.98, green: 0.32, blue: 0.34, alpha: 1).setFill()
            barPath.fill()

            // 批注正文
            let textRect = NSRect(
                x: padX + accentBarW + accentGap,
                y: (footerH - ceil(textBounds.height)) / 2 + round(6 * baseScale),
                width: maxTextW,
                height: ceil(textBounds.height) + 4
            )
            (displayText as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)

            // 右下角极简时间徽章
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
            // 深蓝紫现代渐变背景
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

            // 立体软阴影
            ctx.saveGState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.42)
            shadow.shadowOffset = NSSize(width: 0, height: -round(16 * baseScale))
            shadow.shadowBlurRadius = round(34 * baseScale)
            shadow.set()
            NSColor.black.setFill()
            clipPath.fill()
            ctx.restoreGState()

            // 圆角原图
            ctx.saveGState()
            clipPath.addClip()
            source.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            ctx.restoreGState()

            // 细微高光描边
            clipPath.lineWidth = max(1.5, round(2 * baseScale))
            NSColor.white.withAlphaComponent(0.24).setStroke()
            clipPath.stroke()

            // 下方居中电影字幕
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

/// 独立口播批注窗口管理器：关闭立刻停麦并销毁窗口，零后台驻留。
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
            onFinish: { [weak self] style, note, shouldPin, addToBasket in
                guard let self else { return }
                speech.stopListening()
                let rendered = AnnotationImageRenderer.render(
                    sourceImage: sourceImage,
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
        win.title = "口播批注截图 · 控台"
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.level = .floating
        win.setContentSize(NSSize(width: 560, height: 520))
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
    let onFinish: (AnnotationStyle, String, Bool, Bool) -> Void
    let onCancel: () -> Void

    @State private var style: AnnotationStyle = .subtitleBar
    @State private var alsoAddToBasket = false

    private var previewImage: NSImage {
        AnnotationImageRenderer.render(sourceImage: sourceImage, note: speech.transcript, style: style)
    }

    var body: some View {
        VStack(spacing: 12) {
            // 顶部实时效果预览
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.08))
                Image(nsImage: previewImage)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(10)
            }
            .frame(height: 260)

            // 模板切换 + 口播录制主按钮
            HStack(spacing: 10) {
                Picker("风格", selection: $style) {
                    ForEach(AnnotationStyle.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 196)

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
                    .frame(height: 68)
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
                Toggle("同时加入 AI 视频素材篮", isOn: $alsoAddToBasket)
                    .font(.system(size: 11.5))

                Spacer()

                Button("取消") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)

                Button("保存并钉屏") {
                    onFinish(style, speech.transcript, true, alsoAddToBasket)
                }

                Button("保存并复制") {
                    onFinish(style, speech.transcript, false, alsoAddToBasket)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 520)
    }
}
