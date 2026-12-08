import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Vision

// MARK: - 共享模型（规则分析、格式化与防重名改名全部复用 Rust 跨平台核心）

struct CaptureContext: Equatable, Hashable {
    let appName: String?
    let windowTitle: String?
}

enum CaptureNamingStyle: String, CaseIterable, Identifiable {
    case dateFirst = "date_first"
    case kindFirst = "kind_first"
    case contentDateFirst = "content_date_first"
    var id: String { rawValue }
    var displayName: String {
        switch self { case .dateFirst: return "日期在前"; case .kindFirst: return "类型在前"; case .contentDateFirst: return "优先内容日期" }
    }
    static func from(_ raw: String?) -> Self { raw.flatMap(Self.init(rawValue:)) ?? .dateFirst }
}

enum CaptureSourceKind: String {
    case screenshot, recording, sysaudioRecording, voiceAnnotated
    var rustValue: String {
        switch self {
        case .screenshot: return "screenshot"
        case .recording: return "recording"
        case .sysaudioRecording: return "sysaudio_recording"
        case .voiceAnnotated: return "voice_annotated"
        }
    }
    static func infer(fromFileURL url: URL, kindHint: String? = nil, modeHint: String? = nil) -> Self {
        let ext = url.pathExtension.lowercased(), name = url.lastPathComponent
        if kindHint == "recording" || ["mov", "mp4", "m4v"].contains(ext) {
            return (modeHint?.contains("sysaudio") == true || name.hasPrefix("内录")) ? .sysaudioRecording : .recording
        }
        return (modeHint == "voice_annotated" || name.hasPrefix("口播")) ? .voiceAnnotated : .screenshot
    }
}

struct SensitiveBox: Codable, Equatable, Identifiable {
    var id: String { "\(kind)_\(Int(x * 1000))_\(Int(y * 1000))_\(Int(w * 1000))" }
    let kind: String
    let label: String
    let maskedPreview: String
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let blockIndex: Int?
    let charStart: Int?
    let charEnd: Int?

    enum CodingKeys: String, CodingKey {
        case kind, label
        case maskedPreview = "masked_preview"
        case x, y, w, h
        case blockIndex = "block_index"
        case charStart = "char_start"
        case charEnd = "char_end"
    }

    init(
        kind: String,
        label: String,
        maskedPreview: String,
        x: Double,
        y: Double,
        w: Double,
        h: Double,
        blockIndex: Int? = nil,
        charStart: Int? = nil,
        charEnd: Int? = nil
    ) {
        self.kind = kind
        self.label = label
        self.maskedPreview = maskedPreview
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.blockIndex = blockIndex
        self.charStart = charStart
        self.charEnd = charEnd
    }
}

struct DetectedQRCode: Equatable, Identifiable {
    var id: String { payload }
    let payload: String
    let isURL: Bool
    let isPaymentLike: Bool
}

enum RedactionStyle: String, CaseIterable, Identifiable {
    case mosaic = "马赛克"
    case blur = "高斯模糊"
    case blackout = "密文黑条"
    var id: String { rawValue }
}

struct CaptureAnalysisResult: Equatable {
    let displayTitle: String
    let category: String
    let appName: String?
    let windowTitle: String?
    let capturedDate: Date
    let contentDate: String?
    let summary: String
    let confidence: Double
    let shouldRename: Bool
    let suggestedFileName: String
    let sensitiveBoxes: [SensitiveBox]
    let ocrText: String
    let amountCents: Int64?
    let invoiceNo: String?
    let qrCodes: [DetectedQRCode]
    let storyboardPath: String?
    let keyframeTimeline: String?

    init(
        displayTitle: String,
        category: String,
        appName: String?,
        windowTitle: String?,
        capturedDate: Date,
        contentDate: String?,
        summary: String,
        confidence: Double,
        shouldRename: Bool,
        suggestedFileName: String,
        sensitiveBoxes: [SensitiveBox] = [],
        ocrText: String = "",
        amountCents: Int64? = nil,
        invoiceNo: String? = nil,
        qrCodes: [DetectedQRCode] = [],
        storyboardPath: String? = nil,
        keyframeTimeline: String? = nil
    ) {
        self.displayTitle = displayTitle
        self.category = category
        self.appName = appName
        self.windowTitle = windowTitle
        self.capturedDate = capturedDate
        self.contentDate = contentDate
        self.summary = summary
        self.confidence = confidence
        self.shouldRename = shouldRename
        self.suggestedFileName = suggestedFileName
        self.sensitiveBoxes = sensitiveBoxes
        self.ocrText = ocrText
        self.amountCents = amountCents
        self.invoiceNo = invoiceNo
        self.qrCodes = qrCodes
        self.storyboardPath = storyboardPath
        self.keyframeTimeline = keyframeTimeline
    }
}

