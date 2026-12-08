import AppKit
import AVFoundation
import CoreGraphics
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

    private static func visionExtract(cgImage: CGImage) -> (blocks: [[String: Any]], barcodes: [[String: Any]], hasQR: Bool, stddev: Double) {
        var blocks: [[String: Any]] = []
        var barcodes: [[String: Any]] = []
        var hasQR = false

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
                }
            }
        }
        for obs in (barReq.results ?? []) {
            let b = obs.boundingBox
            barcodes.append(["w": b.width, "h": b.height, "confidence": Double(obs.confidence)])
            if obs.symbology == .qr { hasQR = true }
        }
        return (blocks, barcodes, hasQR, grayscaleStdDev(cgImage))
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
        if supportedVideoExts.contains(url.pathExtension.lowercased()) {
            base["frames"] = extractVideoFramesPayload(url: url)
            dict = callRust(cf_analyze_video_frames_json, payload: base)
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let v = visionExtract(cgImage: cg)
            base["blocks"] = v.blocks; base["barcodes"] = v.barcodes; base["has_qr_code"] = v.hasQR
            base["image_stats"] = ["grayscale_stddev": v.stddev]
            dict = callRust(cf_analyze_text_layout_json, payload: base)
        } else {
            dict = nil
        }
        return parseResult(dict, fallbackURL: url, capturedDate: date, sourceKind: sourceKind)
    }

    private static func extractVideoFramesPayload(url: URL) -> [[String: Any]] {
        let asset = AVURLAsset(url: url)
        let dur = CMTimeGetSeconds(asset.duration)
        guard dur.isFinite, dur > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        let ratios: [Double] = dur < 8 ? [0.15, 0.5, 0.85] : (dur < 30 ? [0.1, 0.3, 0.5, 0.7, 0.9] : [0.08, 0.22, 0.38, 0.54, 0.70, 0.86, 0.95])
        var frames: [[String: Any]] = []
        var prevLuma: [UInt8]?
        for r in ratios {
            guard let cg = try? gen.copyCGImage(at: CMTime(seconds: dur * r, preferredTimescale: 600), actualTime: nil) else { continue }
            let luma = frameLuma8x8(cg)
            if let prev = prevLuma, frameMAD(prev, luma) < 6.0, !frames.isEmpty {
                frames[frames.count - 1]["weight"] = (frames[frames.count - 1]["weight"] as? Int ?? 1) + 1
                continue
            }
            prevLuma = luma
            let v = visionExtract(cgImage: cg)
            frames.append(["weight": 1, "blocks": v.blocks, "barcodes": v.barcodes, "has_qr_code": v.hasQR, "image_stats": ["grayscale_stddev": v.stddev]])
        }
        return frames
    }

    private static func parseResult(_ d: [String: Any]?, fallbackURL: URL, capturedDate: Date, sourceKind: CaptureSourceKind) -> CaptureAnalysisResult {
        guard let d, d["ok"] as? Bool == true else {
            return CaptureAnalysisResult(displayTitle: "", category: sourceKind == .recording || sourceKind == .sysaudioRecording ? "录屏" : "截屏", appName: nil, windowTitle: nil, capturedDate: capturedDate, contentDate: nil, summary: "", confidence: 0.1, shouldRename: false, suggestedFileName: fallbackURL.lastPathComponent)
        }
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
            suggestedFileName: d["suggested_filename"] as? String ?? fallbackURL.lastPathComponent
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