// MARK: - macOS 前景窗口上下文采集与录屏追踪

enum CaptureContextCollector {
    private static let ignoredOwners: Set<String> = [
        "Window Server", "Dock", "Control Center", "ControlCenter",
        "Notification Center", "NotificationCenter", "Spotlight",
        "SystemUIServer", "loginwindow", "Screenshot", "screencaptureui",
    ]

    static func captureCurrentContext(region: CGRect? = nil, excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier) -> CaptureContext {
        let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        struct Cand { let owner: String; let title: String; let overlap: CGFloat; let order: Int }
        var cands: [Cand] = []
        for (idx, info) in rawList.enumerated() {
            guard (info[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != excludingPID,
                  let owner = info[kCGWindowOwnerName as String] as? String, !owner.isEmpty, !ignoredOwners.contains(owner),
                  (info[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.05,
                  let bDict = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: bDict as CFDictionary),
                  bounds.width >= 60, bounds.height >= 40 else { continue }
            let overlap: CGFloat = region.map { let inter = bounds.intersection($0); return inter.isNull ? 0 : inter.width * inter.height } ?? (bounds.width * bounds.height)
            if region != nil && overlap <= 0 { continue }
            cands.append(Cand(owner: owner, title: (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines), overlap: overlap, order: idx))
        }
        guard let best = (region != nil ? cands.max(by: { $0.overlap < $1.overlap }) : cands.first(where: { !$0.title.isEmpty }) ?? cands.first) else {
            return CaptureContext(appName: nil, windowTitle: nil)
        }
        return CaptureContext(appName: best.owner, windowTitle: best.title.isEmpty ? nil : best.title)
    }
}

final class RecordingContextTracker {
    private let region: CGRect?
    private let lock = NSLock()
    private var counts: [CaptureContext: Int] = [:]
    init(region: CGRect?) { self.region = region }
    func sample() {
        let ctx = CaptureContextCollector.captureCurrentContext(region: region)
        guard ctx.appName != nil || ctx.windowTitle != nil else { return }
        lock.lock(); counts[ctx, default: 0] += 1; lock.unlock()
    }
    func finish() -> CaptureContext? {
        lock.lock(); let snap = counts; lock.unlock()
        return snap.max(by: { $0.value < $1.value })?.key
    }
}

// MARK: - Rust 核心桥接 + macOS Vision 原生抽帧分析

enum CaptureAnalyzer {
    private static let supportedImageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "tiff", "bmp"]
    private static let supportedVideoExts: Set<String> = ["mov", "mp4", "m4v"]
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private struct VideoKeyframe {
        let timeSec: Double
        let image: CGImage
        let previewText: String
    }

    static func isSupportedMedia(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return supportedImageExts.contains(ext) || supportedVideoExts.contains(ext)
    }

    private static func callRust(_ fn: (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?, payload: [String: Any]) -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else { return nil }
        let out: String? = str.withCString { ptr in
            guard let resPtr = fn(ptr) else { return nil }
            defer { cf_string_free(resPtr) }
            return String(cString: resPtr)
        }
        guard let out, let outData = out.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: outData)) as? [String: Any]
    }

    static func resolveCapturedDate(for url: URL, explicit: Date? = nil) -> Date {
        if let explicit { return explicit }
        let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return vals?.creationDate ?? vals?.contentModificationDate ?? Date()
    }

    private static func appSupportSubdir(_ name: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("ControlForge/\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func writePNG(cgImage: CGImage, to url: URL) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    private struct RecognizedBlockEntry {
        let recognizedText: VNRecognizedText
        let trimmedText: String
    }

    private struct VisionExtractResult {
        let blocks: [[String: Any]]
        let recognizedEntries: [RecognizedBlockEntry]
        let barcodes: [[String: Any]]
        let hasQR: Bool
        let qrCodes: [DetectedQRCode]
        let stddev: Double
    }

    private static func visionExtract(cgImage: CGImage) -> VisionExtractResult {
        var blocks: [[String: Any]] = []
        var recognizedEntries: [RecognizedBlockEntry] = []
        var barcodes: [[String: Any]] = []
        var hasQR = false
        var qrCodes: [DetectedQRCode] = []
        var seenPayloads: Set<String> = []

        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .accurate; textReq.usesLanguageCorrection = true; textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        let barReq = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([textReq, barReq])

        for obs in (textReq.results ?? []) {
            if let top = obs.topCandidates(1).first {
                let t = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    let b = obs.boundingBox
                    blocks.append(["text": t, "x": b.origin.x, "y": b.origin.y, "w": b.width, "h": b.height, "confidence": Double(top.confidence)])
                    recognizedEntries.append(RecognizedBlockEntry(recognizedText: top, trimmedText: t))
                }
            }
        }
        for obs in (barReq.results ?? []) {
            let b = obs.boundingBox
            barcodes.append(["w": b.width, "h": b.height, "confidence": Double(obs.confidence)])
            if obs.symbology == .qr { hasQR = true }
            if let rawPayload = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawPayload.isEmpty, seenPayloads.insert(rawPayload).inserted {
                let lower = rawPayload.lowercased()
                let isURL = lower.hasPrefix("http://") || lower.hasPrefix("https://")
                let payHints = ["wxp://", "alipays://", "qr.alipay", "tenpay", "pay"]
                let isPaymentLike = payHints.contains { lower.contains($0) }
                qrCodes.append(DetectedQRCode(payload: rawPayload, isURL: isURL, isPaymentLike: isPaymentLike))
            }
        }
        return VisionExtractResult(
            blocks: blocks,
            recognizedEntries: recognizedEntries,
            barcodes: barcodes,
            hasQR: hasQR,
            qrCodes: qrCodes,
            stddev: grayscaleStdDev(cgImage)
        )
    }

    private static func frameLuma8x8(_ cg: CGImage) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 64)
        guard let ctx = CGContext(data: &buf, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return buf }
        ctx.interpolationQuality = .low; ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        return buf
    }

    private static func grayscaleStdDev(_ cg: CGImage) -> Double {
        let vals = frameLuma8x8(cg).map(Double.init)
        let mean = vals.reduce(0, +) / 64.0
        return sqrt(vals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / 64.0)
    }

    private static func frameMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
        zip(a, b).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / 64.0
    }

    static func analyzeFile(at url: URL, kindHint: String? = nil, modeHint: String? = nil, capturedDate: Date? = nil, context: CaptureContext? = nil, spokenNote: String? = nil, style: CaptureNamingStyle = .dateFirst) -> CaptureAnalysisResult {
        let sourceKind = CaptureSourceKind.infer(fromFileURL: url, kindHint: kindHint, modeHint: modeHint)
        let date = resolveCapturedDate(for: url, explicit: capturedDate)
        let tz = TimeZone.current.secondsFromGMT(for: date)
        let epoch = Int64(date.timeIntervalSince1970)
        var base: [String: Any] = [
            "original_filename": url.lastPathComponent,
            "source_kind": sourceKind.rustValue,
            "captured_epoch": epoch,
            "tz_offset_secs": tz,
            "naming_style": style.rawValue,
        ]
        if let modeHint { base["mode_hint"] = modeHint }
        if let ctx = context, ctx.appName != nil || ctx.windowTitle != nil {
            var c: [String: Any] = [:]
            if let a = ctx.appName { c["app_name"] = a }
            if let w = ctx.windowTitle { c["window_title"] = w }
            base["context"] = c
        }
        if let note = spokenNote, !note.isEmpty { base["spoken_note"] = note }

        let dict: [String: Any]?
        var qrCodes: [DetectedQRCode] = []
        var storyboardPath: String?
        var keyframeTimeline: String?
        var recognizedEntries: [RecognizedBlockEntry] = []

        if supportedVideoExts.contains(url.pathExtension.lowercased()) {
            let vid = extractVideoFramesPayload(url: url)
            base["frames"] = vid.payloads
            qrCodes = vid.qrCodes
            if !vid.keyframes.isEmpty {
                storyboardPath = renderStoryboardContactSheet(keyframes: vid.keyframes, videoURL: url)
                keyframeTimeline = vid.keyframes.map { kf in
                    let preview = kf.previewText.isEmpty ? "画面变化" : kf.previewText
                    return "[\(formatTimestamp(kf.timeSec))] \(preview)"
                }.joined(separator: "\n")
            }
            dict = callRust(cf_analyze_video_frames_json, payload: base)
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let v = visionExtract(cgImage: cg)
            qrCodes = v.qrCodes
            recognizedEntries = v.recognizedEntries
            base["blocks"] = v.blocks; base["barcodes"] = v.barcodes; base["has_qr_code"] = v.hasQR
            base["image_stats"] = ["grayscale_stddev": v.stddev]
            dict = callRust(cf_analyze_text_layout_json, payload: base)
        } else {
            dict = nil
        }
        return parseResult(
            dict,
            fallbackURL: url,
            capturedDate: date,
            sourceKind: sourceKind,
            qrCodes: qrCodes,
            storyboardPath: storyboardPath,
            keyframeTimeline: keyframeTimeline,
            recognizedEntries: recognizedEntries
        )
    }

    /// 单次轻量扫描图片：返回敏感框、OCR 全文与二维码列表
    static func quickScanImage(at url: URL) -> (sensitiveBoxes: [SensitiveBox], ocrText: String, qrCodes: [DetectedQRCode]) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return ([], "", [])
        }
        let v = visionExtract(cgImage: cg)
        let date = resolveCapturedDate(for: url)
        let payload: [String: Any] = [
            "original_filename": url.lastPathComponent,
            "source_kind": CaptureSourceKind.infer(fromFileURL: url).rustValue,
            "captured_epoch": Int64(date.timeIntervalSince1970),
            "tz_offset_secs": TimeZone.current.secondsFromGMT(for: date),
            "naming_style": CaptureNamingStyle.dateFirst.rawValue,
            "blocks": v.blocks,
            "barcodes": v.barcodes,
            "has_qr_code": v.hasQR,
            "image_stats": ["grayscale_stddev": v.stddev],
        ]
        guard let dict = callRust(cf_analyze_text_layout_json, payload: payload),
              dict["ok"] as? Bool == true else {
            let fallbackText = v.blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return ([], fallbackText, v.qrCodes)
        }
        let boxes = parseSensitiveBoxes(dict["sensitive_boxes"], recognizedEntries: v.recognizedEntries)
        let ocrText = dict["ocr_text"] as? String ?? ""
        return (boxes, ocrText, v.qrCodes)
    }

    /// 局部无损脱敏渲染：仅在命中敏感矩形内应用马赛克/高斯模糊/密文黑条，其余像素 100% 保留
    static func renderRedactedCopy(from sourcePath: String, boxes: [SensitiveBox], style: RedactionStyle = .mosaic, saveToPath: String? = nil) -> String? {
        let srcURL = URL(fileURLWithPath: sourcePath)
        guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        let imgW = cg.width, imgH = cg.height
        guard imgW > 0, imgH > 0,
              let ctx = CGContext(
                data: nil,
                width: imgW,
                height: imgH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        let fullRect = CGRect(x: 0, y: 0, width: imgW, height: imgH)
        ctx.draw(cg, in: fullRect)

        let scaleFactor = max(1.0, min(CGFloat(imgW) / 1000.0, 2.8))
        var filteredCG: CGImage?
        if !boxes.isEmpty && style != .blackout {
            let ci = CIImage(cgImage: cg)
            switch style {
            case .mosaic:
                if let f = CIFilter(name: "CIPixellate") {
                    f.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
                    f.setValue(max(12.0, round(22.0 * scaleFactor)), forKey: kCIInputScaleKey)
                    if let out = f.outputImage?.cropped(to: ci.extent) {
                        filteredCG = ciContext.createCGImage(out, from: ci.extent)
                    }
                }
            case .blur:
                if let f = CIFilter(name: "CIGaussianBlur") {
                    f.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
                    f.setValue(max(12.0, round(18.0 * scaleFactor)), forKey: kCIInputRadiusKey)
                    if let out = f.outputImage?.cropped(to: ci.extent) {
                        filteredCG = ciContext.createCGImage(out, from: ci.extent)
                    }
                }
            case .blackout:
                break
            }
        }

        // Vision 与未翻转 CGContext 的 y 轴均以左下角为原点，归一化坐标可直接乘宽高映射
        for box in boxes {
            let rawRect = CGRect(
                x: box.x * Double(imgW),
                y: box.y * Double(imgH),
                width: box.w * Double(imgW),
                height: box.h * Double(imgH)
            )
            let r = rawRect.intersection(fullRect)
            guard !r.isNull, r.width >= 2, r.height >= 2 else { continue }
            let rad = min(round(4.0 * scaleFactor), min(r.width, r.height) * 0.25)
            let clipPath = CGPath(roundedRect: r, cornerWidth: rad, cornerHeight: rad, transform: nil)
            ctx.saveGState()
            ctx.addPath(clipPath)
            ctx.clip()
            switch style {
            case .mosaic, .blur:
                if let filteredCG {
                    ctx.draw(filteredCG, in: fullRect)
                } else {
                    ctx.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.14, alpha: 1))
                    ctx.fill(r)
                }
            case .blackout:
                ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
                ctx.fill(r)
            }
            ctx.restoreGState()
        }

        guard let outCG = ctx.makeImage() else { return nil }
        let outURL: URL
        if let custom = saveToPath, !custom.isEmpty {
            outURL = URL(fileURLWithPath: custom)
        } else {
            let base = srcURL.deletingPathExtension().lastPathComponent
            outURL = appSupportSubdir("redacted").appendingPathComponent("\(base)_已脱敏.png")
        }
        return writePNG(cgImage: outCG, to: outURL) ? outURL.path : nil
    }

    private static func formatTimestamp(_ sec: Double) -> String {
        let total = max(0, Int(round(sec)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func summarizeFrameText(_ blocks: [[String: Any]]) -> String {
        let sorted = blocks.sorted {
            let y0 = ($0["y"] as? Double ?? 0)
            let y1 = ($1["y"] as? Double ?? 0)
            if abs(y0 - y1) > 0.02 { return y0 > y1 }
            return ($0["x"] as? Double ?? 0) < ($1["x"] as? Double ?? 0)
        }
        var picked: [String] = []
        for b in sorted {
            guard let t = (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  t.count >= 2 else { continue }
            picked.append(t)
            if picked.joined(separator: " ").count >= 34 || picked.count >= 2 { break }
        }
        let joined = picked.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.count > 40 { return String(joined.prefix(39)) + "…" }
        return joined
    }

    private static func extractVideoFramesPayload(url: URL) -> (payloads: [[String: Any]], keyframes: [VideoKeyframe], qrCodes: [DetectedQRCode]) {
        let asset = AVURLAsset(url: url)
        let dur = CMTimeGetSeconds(asset.duration)
        guard dur.isFinite, dur > 0 else { return ([], [], []) }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        let ratios: [Double] = dur < 8 ? [0.15, 0.5, 0.85] : (dur < 30 ? [0.1, 0.3, 0.5, 0.7, 0.9] : [0.08, 0.22, 0.38, 0.54, 0.70, 0.86, 0.95])
        var payloads: [[String: Any]] = []
        var keyframes: [VideoKeyframe] = []
        var qrCodes: [DetectedQRCode] = []
        var seenQR: Set<String> = []
        var prevLuma: [UInt8]?
        for r in ratios {
            var actual = CMTime.zero
            guard let cg = try? gen.copyCGImage(at: CMTime(seconds: dur * r, preferredTimescale: 600), actualTime: &actual) else { continue }
            let luma = frameLuma8x8(cg)
            if let prev = prevLuma, frameMAD(prev, luma) < 6.0, !payloads.isEmpty {
                payloads[payloads.count - 1]["weight"] = (payloads[payloads.count - 1]["weight"] as? Int ?? 1) + 1
                continue
            }
            prevLuma = luma
            let v = visionExtract(cgImage: cg)
            let actualSec = CMTimeGetSeconds(actual)
            let timeSec = (actualSec.isFinite && actualSec >= 0) ? actualSec : (dur * r)
            keyframes.append(VideoKeyframe(timeSec: timeSec, image: cg, previewText: summarizeFrameText(v.blocks)))
            for qr in v.qrCodes where seenQR.insert(qr.payload).inserted { qrCodes.append(qr) }
            payloads.append(["weight": 1, "blocks": v.blocks, "barcodes": v.barcodes, "has_qr_code": v.hasQR, "image_stats": ["grayscale_stddev": v.stddev]])
        }
        return (payloads, keyframes, qrCodes)
    }

    /// 纯 CoreGraphics 生成视频故事板拼图（最多 6 格，每格 480×270 黑底等比缩放 + 左上角时间戳）
    private static func renderStoryboardContactSheet(keyframes: [VideoKeyframe], videoURL: URL) -> String? {
        let frames = Array(keyframes.prefix(6))
        guard !frames.isEmpty else { return nil }
        let cellW = 480
        let cellH = 270
        let cols = frames.count <= 2 ? frames.count : (frames.count == 4 ? 2 : 3)
        let rows = (frames.count + cols - 1) / cols
        let canvasW = cols * cellW
        let canvasH = rows * cellH

        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        let stampAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]

        for (idx, frame) in frames.enumerated() {
            let col = idx % cols
            let row = idx / cols
            let cellRect = CGRect(
                x: col * cellW,
                y: canvasH - (row + 1) * cellH,
                width: cellW,
                height: cellH
            )
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(cellRect)

            let iw = CGFloat(max(1, frame.image.width))
            let ih = CGFloat(max(1, frame.image.height))
            let scale = min(CGFloat(cellW) / iw, CGFloat(cellH) / ih)
            let dw = iw * scale
            let dh = ih * scale
            let drawRect = CGRect(
                x: cellRect.minX + (CGFloat(cellW) - dw) / 2.0,
                y: cellRect.minY + (CGFloat(cellH) - dh) / 2.0,
                width: dw,
                height: dh
            )
            ctx.draw(frame.image, in: drawRect)

            // 格子分隔细线
            ctx.setStrokeColor(CGColor(gray: 1.0, alpha: 0.14))
            ctx.setLineWidth(1)
            ctx.stroke(cellRect.insetBy(dx: 0.5, dy: 0.5))

            // 左上角半透明黑底白字时间戳
            let ts = formatTimestamp(frame.timeSec) as NSString
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let tsSize = ts.size(withAttributes: stampAttrs)
            let padX: CGFloat = 8
            let padY: CGFloat = 4
            let badgeW = tsSize.width + padX * 2
            let badgeH = tsSize.height + padY * 2
            let badgeRect = NSRect(
                x: cellRect.minX + 10,
                y: cellRect.maxY - 10 - badgeH,
                width: badgeW,
                height: badgeH
            )
            NSColor.black.withAlphaComponent(0.72).setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5).fill()
            ts.draw(at: NSPoint(x: badgeRect.minX + padX, y: badgeRect.minY + padY), withAttributes: stampAttrs)
            NSGraphicsContext.restoreGraphicsState()
        }

        guard let outCG = ctx.makeImage() else { return nil }
        let baseName = videoURL.deletingPathExtension().lastPathComponent
        let outURL = appSupportSubdir("storyboards").appendingPathComponent("\(baseName)_storyboard.png")
        return writePNG(cgImage: outCG, to: outURL) ? outURL.path : nil
    }

    private static func scalarRange(in raw: String, trimmed: String, charStart: Int, charEnd: Int) -> Range<String.Index>? {
        guard charStart >= 0, charEnd > charStart,
              let baseRange = raw.range(of: trimmed),
              let baseStart = baseRange.lowerBound.samePosition(in: raw.unicodeScalars),
              let baseEnd = baseRange.upperBound.samePosition(in: raw.unicodeScalars) else { return nil }
        let scalars = raw.unicodeScalars
        let total = scalars.distance(from: baseStart, to: baseEnd)
        guard charEnd <= total else { return nil }
        let loScalar = scalars.index(baseStart, offsetBy: charStart)
        let hiScalar = scalars.index(baseStart, offsetBy: charEnd)

        var loIdx = loScalar.samePosition(in: raw)
        if loIdx == nil {
            var cur = baseRange.lowerBound
            while cur < baseRange.upperBound {
                let next = raw.index(after: cur)
                if let ns = next.samePosition(in: scalars), ns > loScalar { break }
                cur = next
            }
            loIdx = cur
        }

        var hiIdx = hiScalar.samePosition(in: raw)
        if hiIdx == nil, let start = loIdx {
            var cur = start
            while cur < baseRange.upperBound {
                cur = raw.index(after: cur)
                if let cs = cur.samePosition(in: scalars), cs >= hiScalar { break }
            }
            hiIdx = cur
        }

        guard let lo = loIdx, let hi = hiIdx, lo < hi else { return nil }
        return lo..<hi
    }

    private static func refineSensitiveRect(
        blockIndex: Int?,
        charStart: Int?,
        charEnd: Int?,
        fallback: (x: Double, y: Double, w: Double, h: Double),
        recognizedEntries: [RecognizedBlockEntry]
    ) -> (x: Double, y: Double, w: Double, h: Double) {
        guard let bIdx = blockIndex, let cStart = charStart, let cEnd = charEnd,
              bIdx >= 0, bIdx < recognizedEntries.count else {
            return fallback
        }
        let entry = recognizedEntries[bIdx]
        guard let range = scalarRange(in: entry.recognizedText.string, trimmed: entry.trimmedText, charStart: cStart, charEnd: cEnd),
              let obsBox = try? entry.recognizedText.boundingBox(for: range) else {
            return fallback
        }
        let rect = obsBox.boundingBox
        guard rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0 else {
            return fallback
        }
        // Vision 与全链路 SensitiveBox 均以左下角为原点，加小幅安全外扩防止边缘字符漏遮
        let padX = 0.004
        let padY = 0.002
        let x0 = max(0.0, min(1.0, Double(rect.minX) - padX))
        let y0 = max(0.0, min(1.0, Double(rect.minY) - padY))
        let x1 = max(x0, min(1.0, Double(rect.maxX) + padX))
        let y1 = max(y0, min(1.0, Double(rect.maxY) + padY))
        let nw = x1 - x0
        let nh = y1 - y0
        guard nw > 0, nh > 0 else { return fallback }
        return (x0, y0, nw, nh)
    }

    private static func parseSensitiveBoxes(_ raw: Any?, recognizedEntries: [RecognizedBlockEntry] = []) -> [SensitiveBox] {
        guard let arr = raw as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            guard let kind = item["kind"] as? String,
                  let label = item["label"] as? String,
                  let preview = item["masked_preview"] as? String,
                  let x = (item["x"] as? NSNumber)?.doubleValue,
                  let y = (item["y"] as? NSNumber)?.doubleValue,
                  let w = (item["w"] as? NSNumber)?.doubleValue,
                  let h = (item["h"] as? NSNumber)?.doubleValue else {
                return nil
            }
            let blockIndex = (item["block_index"] as? NSNumber)?.intValue
            let charStart = (item["char_start"] as? NSNumber)?.intValue
            let charEnd = (item["char_end"] as? NSNumber)?.intValue
            let refined = refineSensitiveRect(
                blockIndex: blockIndex,
                charStart: charStart,
                charEnd: charEnd,
                fallback: (x, y, w, h),
                recognizedEntries: recognizedEntries
            )
            return SensitiveBox(
                kind: kind,
                label: label,
                maskedPreview: preview,
                x: refined.x,
                y: refined.y,
                w: refined.w,
                h: refined.h,
                blockIndex: blockIndex,
                charStart: charStart,
                charEnd: charEnd
            )
        }
    }

    private static func parseResult(
        _ d: [String: Any]?,
        fallbackURL: URL,
        capturedDate: Date,
        sourceKind: CaptureSourceKind,
        qrCodes: [DetectedQRCode] = [],
        storyboardPath: String? = nil,
        keyframeTimeline: String? = nil,
        recognizedEntries: [RecognizedBlockEntry] = []
    ) -> CaptureAnalysisResult {
        guard let d, d["ok"] as? Bool == true else {
            return CaptureAnalysisResult(
                displayTitle: "",
                category: sourceKind == .recording || sourceKind == .sysaudioRecording ? "录屏" : "截屏",
                appName: nil,
                windowTitle: nil,
                capturedDate: capturedDate,
                contentDate: nil,
                summary: "",
                confidence: 0.1,
                shouldRename: false,
                suggestedFileName: fallbackURL.lastPathComponent,
                qrCodes: qrCodes,
                storyboardPath: storyboardPath,
                keyframeTimeline: keyframeTimeline
            )
        }
        let rawInv = d["invoice_no"] as? String
        let invoiceNo = (rawInv?.isEmpty == false) ? rawInv : nil
        return CaptureAnalysisResult(
            displayTitle: d["display_title"] as? String ?? "",
            category: d["category"] as? String ?? "截屏",
            appName: d["app_name"] as? String,
            windowTitle: d["window_title"] as? String,
            capturedDate: capturedDate,
            contentDate: d["content_date"] as? String,
            summary: d["summary"] as? String ?? "",
            confidence: d["confidence"] as? Double ?? 0.1,
            shouldRename: d["should_rename"] as? Bool ?? false,
            suggestedFileName: d["suggested_filename"] as? String ?? fallbackURL.lastPathComponent,
            sensitiveBoxes: parseSensitiveBoxes(d["sensitive_boxes"], recognizedEntries: recognizedEntries),
            ocrText: d["ocr_text"] as? String ?? "",
            amountCents: (d["amount_cents"] as? NSNumber)?.int64Value,
            invoiceNo: invoiceNo,
            qrCodes: qrCodes,
            storyboardPath: storyboardPath,
            keyframeTimeline: keyframeTimeline
        )
    }

    static func suggestedFileName(for result: CaptureAnalysisResult, originalURL: URL, style: CaptureNamingStyle, sourceKind: CaptureSourceKind) -> String {
        let tz = TimeZone.current.secondsFromGMT(for: result.capturedDate)
        var analysis: [String: Any] = [
            "display_title": result.displayTitle, "category": result.category,
            "confidence": result.confidence, "should_rename": result.shouldRename,
        ]
        if let cd = result.contentDate { analysis["content_date"] = cd }
        let payload: [String: Any] = [
            "original_filename": originalURL.lastPathComponent, "source_kind": sourceKind.rustValue,
            "captured_epoch": Int64(result.capturedDate.timeIntervalSince1970), "tz_offset_secs": tz,
            "naming_style": style.rawValue, "analysis": analysis,
        ]
        return callRust(cf_format_capture_filename_json, payload: payload)?["suggested_filename"] as? String ?? originalURL.lastPathComponent
    }

    static func batchRename(mode: String, pairs: [(from: String, to: String)]) -> (applied: [BatchRenamePair], failed: Int) {
        let req: [String: Any] = ["mode": mode, "pairs": pairs.map { ["from": $0.from, "to": $0.to] }]
        guard let res = callRust(cf_batch_rename_json, payload: req), res["ok"] as? Bool == true else { return ([], pairs.count) }
        let applied = ((res["applied"] as? [[String: Any]]) ?? []).compactMap { item -> BatchRenamePair? in
            guard let f = item["from"] as? String, let t = item["to"] as? String else { return nil }
            return mode == "undo" ? BatchRenamePair(oldPath: t, newPath: f) : BatchRenamePair(oldPath: f, newPath: t)
        }
        return (applied, res["failed"] as? Int ?? 0)
    }
}

// MARK: - Spotlight 注释与旧文件批量整理扫描

struct BatchOrganizerItem: Identifiable, Equatable {
    let id = UUID()
    let originalURL: URL
    let sourceKind: CaptureSourceKind
    let analysis: CaptureAnalysisResult
    var suggestedFileName: String
    var isSelected: Bool
    var skipReason: String?
    var originalFileName: String { originalURL.lastPathComponent }
    var hasNameChange: Bool { suggestedFileName != originalFileName }
}

struct BatchRenamePair: Equatable { let oldPath: String; let newPath: String }

enum CaptureFileOperations {
    static func safeRenameFile(at url: URL, toFileName targetName: String) -> URL? {
        let target = url.deletingLastPathComponent().appendingPathComponent(targetName).path
        let res = CaptureAnalyzer.batchRename(mode: "rename", pairs: [(url.path, target)])
        return res.applied.first.map { URL(fileURLWithPath: $0.newPath) }
    }

    static func writeSpotlightComment(for url: URL, result: CaptureAnalysisResult) {
        var parts = ["分类:\(result.category)"]
        if !result.displayTitle.isEmpty { parts.append("主题:\(result.displayTitle)") }
        if let cd = result.contentDate, !cd.isEmpty { parts.append("内容日期:\(cd)") }
        if let app = result.appName, !app.isEmpty { parts.append("应用:\(app)") }
        if !result.summary.isEmpty { parts.append("摘要:\(result.summary)") }
        let comment = parts.joined(separator: " | ")
        guard let data = try? PropertyListSerialization.data(fromPropertyList: comment, format: .binary, options: 0) else { return }
        _ = data.withUnsafeBytes { raw in
            setxattr(url.path, "com.apple.metadata:kMDItemFinderComment", raw.baseAddress, raw.count, 0, 0)
        }
    }

    static func scanFolder(_ folderURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        return entries.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && CaptureAnalyzer.isSupportedMedia($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func evaluateFile(_ url: URL, namingStyle: CaptureNamingStyle) -> BatchOrganizerItem {
        let kind = CaptureSourceKind.infer(fromFileURL: url)
        let res = CaptureAnalyzer.analyzeFile(at: url, style: namingStyle)
        let changed = res.suggestedFileName != url.lastPathComponent
        let reason: String? = !res.shouldRename ? "内容信息不足（保守保留）" : (changed ? nil : "名称已规范")
        return BatchOrganizerItem(originalURL: url, sourceKind: kind, analysis: res, suggestedFileName: res.suggestedFileName, isSelected: res.shouldRename && changed, skipReason: reason)
    }
}
