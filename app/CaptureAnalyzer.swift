import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import NaturalLanguage
import Vision

// MARK: - 数据结构与枚举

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
        switch self {
        case .dateFirst: return "日期在前"
        case .kindFirst: return "类型在前"
        case .contentDateFirst: return "优先内容日期"
        }
    }

    static func from(_ raw: String?) -> CaptureNamingStyle {
        guard let raw, let style = CaptureNamingStyle(rawValue: raw) else {
            return .dateFirst
        }
        return style
    }
}

enum CaptureSourceKind: String {
    case screenshot
    case recording
    case sysaudioRecording
    case voiceAnnotated

    var defaultCategory: String {
        switch self {
        case .screenshot, .voiceAnnotated: return "截屏"
        case .recording, .sysaudioRecording: return "录屏"
        }
    }

    var kindPrefix: String {
        switch self {
        case .screenshot: return "截屏"
        case .recording: return "录屏"
        case .sysaudioRecording: return "内录"
        case .voiceAnnotated: return "口播"
        }
    }

    static func infer(fromFileURL url: URL, kindHint: String? = nil, modeHint: String? = nil) -> CaptureSourceKind {
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent
        if kindHint == "recording" || ["mov", "mp4", "m4v"].contains(ext) {
            if modeHint?.contains("sysaudio") == true || name.hasPrefix("内录") {
                return .sysaudioRecording
            }
            return .recording
        }
        if modeHint == "voice_annotated" || name.hasPrefix("口播") {
            return .voiceAnnotated
        }
        return .screenshot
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

    var shouldRename: Bool {
        let cleaned = CaptureNameFormatter.sanitizeTitle(displayTitle)
        return confidence >= CaptureAnalyzer.renameConfidenceThreshold && cleaned.count >= 2
    }
}

// MARK: - 拍摄上下文采集与录屏追踪

enum CaptureContextCollector {
    private static let ignoredOwners: Set<String> = [
        "Window Server", "Dock", "Control Center", "ControlCenter",
        "Notification Center", "NotificationCenter", "Spotlight",
        "SystemUIServer", "loginwindow", "Screenshot", "screencaptureui"
    ]

    private static let appAliases: [String: String] = [
        "Google Chrome": "Chrome",
        "Chromium": "Chromium",
        "Visual Studio Code": "VSCode",
        "Code": "VSCode",
        "Code - Insiders": "VSCode",
        "WeChat": "微信",
        "WeCom": "企微",
        "企业微信": "企微",
        "DingTalk": "钉钉",
        "Feishu": "飞书",
        "Lark": "飞书",
        "Finder": "访达",
        "Messages": "信息",
        "Notes": "备忘录",
        "Preview": "预览",
        "Terminal": "终端",
        "Microsoft Edge": "Edge",
        "WPS Office": "WPS",
        "Microsoft Excel": "Excel",
        "Microsoft Word": "Word",
        "Microsoft PowerPoint": "PowerPoint",
        "System Settings": "系统设置",
        "System Preferences": "系统设置",
        "Activity Monitor": "活动监视器",
        "Mail": "邮件",
        "Calendar": "日历",
        "Reminders": "提醒事项"
    ]

    private static let titleSuffixes: [String] = [
        " - Google Chrome", " — Google Chrome", " - Chromium",
        " — Safari", " - Safari",
        " - Visual Studio Code", " — Visual Studio Code",
        " - Cursor", " — Cursor",
        " - Microsoft Edge", " — Microsoft Edge",
        " - Arc", " — Arc",
        " - Firefox", " — Firefox", " — Mozilla Firefox",
        " - WPS Office", " — WPS Office",
        " — 访达", " - Finder",
        " - Xcode", " - Terminal", " - iTerm2",
        " - 微信", " - 企业微信", " - 钉钉", " - 飞书",
        " - Slack", " - Telegram", " - QQ",
        " - Notion", " - Obsidian", " - Preview", " - 预览"
    ]

    static func captureCurrentContext(
        region: CGRect? = nil,
        excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) -> CaptureContext {
        let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []

        struct CandidateWindow {
            let pid: pid_t
            let owner: String
            let title: String
            let bounds: CGRect
        }

        var candidates: [CandidateWindow] = []
        candidates.reserveCapacity(16)

        for info in rawList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != excludingPID,
                  let owner = info[kCGWindowOwnerName as String] as? String,
                  !ignoredOwners.contains(owner) else {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 40, bounds.height >= 40 else {
                continue
            }
            let title = (info[kCGWindowName as String] as? String) ?? ""
            candidates.append(CandidateWindow(pid: pid, owner: owner, title: title, bounds: bounds))
        }

        var picked: CandidateWindow?
        if let region, region.width > 4, region.height > 4 {
            var bestArea: CGFloat = 0
            for win in candidates {
                let inter = win.bounds.intersection(region)
                guard !inter.isNull && !inter.isEmpty else { continue }
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    picked = win
                }
            }
        }

        if picked == nil {
            if let frontApp = NSWorkspace.shared.frontmostApplication,
               frontApp.processIdentifier != excludingPID {
                let frontPID = frontApp.processIdentifier
                if let match = candidates.first(where: { $0.pid == frontPID && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                    ?? candidates.first(where: { $0.pid == frontPID }) {
                    picked = match
                } else if let localized = frontApp.localizedName {
                    let app = cleanAppName(localized)
                    return CaptureContext(appName: app, windowTitle: nil)
                }
            }
        }

        if picked == nil {
            picked = candidates.first(where: { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? candidates.first
        }

        guard let win = picked else {
            return CaptureContext(appName: nil, windowTitle: nil)
        }
        let cleanedApp = cleanAppName(win.owner)
        let cleanedTitle = cleanWindowTitle(win.title, rawOwner: win.owner, cleanedApp: cleanedApp)
        return CaptureContext(appName: cleanedApp, windowTitle: cleanedTitle)
    }

    static func cleanAppName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return appAliases[trimmed] ?? trimmed
    }

    static func cleanWindowTitle(_ raw: String?, rawOwner: String? = nil, cleanedApp: String? = nil) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }

        // 清理未读数前缀与编辑状态标记
        let prefixPatterns = [
            #"^\(\d+\)\s*"#,
            #"^\[\d+\]\s*"#,
            #"^（\d+条?未读）\s*"#,
            #"^[●•▪▫◆◇]\s*"#,
            #"^\[\*\]\s*"#
        ]
        for p in prefixPatterns {
            if let regex = try? NSRegularExpression(pattern: p) {
                let range = NSRange(location: 0, length: title.utf16.count)
                title = regex.stringByReplacingMatches(in: title, range: range, withTemplate: "")
            }
        }

        let dirtyTokens = ["(未保存)", "（未保存）", "(Edited)", "[Edited]", " — 已编辑", " - Edited", " - 已修改"]
        for tok in dirtyTokens {
            title = title.replacingOccurrences(of: tok, with: "")
        }

        for suffix in titleSuffixes {
            if title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count))
                break
            }
        }
        for appCandidate in [rawOwner, cleanedApp].compactMap({ $0 }) {
            for sep in [" - ", " — ", " | "] {
                let tail = sep + appCandidate
                if title.hasSuffix(tail) {
                    title = String(title.dropLast(tail.count))
                }
            }
        }

        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        if let cleanedApp, title.caseInsensitiveCompare(cleanedApp) == .orderedSame {
            return nil
        }
        if let rawOwner, title.caseInsensitiveCompare(rawOwner) == .orderedSame {
            return nil
        }
        return title
    }
}

final class RecordingContextTracker {
    private let lock = NSLock()
    private var counts: [CaptureContext: Int] = [:]
    private let region: CGRect?
    private let excludingPID: pid_t

    init(region: CGRect? = nil, excludingPID: pid_t = ProcessInfo.processInfo.processIdentifier) {
        self.region = region
        self.excludingPID = excludingPID
    }

    func sample() {
        let ctx = CaptureContextCollector.captureCurrentContext(region: region, excludingPID: excludingPID)
        guard ctx.appName != nil || ctx.windowTitle != nil else { return }
        lock.lock()
        counts[ctx, default: 0] += 1
        lock.unlock()
    }

    func finish() -> CaptureContext? {
        lock.lock()
        let snapshot = counts
        counts.removeAll(keepingCapacity: false)
        lock.unlock()

        guard !snapshot.isEmpty else { return nil }
        return snapshot.max { lhs, rhs in
            if lhs.value != rhs.value {
                return lhs.value < rhs.value
            }
            let lhsHasTitle = (lhs.key.windowTitle?.isEmpty == false)
            let rhsHasTitle = (rhs.key.windowTitle?.isEmpty == false)
            if lhsHasTitle != rhsHasTitle {
                return !lhsHasTitle && rhsHasTitle
            }
            return false
        }?.key
    }
}

// MARK: - 核心离线分析引擎

enum CaptureAnalyzer {
    static let renameConfidenceThreshold: Double = 0.35
    static let supportedImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "tiff", "tif"]
    static let supportedVideoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    static var supportedAllExtensions: Set<String> {
        supportedImageExtensions.union(supportedVideoExtensions)
    }

    struct OCRTextBlock {
        let text: String
        let boundingBox: CGRect // Vision 归一化坐标（左下角为原点）
        let confidence: Float
    }

    struct LogicalRow {
        let text: String
        let minY: CGFloat
        let midY: CGFloat
        let maxY: CGFloat
        let maxHeight: CGFloat
        let avgConfidence: Float
    }

    // MARK: - 公开分析入口

    static func analyzeFile(
        at url: URL,
        kindHint: String? = nil,
        modeHint: String? = nil,
        capturedDate: Date? = nil,
        context: CaptureContext? = nil,
        spokenNote: String? = nil
    ) -> CaptureAnalysisResult {
        let sourceKind = CaptureSourceKind.infer(fromFileURL: url, kindHint: kindHint, modeHint: modeHint)
        let resolvedDate = capturedDate ?? resolveCapturedDate(for: url)
        let ext = url.pathExtension.lowercased()

        if supportedVideoExtensions.contains(ext) {
            return analyzeVideoFile(
                at: url,
                sourceKind: sourceKind,
                capturedDate: resolvedDate,
                context: context
            )
        }
        return analyzeImageFile(
            at: url,
            sourceKind: sourceKind,
            capturedDate: resolvedDate,
            context: context,
            spokenNote: spokenNote
        )
    }

    static func analyzeImageFile(
        at url: URL,
        sourceKind: CaptureSourceKind = .screenshot,
        capturedDate: Date,
        context: CaptureContext? = nil,
        spokenNote: String? = nil
    ) -> CaptureAnalysisResult {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return CaptureAnalysisResult(
                displayTitle: "",
                category: sourceKind.defaultCategory,
                appName: context?.appName,
                windowTitle: context?.windowTitle,
                capturedDate: capturedDate,
                contentDate: nil,
                summary: "",
                confidence: 0.0
            )
        }
        return analyzeCGImage(
            cgImage,
            sourceKind: sourceKind,
            capturedDate: capturedDate,
            context: context,
            spokenNote: spokenNote
        )
    }

    static func analyzeCGImage(
        _ cgImage: CGImage,
        sourceKind: CaptureSourceKind = .screenshot,
        capturedDate: Date,
        context: CaptureContext? = nil,
        spokenNote: String? = nil
    ) -> CaptureAnalysisResult {
        let visionOutput = performVisionOCRAndBarcodes(on: cgImage)
        let cleanedNote = cleanSpokenNote(spokenNote)

        // 过滤顶部 4% 系统菜单栏/状态栏与极底部 3% 导航杂字
        let contentBlocks = visionOutput.blocks.filter { !isSystemChromeBlock($0) }
        let rows = buildLogicalRows(from: contentBlocks)
        let meaningfulRows = rows.filter { !isNoiseLine($0.text) }

        let contentDate = extractContentDate(from: rows, referenceDate: capturedDate)
        let summaryText = buildSummary(from: meaningfulRows, fallbackNote: cleanedNote)

        // 若有口播批注：优先提取口播前 18 字作主标题，同时保留画面识别的分类与内容日期
        let scene = classifyAndExtractTitle(
            blocks: contentBlocks,
            rows: rows,
            meaningfulRows: meaningfulRows,
            barcodes: visionOutput.barcodes,
            sourceKind: sourceKind,
            context: context
        )

        if let noteTitle = cleanedNote, !noteTitle.isEmpty {
            let finalCategory = scene.category == "截屏" ? "截屏" : scene.category
            let finalSummary = summaryText.isEmpty ? noteTitle : summaryText
            return CaptureAnalysisResult(
                displayTitle: String(noteTitle.prefix(18)),
                category: finalCategory,
                appName: context?.appName,
                windowTitle: context?.windowTitle,
                capturedDate: capturedDate,
                contentDate: contentDate,
                summary: finalSummary,
                confidence: max(0.88, scene.confidence)
            )
        }

        // 若无字或极少有效文字，且不是纯二维码，则检查像素方差并回退 VNClassifyImageRequest
        let effectiveCharCount = meaningfulRows.reduce(0) { $0 + $1.text.count }
        if scene.confidence < renameConfidenceThreshold && effectiveCharCount < 4 {
            let variance = computeGrayscaleStdDev(cgImage)
            if variance < 5.5 {
                // 纯白 / 纯色 / 极低信息量空白图：保守回退不乱改名
                return CaptureAnalysisResult(
                    displayTitle: "",
                    category: sourceKind.defaultCategory,
                    appName: context?.appName,
                    windowTitle: context?.windowTitle,
                    capturedDate: capturedDate,
                    contentDate: contentDate,
                    summary: "",
                    confidence: 0.08
                )
            }

            if let classified = classifyVisualImage(cgImage) {
                let title = classified.label
                return CaptureAnalysisResult(
                    displayTitle: title,
                    category: classified.category,
                    appName: context?.appName,
                    windowTitle: context?.windowTitle,
                    capturedDate: capturedDate,
                    contentDate: contentDate,
                    summary: summaryText.isEmpty ? title : summaryText,
                    confidence: classified.confidence
                )
            }
        }

        return CaptureAnalysisResult(
            displayTitle: scene.confidence >= renameConfidenceThreshold ? scene.title : "",
            category: scene.category,
            appName: context?.appName,
            windowTitle: context?.windowTitle,
            capturedDate: capturedDate,
            contentDate: contentDate,
            summary: summaryText.isEmpty ? scene.title : summaryText,
            confidence: scene.confidence
        )
    }

    // MARK: - 视频（录屏）自适应抽帧 + MAD 去重 + 跨帧投票

    static func analyzeVideoFile(
        at url: URL,
        sourceKind: CaptureSourceKind = .recording,
        capturedDate: Date,
        context: CaptureContext? = nil
    ) -> CaptureAnalysisResult {
        let asset = AVURLAsset(url: url)
        let durationSecs = loadAssetDurationSeconds(asset)
        guard durationSecs > 0.05 else {
            return CaptureAnalysisResult(
                displayTitle: "",
                category: sourceKind.defaultCategory,
                appName: context?.appName,
                windowTitle: context?.windowTitle,
                capturedDate: capturedDate,
                contentDate: nil,
                summary: "",
                confidence: 0.0
            )
        }

        let ratios: [Double]
        if durationSecs < 1.0 {
            ratios = [0.50]
        } else if durationSecs <= 10.0 {
            ratios = [0.15, 0.50, 0.85]
        } else if durationSecs <= 120.0 {
            ratios = [0.10, 0.30, 0.50, 0.70, 0.90]
        } else {
            ratios = [0.08, 0.22, 0.36, 0.50, 0.64, 0.78, 0.92]
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 720)
        let tolerance = CMTime(seconds: min(0.5, max(0.05, durationSecs * 0.04)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        struct FrameVote {
            var result: CaptureAnalysisResult
            var weight: Int
        }

        var prevThumb: [UInt8]? = nil
        var votes: [FrameVote] = []

        for ratio in ratios {
            let time = CMTime(seconds: durationSecs * ratio, preferredTimescale: 600)
            guard let cgFrame = try? copyFrameSynchronously(generator: generator, at: time) else {
                continue
            }
            let thumb = make8x8GrayscaleThumbnail(cgFrame)
            if let prev = prevThumb, computeMAD(prev, thumb) < 4.0, !votes.isEmpty {
                // 画面几乎静止，跳过重复 OCR 并将上一帧票数 +1
                votes[votes.count - 1].weight += 1
                continue
            }
            prevThumb = thumb
            let frameResult = analyzeCGImage(
                cgFrame,
                sourceKind: sourceKind,
                capturedDate: capturedDate,
                context: context,
                spokenNote: nil
            )
            votes.append(FrameVote(result: frameResult, weight: 1))
        }

        guard !votes.isEmpty else {
            return CaptureAnalysisResult(
                displayTitle: "",
                category: sourceKind.defaultCategory,
                appName: context?.appName,
                windowTitle: context?.windowTitle,
                capturedDate: capturedDate,
                contentDate: nil,
                summary: "",
                confidence: 0.0
            )
        }

        // 跨帧投票聚合候选标题、分类与内容日期
        var categoryScores: [String: Double] = [:]
        var titleScores: [String: Double] = [:]
        var dateScores: [String: Double] = [:]
        var bestSummary = ""
        var maxConfidence = 0.0

        for vote in votes {
            let r = vote.result
            let w = Double(vote.weight)
            maxConfidence = max(maxConfidence, r.confidence)
            let catWeight = (r.category == "截屏" || r.category == "录屏") ? w * 0.4 : w * max(0.5, r.confidence)
            categoryScores[r.category, default: 0] += catWeight

            if !r.displayTitle.isEmpty && r.confidence >= renameConfidenceThreshold {
                titleScores[r.displayTitle, default: 0] += w * r.confidence
            }
            if let d = r.contentDate, !d.isEmpty {
                dateScores[d, default: 0] += w
            }
            if bestSummary.isEmpty && !r.summary.isEmpty {
                bestSummary = r.summary
            } else if r.summary.count > bestSummary.count && r.confidence >= 0.5 {
                bestSummary = r.summary
            }
        }

        var chosenCategory = categoryScores.max(by: { $0.value < $1.value })?.key ?? sourceKind.defaultCategory
        if chosenCategory == "截屏" {
            chosenCategory = sourceKind.defaultCategory
        }
        var chosenTitle = titleScores.max(by: { $0.value < $1.value })?.key ?? ""
        let chosenDate = dateScores.max(by: { $0.value < $1.value })?.key
        var finalConfidence = maxConfidence

        // 若帧内无高置信标题但 RecordingContextTracker 提供了有效上下文，融合上下文兜底
        if chosenTitle.isEmpty, let ctx = context {
            let app = ctx.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let win = ctx.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !app.isEmpty && !win.isEmpty {
                chosenTitle = deduplicateJoin(app, win)
                finalConfidence = max(finalConfidence, 0.72)
            } else if !win.isEmpty {
                chosenTitle = win
                finalConfidence = max(finalConfidence, 0.62)
            } else if !app.isEmpty {
                chosenTitle = app
                finalConfidence = max(finalConfidence, 0.52)
            }
        }

        let cleanedFinal = CaptureNameFormatter.sanitizeTitle(chosenTitle)
        if finalConfidence < renameConfidenceThreshold || cleanedFinal.count < 2 {
            chosenTitle = ""
        }

        return CaptureAnalysisResult(
            displayTitle: chosenTitle,
            category: chosenCategory,
            appName: context?.appName,
            windowTitle: context?.windowTitle,
            capturedDate: capturedDate,
            contentDate: chosenDate,
            summary: bestSummary.isEmpty ? chosenTitle : bestSummary,
            confidence: finalConfidence
        )
    }

    // MARK: - 拍摄日期四级回退解析

    static func resolveCapturedDate(for url: URL) -> Date {
        let ext = url.pathExtension.lowercased()

        // 1. 图片 EXIF / TIFF 内置拍摄时间
        if supportedImageExtensions.contains(ext),
           let exifDate = extractImageExifDate(url: url) {
            return exifDate
        }
        // 1b. 视频 QuickTime 内置创建时间
        if supportedVideoExtensions.contains(ext),
           let qtDate = extractVideoCreationDate(url: url) {
            return qtDate
        }

        // 2. 文件名时间戳（如 20261207_131213 / 2026-12-07 13.12.13 / 2026-12-07_1312）
        if let nameDate = parseDateFromFilename(url.deletingPathExtension().lastPathComponent) {
            return nameDate
        }

        // 3. 文件 creationDate -> 4. contentModificationDate
        if let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) {
            if let cDate = values.creationDate, isSaneFileDate(cDate) {
                return cDate
            }
            if let mDate = values.contentModificationDate, isSaneFileDate(mDate) {
                return mDate
            }
        }

        return Date()
    }

    private static func isSaneFileDate(_ date: Date) -> Bool {
        let year = Calendar(identifier: .gregorian).component(.year, from: date)
        let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        return year >= 1990 && year <= currentYear + 5
    }

    private static func extractImageExifDate(url: URL) -> Date? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let candidates = [
            exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
            exif?[kCGImagePropertyExifDateTimeDigitized] as? String,
            tiff?[kCGImagePropertyTIFFDateTime] as? String
        ].compactMap { $0 }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy:MM:dd HH:mm:ss"
        for str in candidates {
            if let parsed = df.date(from: str.trimmingCharacters(in: .whitespacesAndNewlines)),
               isSaneFileDate(parsed) {
                return parsed
            }
        }
        return nil
    }

    private static func extractVideoCreationDate(url: URL) -> Date? {
        let asset = AVURLAsset(url: url)
        let sem = DispatchSemaphore(value: 0)
        var result: Date? = nil
        Task.detached {
            if let item = try? await asset.load(.creationDate),
               let d = try? await item.load(.dateValue),
               isSaneFileDate(d) {
                result = d
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 1.2)
        return result
    }

    static func parseDateFromFilename(_ stem: String) -> Date? {
        let patterns = [
            #"(?<!\d)(199\d|20\d{2})[-_.年]?(\d{2})[-_.月]?(\d{2})[\sT._-]?(\d{2})[.:_-]?(\d{2})[.:_-]?(\d{2})(?!\d)"#,
            #"(?<!\d)(199\d|20\d{2})[-_.年](\d{2})[-_.月](\d{2})[\sT._-]+(\d{2})[.:_-]?(\d{2})(?!\d)"#,
            #"(?<!\d)(199\d|20\d{2})(\d{2})(\d{2})[_-](\d{2})(\d{2})(?!\d)"#,
            #"(?<!\d)(199\d|20\d{2})[-_.年](\d{2})[-_.月](\d{2})(?!\d)"#
        ]

        let cal = Calendar(identifier: .gregorian)
        for p in patterns {
            guard let regex = try? NSRegularExpression(pattern: p) else { continue }
            let ns = stem as NSString
            guard let match = regex.firstMatch(in: stem, range: NSRange(location: 0, length: ns.length)) else {
                continue
            }
            func intAt(_ idx: Int) -> Int? {
                guard idx < match.numberOfRanges else { return nil }
                let r = match.range(at: idx)
                guard r.location != NSNotFound else { return nil }
                return Int(ns.substring(with: r))
            }
            guard let year = intAt(1), let month = intAt(2), let day = intAt(3),
                  (1990...2100).contains(year), (1...12).contains(month), (1...31).contains(day) else {
                continue
            }
            let hour = intAt(4) ?? 0
            let minute = intAt(5) ?? 0
            let second = intAt(6) ?? 0
            guard (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
                continue
            }
            var comps = DateComponents()
            comps.year = year
            comps.month = month
            comps.day = day
            comps.hour = hour
            comps.minute = minute
            comps.second = second
            if let date = cal.date(from: comps),
               cal.component(.month, from: date) == month,
               cal.component(.day, from: date) == day {
                return date
            }
        }
        return nil
    }

    // MARK: - Vision OCR & 条码/二维码 & 图像分类

    private struct VisionOutput {
        let blocks: [OCRTextBlock]
        let barcodes: [VNBarcodeObservation]
    }

    private static func performVisionOCRAndBarcodes(on cgImage: CGImage) -> VisionOutput {
        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .accurate
        textReq.usesLanguageCorrection = true
        textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let barcodeReq = VNDetectBarcodesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([textReq, barcodeReq])
        } catch {
            // 若条码检测与 OCR 联合失败，单独回退 OCR
            try? handler.perform([textReq])
        }

        let observations = textReq.results ?? []
        var blocks: [OCRTextBlock] = []
        blocks.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            blocks.append(OCRTextBlock(text: trimmed, boundingBox: obs.boundingBox, confidence: top.confidence))
        }

        let barcodes = (barcodeReq.results ?? []).filter { $0.confidence >= 0.35 }
        return VisionOutput(blocks: blocks, barcodes: barcodes)
    }

    private static func isSystemChromeBlock(_ block: OCRTextBlock) -> Bool {
        let box = block.boundingBox
        // 顶部 4% 系统菜单栏/状态栏（minY > 0.955 且高度小）
        if box.minY > 0.955 && box.height < 0.045 {
            return true
        }
        // 极底部 3% 导航杂字
        if box.maxY < 0.030 && box.height < 0.035 {
            return true
        }
        return false
    }

    private static func buildLogicalRows(from blocks: [OCRTextBlock]) -> [LogicalRow] {
        guard !blocks.isEmpty else { return [] }
        let sorted = blocks.sorted { lhs, rhs in
            let dy = abs(lhs.boundingBox.midY - rhs.boundingBox.midY)
            let tol = max(0.015, min(lhs.boundingBox.height, rhs.boundingBox.height) * 0.55)
            if dy > tol {
                return lhs.boundingBox.midY > rhs.boundingBox.midY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }

        var groups: [[OCRTextBlock]] = []
        for block in sorted {
            if var lastGroup = groups.last,
               let anchor = lastGroup.first {
                let tol = max(0.016, max(anchor.boundingBox.height, block.boundingBox.height) * 0.55)
                if abs(anchor.boundingBox.midY - block.boundingBox.midY) <= tol {
                    lastGroup.append(block)
                    groups[groups.count - 1] = lastGroup
                    continue
                }
            }
            groups.append([block])
        }

        return groups.map { group in
            let ordered = group.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
            let mergedText = ordered.map(\.text).joined(separator: " ")
            let minY = ordered.map(\.boundingBox.minY).min() ?? 0
            let maxY = ordered.map(\.boundingBox.maxY).max() ?? 0
            let midY = ordered.map(\.boundingBox.midY).reduce(0, +) / CGFloat(ordered.count)
            let maxH = ordered.map(\.boundingBox.height).max() ?? 0
            let avgConf = ordered.map(\.confidence).reduce(0, +) / Float(ordered.count)
            return LogicalRow(
                text: mergedText,
                minY: minY,
                midY: midY,
                maxY: maxY,
                maxHeight: maxH,
                avgConfidence: avgConf
            )
        }
    }

    // MARK: - 噪声黑名单

    private static let noiseWordBlacklist: Set<String> = [
        "确定", "取消", "返回", "保存", "搜索", "登录", "注册", "更多", "编辑", "删除", "关闭",
        "设置", "首页", "全部", "分享", "复制", "下载", "刷新", "提交", "下一步", "上一步", "跳过",
        "完成", "打开", "新建", "同意", "拒绝", "帮助", "窗口", "前往", "显示", "文件",
        "ok", "cancel", "back", "save", "search", "login", "sign in", "register", "more",
        "edit", "delete", "close", "settings", "home", "all", "share", "copy", "download",
        "refresh", "submit", "next", "previous", "skip", "done", "open", "new", "agree",
        "reject", "help", "window", "go", "view", "file"
    ]

    static func isNoiseLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 1 { return true }

        let lower = trimmed.lowercased()
        if noiseWordBlacklist.contains(lower) { return true }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") {
            return true
        }
        // 电量百分比 / 独立时钟
        if lower.range(of: #"^\d{1,3}%$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"^\d{1,2}:\d{2}(:\d{2})?$"#, options: .regularExpression) != nil { return true }

        // 纯数字或纯符号
        let hasSemanticChar = trimmed.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar) || (0x4E00...0x9FFF).contains(scalar.value)
        }
        if !hasSemanticChar { return true }

        return false
    }

    // MARK: - 日期双轨提取器

    static func extractContentDate(from rows: [LogicalRow], referenceDate: Date) -> String? {
        let cal = Calendar(identifier: .gregorian)
        let currentYear = cal.component(.year, from: Date())
        let refYear = cal.component(.year, from: referenceDate)

        struct DateCandidate {
            let formatted: String
            let score: Int
        }

        var candidates: [DateCandidate] = []

        let highKeywords = [
            ("开票日期", 85), ("发票日期", 85),
            ("付款时间", 80), ("交易时间", 80), ("支付时间", 80), ("下单时间", 80), ("成交时间", 78),
            ("会议时间", 70), ("签署日期", 70), ("截止日期", 65), ("截止时间", 65), ("发布于", 60),
            ("日期", 45), ("时间", 40)
        ]
        let timeRelevantKeywords = ["付款时间", "交易时间", "支付时间", "下单时间", "成交时间", "会议时间"]
        let penaltyKeywords = ["成立于", "copyright", "版权", "©", "注册日期", "营业执照", "icp", "备案"]

        let fullPattern = #"(?<!\d)(199\d|20\d{2})\s*[-/.年]\s*(0?[1-9]|1[0-2])\s*[-/.月]\s*(0?[1-9]|[12]\d|3[01])\s*日?(?:\s+(\d{1,2}):(\d{2})(?::\d{2})?)?(?!\d)"#
        let monthDayPattern = #"(?<!\d)(0?[1-9]|1[0-2])\s*月\s*(0?[1-9]|[12]\d|3[01])\s*日(?:\s+(\d{1,2}):(\d{2}))?(?!\d)"#

        let fullRegex = try? NSRegularExpression(pattern: fullPattern)
        let mdRegex = try? NSRegularExpression(pattern: monthDayPattern)
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)

        for (idx, row) in rows.enumerated() {
            let line = row.text
            let lower = line.lowercased()

            // 若整行包含严重降权词且无高加权词，先计算惩罚分
            let prevText = idx > 0 ? rows[idx - 1].text : ""
            let contextWindow = "\(prevText) \(line)"
            let lowerWindow = contextWindow.lowercased()

            var contextBonus = 0
            var wantsTime = false
            for (kw, weight) in highKeywords where lowerWindow.contains(kw) {
                contextBonus = max(contextBonus, weight)
            }
            for tk in timeRelevantKeywords where lowerWindow.contains(tk) {
                wantsTime = true
                break
            }
            var penalty = 0
            for pk in penaltyKeywords where lower.contains(pk) {
                penalty += 120
            }

            // 剔除版本号、分辨率、IP 地址、长数字串再匹配
            let maskedLine = maskNonDateNumbers(line)
            let nsLine = maskedLine as NSString
            var matchedRanges: [NSRange] = []

            if let fullRegex {
                for m in fullRegex.matches(in: maskedLine, range: NSRange(location: 0, length: nsLine.length)) {
                    let y = Int(nsLine.substring(with: m.range(at: 1))) ?? 0
                    let mo = Int(nsLine.substring(with: m.range(at: 2))) ?? 0
                    let d = Int(nsLine.substring(with: m.range(at: 3))) ?? 0
                    guard isValidDate(year: y, month: mo, day: d, maxYear: currentYear + 10) else { continue }

                    var formatted = String(format: "%04d-%02d-%02d", y, mo, d)
                    if m.numberOfRanges > 5,
                       m.range(at: 4).location != NSNotFound,
                       m.range(at: 5).location != NSNotFound,
                       let hh = Int(nsLine.substring(with: m.range(at: 4))),
                       let mm = Int(nsLine.substring(with: m.range(at: 5))),
                       (0...23).contains(hh), (0...59).contains(mm),
                       wantsTime {
                        formatted += String(format: " %02d:%02d", hh, mm)
                    }
                    matchedRanges.append(m.range)
                    let score = 30 + contextBonus - penalty
                    candidates.append(DateCandidate(formatted: formatted, score: score))
                }
            }

            if let mdRegex {
                for m in mdRegex.matches(in: maskedLine, range: NSRange(location: 0, length: nsLine.length)) {
                    // 避免与完整 yyyy-MM-dd 重复命中
                    if matchedRanges.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
                        continue
                    }
                    let mo = Int(nsLine.substring(with: m.range(at: 1))) ?? 0
                    let d = Int(nsLine.substring(with: m.range(at: 2))) ?? 0
                    guard isValidDate(year: refYear, month: mo, day: d, maxYear: currentYear + 10) else { continue }
                    var formatted = String(format: "%04d-%02d-%02d", refYear, mo, d)
                    if m.numberOfRanges > 4,
                       m.range(at: 3).location != NSNotFound,
                       m.range(at: 4).location != NSNotFound,
                       let hh = Int(nsLine.substring(with: m.range(at: 3))),
                       let mm = Int(nsLine.substring(with: m.range(at: 4))),
                       (0...23).contains(hh), (0...59).contains(mm),
                       wantsTime {
                        formatted += String(format: " %02d:%02d", hh, mm)
                    }
                    matchedRanges.append(m.range)
                    let score = 18 + contextBonus - penalty
                    candidates.append(DateCandidate(formatted: formatted, score: score))
                }
            }

            // 辅助轨：NSDataDetector（仅接受包含明确日期结构且未与正则重叠的结果）
            if let detector {
                for m in detector.matches(in: maskedLine, range: NSRange(location: 0, length: nsLine.length)) {
                    if matchedRanges.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
                        continue
                    }
                    guard let date = m.date else { continue }
                    let sub = nsLine.substring(with: m.range)
                    // 必须出现年月日分隔符或英文月份名，避免把单纯时间 "14:21" 或 "今天" 误识别为业务日期
                    let hasDateShape = sub.range(of: #"(\d{4}[-/.年]\d{1,2}|\d{1,2}[-/.月]\d{1,2}|Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)"#, options: [.regularExpression, .caseInsensitive]) != nil
                    guard hasDateShape else { continue }

                    let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
                    guard let y = comps.year, let mo = comps.month, let d = comps.day,
                          isValidDate(year: y, month: mo, day: d, maxYear: currentYear + 10) else {
                        continue
                    }
                    var formatted = String(format: "%04d-%02d-%02d", y, mo, d)
                    if wantsTime, let hh = comps.hour, let mm = comps.minute,
                       sub.contains(":") {
                        formatted += String(format: " %02d:%02d", hh, mm)
                    }
                    let score = 20 + contextBonus - penalty
                    candidates.append(DateCandidate(formatted: formatted, score: score))
                }
            }
        }

        return candidates
            .filter { $0.score >= 20 }
            .max(by: { $0.score < $1.score })?.formatted
    }

    private static func maskNonDateNumbers(_ input: String) -> String {
        var text = input
        let maskPatterns = [
            #"(?i)\bv(?:er(?:sion)?)?\.?\s*\d+(?:\.\d+){1,3}\b"#,
            #"版本\s*\d+(?:\.\d+){1,3}"#,
            #"\b\d{3,4}\s*[x×*]\s*\d{3,4}\b"#,
            #"\b\d{1,3}(?:\.\d{1,3}){3}\b"#,
            #"(?<!\d)\d{9,}(?!\d)"#
        ]
        for pattern in maskPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(location: 0, length: text.utf16.count)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            }
        }
        return text
    }

    private static func isValidDate(year: Int, month: Int, day: Int, maxYear: Int) -> Bool {
        guard (1990...maxYear).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return false
        }
        let cal = Calendar(identifier: .gregorian)
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        guard let d = cal.date(from: comps) else { return false }
        return cal.component(.month, from: d) == month && cal.component(.day, from: d) == day
    }

    // MARK: - 中文场景模板与版面像标题打分

    private struct SceneDecision {
        let category: String
        let title: String
        let confidence: Double
    }

    private static func classifyAndExtractTitle(
        blocks: [OCRTextBlock],
        rows: [LogicalRow],
        meaningfulRows: [LogicalRow],
        barcodes: [VNBarcodeObservation],
        sourceKind: CaptureSourceKind,
        context: CaptureContext?
    ) -> SceneDecision {
        let fullText = rows.map(\.text).joined(separator: "\n")
        let lowerFull = fullText.lowercased()
        let appName = context?.appName ?? ""
        let winTitle = context?.windowTitle ?? ""

        // 1. 发票场景
        let invoiceKeywords = [
            "电子发票", "增值税", "普通发票", "专用发票", "发票代码", "发票号码",
            "开票日期", "价税合计", "销售方", "购买方", "纳税人识别号", "税额"
        ]
        let invoiceHits = invoiceKeywords.filter { fullText.contains($0) }.count
        if invoiceHits >= 2 || fullText.contains("电子发票") || fullText.contains("价税合计") || fullText.contains("增值税专用发票") || fullText.contains("增值税普通发票") {
            let title = extractInvoiceTitle(rows: rows, fullText: fullText)
            return SceneDecision(category: "发票", title: title, confidence: 0.90)
        }

        // 2. 付款 / 账单场景
        let paymentKeywords = [
            "付款成功", "支付成功", "转账成功", "账单详情", "交易单号", "商户单号",
            "收款方", "付款时间", "支付时间", "交易时间", "微信支付", "支付宝", "实付金额"
        ]
        let paymentHits = paymentKeywords.filter { fullText.contains($0) }.count
        if paymentHits >= 2 || fullText.contains("付款成功") || fullText.contains("支付成功") || fullText.contains("账单详情") {
            let title = extractPaymentTitle(rows: rows, fullText: fullText)
            return SceneDecision(category: "付款", title: title, confidence: 0.88)
        }

        // 3. 订单场景
        let orderKeywords = ["订单详情", "订单编号", "下单时间", "确认收货", "待付款", "已发货", "实付款", "订单金额"]
        let orderHits = orderKeywords.filter { fullText.contains($0) }.count
        if orderHits >= 2 || fullText.contains("订单详情") {
            let title = extractOrderTitle(rows: rows, fullText: fullText)
            return SceneDecision(category: "订单", title: title, confidence: 0.85)
        }

        // 4. 报错场景
        if let errTitle = detectErrorHeadline(rows: meaningfulRows, fullText: fullText) {
            return SceneDecision(category: "报错", title: errTitle, confidence: 0.86)
        }

        // 5. 聊天场景
        let chatApps: Set<String> = ["微信", "企微", "企业微信", "钉钉", "飞书", "QQ", "Slack", "Telegram", "Discord", "信息", "Messages"]
        let isChatUI = fullText.contains("按Enter发送") || fullText.contains("发送(S)") || fullText.contains("聊天记录")
        if chatApps.contains(appName) || isChatUI {
            let resolvedApp = appName.isEmpty ? inferChatAppName(fullText: fullText) : appName
            let peer = extractChatPeer(winTitle: winTitle, rows: meaningfulRows, appName: resolvedApp)
            let combined = deduplicateJoin(resolvedApp, peer)
            let conf = combined.isEmpty ? 0.30 : 0.82
            return SceneDecision(category: "聊天", title: combined, confidence: conf)
        }

        // 6. 代码 / 终端场景
        let codeApps: Set<String> = [
            "VSCode", "Visual Studio Code", "Xcode", "Cursor", "IntelliJ IDEA",
            "PyCharm", "WebStorm", "Sublime Text", "终端", "Terminal", "iTerm2", "Warp", "Ghostty"
        ]
        let hasCodeCue = fullText.range(of: #"\b[\w-]+\.(swift|rs|py|ts|tsx|js|jsx|go|java|cpp|c|h|json|yaml|yml|md|sh)\b"#, options: .regularExpression) != nil
            || fullText.contains("func ") || fullText.contains("struct ") || fullText.contains("import Foundation")
        if codeApps.contains(appName) || (hasCodeCue && meaningfulRows.count >= 2) {
            let resolvedApp = appName.isEmpty ? "代码" : appName
            let target = !winTitle.isEmpty ? winTitle : (extractCodeFilename(from: fullText) ?? bestScoredTitle(from: meaningfulRows) ?? "")
            let combined = deduplicateJoin(resolvedApp, target)
            return SceneDecision(category: "代码", title: combined, confidence: combined.isEmpty ? 0.30 : 0.80)
        }

        // 7. 二维码 / 条码（主体为二维码且无其他明确标题时）
        let maxBarcodeArea = barcodes.map { $0.boundingBox.width * $0.boundingBox.height }.max() ?? 0
        let effectiveChars = meaningfulRows.reduce(0) { $0 + $1.text.count }
        if !barcodes.isEmpty && (maxBarcodeArea >= 0.035 || effectiveChars < 12) {
            let label = bestScoredTitle(from: meaningfulRows) ?? ""
            let title = label.isEmpty ? "二维码" : (label.contains("码") ? label : "二维码_\(label)")
            return SceneDecision(category: "二维码", title: title, confidence: 0.78)
        }

        // 8. 表格 / 报表场景
        let tableApps: Set<String> = ["Excel", "Numbers", "WPS表格", "Google Sheets"]
        let tableCues = ["报表", "汇总", "明细", "统计表", "资产负债", "利润表", "月度统计"].filter { fullText.contains($0) }.count
        if tableApps.contains(appName) || tableCues >= 1 {
            let top = bestScoredTitle(from: meaningfulRows) ?? winTitle
            let combined = deduplicateJoin(winTitle, top)
            let finalTitle = combined.isEmpty ? "表格报表" : combined
            return SceneDecision(category: "表格", title: finalTitle, confidence: 0.78)
        }

        // 9. 文档 / 演示 / 网页场景
        let slideApps: Set<String> = ["Keynote", "PowerPoint", "WPS演示"]
        let docApps: Set<String> = ["Word", "Pages", "WPS文字", "WPS", "Notion", "Obsidian", "备忘录", "预览", "Typora"]
        let browserApps: Set<String> = ["Chrome", "Safari", "Edge", "Firefox", "Arc", "Chromium"]

        let scoredTitle = bestScoredTitle(from: meaningfulRows)
        if slideApps.contains(appName) {
            let title = mergeWindowAndOCRTitle(windowTitle: winTitle, ocrTitle: scoredTitle, appName: appName)
            return SceneDecision(category: "演示", title: title, confidence: title.isEmpty ? 0.30 : 0.76)
        }
        if docApps.contains(appName) {
            let title = mergeWindowAndOCRTitle(windowTitle: winTitle, ocrTitle: scoredTitle, appName: appName)
            return SceneDecision(category: "文档", title: title, confidence: title.isEmpty ? 0.30 : 0.76)
        }
        if browserApps.contains(appName) || lowerFull.contains("http://") || lowerFull.contains("https://") {
            let title = mergeWindowAndOCRTitle(windowTitle: winTitle, ocrTitle: scoredTitle, appName: appName)
            return SceneDecision(category: "网页", title: title, confidence: title.isEmpty ? 0.30 : 0.75)
        }

        // 10. 通用有字图文兜底
        if let scoredTitle, !scoredTitle.isEmpty {
            let title = mergeWindowAndOCRTitle(windowTitle: winTitle, ocrTitle: scoredTitle, appName: appName)
            let cat = sourceKind == .recording || sourceKind == .sysaudioRecording ? "录屏" : "截屏"
            return SceneDecision(category: cat, title: title, confidence: 0.65)
        }

        if !winTitle.isEmpty {
            let title = deduplicateJoin(appName, winTitle)
            return SceneDecision(category: sourceKind.defaultCategory, title: title, confidence: 0.55)
        }

        return SceneDecision(category: sourceKind.defaultCategory, title: "", confidence: 0.20)
    }

    // MARK: - 场景标题提取细节

    private static func extractInvoiceTitle(rows: [LogicalRow], fullText: String) -> String {
        let amount = extractAmountText(from: fullText, preferKeywords: ["价税合计", "小写", "合计", "总额"])

        // 提取 *类别*品名
        var itemPart = ""
        if let regex = try? NSRegularExpression(pattern: #"\*([^\*\n]{1,14})\*([^\s\n]{0,14})"#),
           let m = regex.firstMatch(in: fullText, range: NSRange(location: 0, length: (fullText as NSString).length)) {
            let ns = fullText as NSString
            let cat = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let prod = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            itemPart = cat.isEmpty ? prod : cat
        }

        // 提取销售方简称
        var sellerPart = ""
        let sellerPatterns = [
            #"销售方[^\n]*?名\s*称[：:]\s*([^\s\n]{2,24})"#,
            #"销\s*售\s*方[：:]\s*([^\s\n]{2,24})"#,
            #"开票方[：:]\s*([^\s\n]{2,24})"#
        ]
        for p in sellerPatterns {
            if let regex = try? NSRegularExpression(pattern: p),
               let m = regex.firstMatch(in: fullText, range: NSRange(location: 0, length: (fullText as NSString).length)) {
                let raw = (fullText as NSString).substring(with: m.range(at: 1))
                sellerPart = shortenCompanyName(raw)
                if !sellerPart.isEmpty { break }
            }
        }
        // 若逐行出现多个 "名称："，通常最后一个为销售方
        if sellerPart.isEmpty {
            let nameRegex = try? NSRegularExpression(pattern: #"名\s*称[：:]\s*([^\s\n]{2,24})"#)
            let ns = fullText as NSString
            let matches = nameRegex?.matches(in: fullText, range: NSRange(location: 0, length: ns.length)) ?? []
            if matches.count >= 2, let last = matches.last {
                sellerPart = shortenCompanyName(ns.substring(with: last.range(at: 1)))
            }
        }

        var subject = ""
        if !sellerPart.isEmpty && !itemPart.isEmpty {
            if sellerPart.contains(itemPart) {
                subject = sellerPart
            } else if itemPart.contains(sellerPart) {
                subject = itemPart
            } else {
                subject = "\(sellerPart)\(itemPart)"
            }
        } else {
            subject = !sellerPart.isEmpty ? sellerPart : itemPart
        }
        if subject.isEmpty {
            subject = bestScoredTitle(from: rows.filter { !isNoiseLine($0.text) && !$0.text.contains("发票") }) ?? "电子发票"
        }

        if let amount {
            return "\(subject)_\(amount)"
        }
        return subject
    }

    private static func shortenCompanyName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [
            "电子商务股份有限公司", "电子商务有限公司", "网络科技有限公司", "信息科技有限公司",
            "科技有限公司", "股份有限公司", "有限责任公司", "有限公司", "贸易公司", "公司"
        ]
        for suf in suffixes {
            if s.hasSuffix(suf) && s.count > suf.count + 1 {
                s = String(s.dropLast(suf.count))
            }
        }
        // 去掉常见省市前缀（如“北京京东世纪贸易” -> “京东世纪”或保留核心品牌）
        let knownBrands = ["京东", "天猫", "淘宝", "阿里云", "腾讯云", "拼多多", "美团", "滴滴", "顺丰", "华为", "苹果", "Apple", "微软", "中国移动", "中国联通", "中国电信", "星巴克", "瑞幸"]
        for brand in knownBrands where s.contains(brand) {
            return brand
        }
        return String(s.prefix(8))
    }

    private static func extractPaymentTitle(rows: [LogicalRow], fullText: String) -> String {
        let amount = extractAmountText(from: fullText, preferKeywords: ["实付", "支付金额", "付款金额", "金额", "支付成功", "付款成功"])
        var merchant = ""
        let merchantPatterns = [
            #"(?:收款方|商户全称|商户名称|商家|对方账户|转账给)[：:\s]*([^\s\n]{2,20})"#,
            #"(?:当前状态|商品说明|商品)[：:\s]*([^\s\n]{2,20})"#
        ]
        for p in merchantPatterns {
            if let regex = try? NSRegularExpression(pattern: p),
               let m = regex.firstMatch(in: fullText, range: NSRange(location: 0, length: (fullText as NSString).length)) {
                let candidate = (fullText as NSString).substring(with: m.range(at: 1))
                if !isNoiseLine(candidate) && !candidate.contains("成功") {
                    merchant = shortenCompanyName(candidate)
                    break
                }
            }
        }
        if merchant.isEmpty {
            let candidates = rows.filter { row in
                !isNoiseLine(row.text)
                && !row.text.contains("支付成功")
                && !row.text.contains("付款成功")
                && !row.text.contains("账单详情")
                && row.text.range(of: #"^[¥￥-]?\s*\d"#, options: .regularExpression) == nil
            }
            merchant = bestScoredTitle(from: candidates) ?? "账单支出"
        }
        if let amount {
            return "\(merchant)_\(amount)"
        }
        return merchant
    }

    private static func extractOrderTitle(rows: [LogicalRow], fullText: String) -> String {
        let amount = extractAmountText(from: fullText, preferKeywords: ["实付款", "订单金额", "合计", "实付"])
        let platforms = ["淘宝", "天猫", "京东", "拼多多", "美团", "饿了么", "抖音", "小红书", "山姆", "盒马"]
        let platform = platforms.first { fullText.contains($0) } ?? ""
        var item = ""
        if let regex = try? NSRegularExpression(pattern: #"商品(?:名称)?[：:\s]*([^\n]{2,20})"#),
           let m = regex.firstMatch(in: fullText, range: NSRange(location: 0, length: (fullText as NSString).length)) {
            item = (fullText as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if item.isEmpty {
            let filtered = rows.filter { !isNoiseLine($0.text) && !$0.text.contains("订单详情") && !$0.text.contains("订单编号") }
            item = bestScoredTitle(from: filtered) ?? "订单"
        }
        let subject = deduplicateJoin(platform, item)
        if let amount {
            return "\(subject)_\(amount)"
        }
        return subject
    }

    private static func extractAmountText(from text: String, preferKeywords: [String]) -> String? {
        let lines = text.components(separatedBy: .newlines)
        let amountRegex = try? NSRegularExpression(pattern: #"(?:[¥￥]\s*|人民币\s*|-\s*)?(\d{1,7}(?:,\d{3})*(?:\.\d{1,2})?)\s*(?:元)?"#)

        var bestAmount: (val: String, score: Int)? = nil
        for line in lines {
            let hasCurrency = line.contains("¥") || line.contains("￥") || line.contains("元") || line.contains("RMB")
            var kwScore = 0
            for (idx, kw) in preferKeywords.enumerated() where line.contains(kw) {
                kwScore = max(kwScore, 50 - idx * 5)
            }
            guard hasCurrency || kwScore > 0 else { continue }
            guard let amountRegex else { continue }

            let ns = line as NSString
            for m in amountRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let rawMatched = ns.substring(with: m.range)
                let numStr = ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: "")
                guard let number = Double(numStr), number > 0, number < 10_000_000 else { continue }
                // 避免把年份或日期数字当金额
                if !rawMatched.contains("¥") && !rawMatched.contains("￥") && !rawMatched.contains("元") && (1990...2100).contains(Int(number)) && !numStr.contains(".") {
                    continue
                }
                let hasExplicitSymbol = rawMatched.contains("¥") || rawMatched.contains("￥") || rawMatched.contains("元")
                let totalScore = kwScore + (hasExplicitSymbol ? 30 : 0) + (numStr.contains(".") ? 10 : 0)
                let formattedNum: String
                if numStr.hasSuffix(".00") {
                    formattedNum = String(numStr.dropLast(3))
                } else {
                    formattedNum = numStr
                }
                let candidate = "\(formattedNum)元"
                if bestAmount == nil || totalScore > bestAmount!.score {
                    bestAmount = (candidate, totalScore)
                }
            }
        }
        return bestAmount?.val
    }

    private static func detectErrorHeadline(rows: [LogicalRow], fullText: String) -> String? {
        let strongPatterns = [
            #"(?i)\b([A-Za-z0-9_]*(?:Error|Exception|Panic))\b"#,
            #"(?i)\b(Traceback|FATAL|Segmentation fault|Permission denied|Build Failed)\b"#,
            #"\b(404|500|502|503|504)\b(?:\s*(?:Not Found|Internal Server Error|Bad Gateway|Service Unavailable|Gateway Timeout|错误|异常))?"#,
            #"(发生错误|系统崩溃|编译失败|构建失败|运行失败|连接超时|请求失败|无法连接|未响应|错误代码|崩溃日志|权限被拒绝|连接被拒绝)"#
        ]

        var matchedRow: LogicalRow?
        for row in rows {
            // 排除诸如 "未发现错误" / "0 errors" 之类的正常提示
            let lower = row.text.lowercased()
            if lower.contains("0 error") || lower.contains("no error") || lower.contains("未发现错误") || lower.contains("无错误") {
                continue
            }
            for p in strongPatterns {
                if row.text.range(of: p, options: .regularExpression) != nil {
                    matchedRow = row
                    break
                }
            }
            if matchedRow != nil { break }
        }

        guard let errRow = matchedRow else {
            return nil
        }

        // 优先取更清晰可读的标题行或出错关键字行
        let titleCandidate = rows.first { r in
            r.maxHeight >= errRow.maxHeight * 1.15 && (r.text.contains("失败") || r.text.contains("错误") || r.text.contains("异常") || r.text.contains("Error") || r.text.contains("Failed"))
        } ?? errRow

        var cleaned = titleCandidate.text
            .replacingOccurrences(of: #"^(?i)(fatal|error|exception)[:：\s]*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count < 2 {
            cleaned = errRow.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let scored = bestScoredTitle(from: rows),
           scored.count >= 4,
           cleaned.count > 24 && (scored.contains("失败") || scored.contains("错误") || scored.contains("崩溃") || scored.contains("Error")) {
            return scored
        }
        return String(cleaned.prefix(24))
    }

    private static func inferChatAppName(fullText: String) -> String {
        if fullText.contains("微信") { return "微信" }
        if fullText.contains("企业微信") { return "企微" }
        if fullText.contains("钉钉") { return "钉钉" }
        if fullText.contains("飞书") { return "飞书" }
        return "聊天"
    }

    private static func extractChatPeer(winTitle: String, rows: [LogicalRow], appName: String) -> String {
        if !winTitle.isEmpty && winTitle != appName {
            return winTitle
        }
        // 取画面顶部导航栏位置（midY 0.78..0.95）非系统杂字的最显眼行
        let topCandidates = rows.filter { row in
            row.midY >= 0.78 && row.midY <= 0.95
            && !isNoiseLine(row.text)
            && row.text != appName
            && !row.text.contains("按Enter发送")
            && row.text.range(of: #"^(昨天|今天|前天|\d{1,2}:\d{2})"#, options: .regularExpression) == nil
        }
        if let top = topCandidates.first {
            return top.text
        }
        return bestScoredTitle(from: rows.filter { $0.text != appName }) ?? ""
    }

    private static func extractCodeFilename(from fullText: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b([\w-]+\.(?:swift|rs|py|ts|tsx|js|jsx|go|java|cpp|c|h|json|yaml|yml|md|sh))\b"#),
              let m = regex.firstMatch(in: fullText, range: NSRange(location: 0, length: (fullText as NSString).length)) else {
            return nil
        }
        return (fullText as NSString).substring(with: m.range(at: 1))
    }

    private static func bestScoredTitle(from rows: [LogicalRow]) -> String? {
        guard !rows.isEmpty else { return nil }
        let heights = rows.map(\.maxHeight).sorted()
        let medianH = max(0.01, heights[heights.count / 2])

        var best: (text: String, score: Double)? = nil
        for row in rows {
            let trimmed = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !isNoiseLine(trimmed) else { continue }

            let heightRatio = Double(row.maxHeight / medianH)
            var score = min(heightRatio, 3.0) * 30.0

            // 上半区优先
            if row.midY >= 0.55 && row.midY <= 0.94 {
                score += 22.0
            } else if row.midY >= 0.35 {
                score += 10.0
            }

            // 长度黄金区间（3~24 字）
            let count = trimmed.count
            if (3...24).contains(count) {
                score += 18.0
            } else if count > 45 {
                score -= 20.0
            } else if count == 2 {
                score += 4.0
            }

            // 置信度加权
            score += Double(row.avgConfidence) * 10.0

            // 排除纯长句正文倾向（多逗号/句号）
            let punctCount = trimmed.filter { "，。；！？,.;!?".contains($0) }.count
            if punctCount >= 2 {
                score -= 15.0
            }

            if best == nil || score > best!.score {
                best = (trimmed, score)
            }
        }
        return best?.text
    }

    private static func mergeWindowAndOCRTitle(windowTitle: String, ocrTitle: String?, appName: String) -> String {
        let w = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let o = (ocrTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !w.isEmpty && !o.isEmpty {
            if w.localizedCaseInsensitiveContains(o) { return w }
            if o.localizedCaseInsensitiveContains(w) { return o }
            return deduplicateJoin(w, o)
        }
        if !o.isEmpty { return o }
        if !w.isEmpty { return deduplicateJoin(appName, w) }
        return ""
    }

    private static func deduplicateJoin(_ first: String, _ second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if a.caseInsensitiveCompare(b) == .orderedSame { return a }
        if b.localizedCaseInsensitiveContains(a) { return b }
        if a.localizedCaseInsensitiveContains(b) { return a }
        return "\(a)_\(b)"
    }

    private static func cleanSpokenNote(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        let fillers = [
            #"^(嗯+|呃+|啊+|那个+|就是+|然后+|这个+|那个啥|其实|我想说|帮我看一下|看一下)[，,。.\s]*"#
        ]
        for _ in 0..<3 {
            var changed = false
            for p in fillers {
                if let regex = try? NSRegularExpression(pattern: p) {
                    let range = NSRange(location: 0, length: text.utf16.count)
                    let next = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
                    if next != text {
                        text = next.trimmingCharacters(in: .whitespacesAndNewlines)
                        changed = true
                    }
                }
            }
            if !changed { break }
        }
        return text.isEmpty ? nil : String(text.prefix(18))
    }

    private static func buildSummary(from rows: [LogicalRow], fallbackNote: String?) -> String {
        let lines = rows.prefix(2).map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !lines.isEmpty {
            let joined = lines.joined(separator: " | ")
            return String(joined.prefix(80))
        }
        if let fallbackNote, !fallbackNote.isEmpty {
            return fallbackNote
        }
        return ""
    }

    // MARK: - 无字图像分类兜底（VNClassifyImageRequest + 120+ 英文→中文映射）

    private static let genericVisualLabels: Set<String> = [
        "structure", "object", "indoor", "outdoor", "material", "pattern", "design", "art",
        "color", "shape", "background", "surface", "text", "font", "symbol", "graphics",
        "other", "misc", "white", "black", "gray", "grey", "blur", "light", "dark",
        "texture", "wall", "floor", "room", "space", "area", "part", "thing"
    ]

    private static let visualLabelMap: [String: (label: String, category: String)] = [
        "cat": ("猫咪", "图像"), "kitten": ("猫咪", "图像"), "feline": ("猫咪", "图像"),
        "dog": ("狗狗", "图像"), "puppy": ("狗狗", "图像"), "canine": ("狗狗", "图像"),
        "bird": ("飞鸟", "图像"), "fish": ("鱼类", "图像"), "horse": ("马匹", "图像"),
        "rabbit": ("兔子", "图像"), "pet": ("宠物", "图像"), "animal": ("动物", "图像"),
        "person": ("人像", "图像"), "people": ("人物", "图像"), "face": ("人像", "图像"),
        "portrait": ("人像", "图像"), "selfie": ("自拍人像", "图像"), "crowd": ("人群", "图像"),
        "child": ("儿童", "图像"), "baby": ("婴儿", "图像"),
        "food": ("美食", "图像"), "meal": ("美食", "图像"), "dish": ("菜品", "图像"),
        "fruit": ("水果", "图像"), "vegetable": ("蔬菜", "图像"), "dessert": ("甜点", "图像"),
        "cake": ("蛋糕", "图像"), "bread": ("面包", "图像"), "noodle": ("面食", "图像"),
        "pizza": ("披萨", "图像"), "coffee": ("咖啡", "图像"), "tea": ("茶饮", "图像"),
        "drink": ("饮品", "图像"), "beverage": ("饮品", "图像"), "bottle": ("瓶装饮品", "图像"),
        "cup": ("水杯", "图像"), "tableware": ("餐具", "图像"),
        "landscape": ("风景", "图像"), "scenery": ("风景", "图像"), "nature": ("自然风光", "图像"),
        "mountain": ("山脉", "图像"), "hill": ("山丘", "图像"), "valley": ("山谷", "图像"),
        "beach": ("海滩", "图像"), "ocean": ("海洋", "图像"), "sea": ("大海", "图像"),
        "lake": ("湖泊", "图像"), "river": ("河流", "图像"), "waterfall": ("瀑布", "图像"),
        "sky": ("天空", "图像"), "cloud": ("云海天空", "图像"), "sunset": ("日落", "图像"),
        "sunrise": ("日出", "图像"), "night": ("夜景", "图像"), "moon": ("月夜", "图像"),
        "star": ("星空", "图像"), "snow": ("雪景", "图像"), "rain": ("雨景", "图像"),
        "forest": ("森林", "图像"), "tree": ("树木", "图像"), "plant": ("植物", "图像"),
        "flower": ("花卉", "图像"), "blossom": ("花朵", "图像"), "leaf": ("绿叶", "图像"),
        "grass": ("草地", "图像"), "garden": ("花园", "图像"), "park": ("公园", "图像"),
        "building": ("建筑", "图像"), "architecture": ("建筑", "图像"), "house": ("房屋", "图像"),
        "skyscraper": ("高楼大厦", "图像"), "bridge": ("桥梁", "图像"), "tower": ("高塔", "图像"),
        "street": ("街景", "图像"), "road": ("道路", "图像"), "city": ("城市风貌", "图像"),
        "urban": ("城市街景", "图像"), "interior": ("室内", "图像"), "office": ("办公室内", "图像"),
        "bedroom": ("卧室", "图像"), "kitchen": ("厨房", "图像"), "living_room": ("客厅", "图像"),
        "furniture": ("家具", "图像"), "chair": ("座椅", "图像"), "desk": ("桌面", "图像"),
        "table": ("桌面", "图像"), "window": ("窗景", "图像"), "door": ("门窗", "图像"),
        "car": ("汽车", "图像"), "vehicle": ("车辆", "图像"), "automobile": ("汽车", "图像"),
        "bus": ("公交车", "图像"), "train": ("火车", "图像"), "airplane": ("飞机", "图像"),
        "bicycle": ("自行车", "图像"), "motorcycle": ("摩托车", "图像"), "boat": ("船只", "图像"),
        "ship": ("轮船", "图像"), "traffic": ("交通", "图像"),
        "book": ("书籍", "图像"), "notebook": ("笔记本", "图像"), "paper": ("纸张", "文档"),
        "document": ("文档图片", "文档"), "receipt": ("票据图片", "发票"), "invoice": ("票据", "发票"),
        "newspaper": ("报刊", "文档"), "magazine": ("杂志", "文档"), "letter": ("信件", "文档"),
        "chart": ("数据图表", "图表"), "graph": ("曲线图表", "图表"), "diagram": ("结构图", "图表"),
        "plot": ("统计图", "图表"), "map": ("地图", "图像"),
        "computer": ("电脑设备", "图像"), "laptop": ("笔记本电脑", "图像"), "desktop": ("桌面屏幕", "界面"),
        "monitor": ("显示器", "图像"), "screen": ("屏幕画面", "界面"), "screenshot": ("软件界面", "界面"),
        "interface": ("软件界面", "界面"), "keyboard": ("键盘", "图像"), "mouse": ("鼠标", "图像"),
        "phone": ("手机", "图像"), "smartphone": ("智能手机", "图像"), "tablet": ("平板电脑", "图像"),
        "camera": ("相机", "图像"), "electronics": ("数码设备", "图像"), "watch": ("手表", "图像"),
        "headphones": ("耳机", "图像"), "microphone": ("麦克风", "图像"),
        "clothing": ("服装", "图像"), "shirt": ("上衣", "图像"), "dress": ("裙装", "图像"),
        "shoe": ("鞋履", "图像"), "bag": ("箱包", "图像"), "glasses": ("眼镜", "图像"),
        "hat": ("帽子", "图像"), "sport": ("运动", "图像"), "ball": ("球类运动", "图像"),
        "soccer": ("足球", "图像"), "basketball": ("篮球", "图像"), "running": ("跑步", "图像"),
        "swimming": ("游泳", "图像"), "fitness": ("健身", "图像"),
        "illustration": ("插画", "图像"), "cartoon": ("卡通插画", "图像"), "anime": ("动漫插画", "图像"),
        "drawing": ("手绘", "图像"), "painting": ("画作", "图像"), "sketch": ("素描草图", "图像"),
        "poster": ("海报", "图像"), "logo": ("图标标志", "图像"), "icon": ("图标", "图像"),
        "qr_code": ("二维码", "二维码"), "barcode": ("条形码", "二维码"), "toy": ("玩具", "图像"),
        "instrument": ("乐器", "图像"), "guitar": ("吉他", "图像"), "piano": ("钢琴", "图像")
    ]

    private static func classifyVisualImage(_ cgImage: CGImage) -> (label: String, category: String, confidence: Double)? {
        let req = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return nil
        }

        let results = (req.results ?? []).sorted { $0.confidence > $1.confidence }
        for obs in results {
            let id = obs.identifier.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if genericVisualLabels.contains(id) { continue }
            guard obs.confidence >= 0.30 else { continue }

            let normalized = id.replacingOccurrences(of: " ", with: "_")
            if let mapped = visualLabelMap[normalized] ?? visualLabelMap[id] {
                let conf = max(Double(obs.confidence), 0.42)
                return (mapped.label, mapped.category, min(0.75, conf))
            }
            // 按下划线拆词匹配常见映射
            for token in normalized.split(separator: "_").map(String.init) {
                if !genericVisualLabels.contains(token), let mapped = visualLabelMap[token] {
                    let conf = max(Double(obs.confidence), 0.38)
                    return (mapped.label, mapped.category, min(0.70, conf))
                }
            }
        }
        return nil
    }

    // MARK: - 帧差去重与图像方差工具

    static func make8x8GrayscaleThumbnail(_ cgImage: CGImage) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 64)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        buffer.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress,
               let ctx = CGContext(
                   data: base,
                   width: 8,
                   height: 8,
                   bitsPerComponent: 8,
                   bytesPerRow: 8,
                   space: colorSpace,
                   bitmapInfo: CGImageAlphaInfo.none.rawValue
               ) {
                ctx.interpolationQuality = .low
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            }
        }
        return buffer
    }

    static func computeMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
        let count = min(a.count, b.count)
        guard count > 0 else { return 255.0 }
        var sum = 0
        for i in 0..<count {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(sum) / Double(count)
    }

    static func computeGrayscaleStdDev(_ cgImage: CGImage) -> Double {
        let thumb = make8x8GrayscaleThumbnail(cgImage)
        let mean = Double(thumb.reduce(0) { $0 + Int($1) }) / Double(thumb.count)
        let variance = thumb.reduce(0.0) { acc, val in
            let diff = Double(val) - mean
            return acc + diff * diff
        } / Double(thumb.count)
        return sqrt(variance)
    }

    private static func loadAssetDurationSeconds(_ asset: AVURLAsset) -> Double {
        let sem = DispatchSemaphore(value: 0)
        var secs = 0.0
        Task.detached {
            if let duration = try? await asset.load(.duration) {
                let s = CMTimeGetSeconds(duration)
                if s.isFinite && s > 0 { secs = s }
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
        return secs
    }

    private static func copyFrameSynchronously(generator: AVAssetImageGenerator, at time: CMTime) throws -> CGImage {
        let sem = DispatchSemaphore(value: 0)
        var image: CGImage? = nil
        var capturedErr: Error? = nil
        generator.generateCGImageAsynchronously(for: time) { cgImage, _, error in
            image = cgImage
            capturedErr = error
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3.0)
        if let image { return image }
        throw capturedErr ?? NSError(domain: "ControlForge.Analyzer", code: 1, userInfo: [NSLocalizedDescriptionKey: "解码视频帧失败"])
    }
}

// MARK: - 命名格式化、原子防重名改名与 Spotlight 注释

enum CaptureNameFormatter {
    static func sanitizeTitle(_ raw: String, maxLength: Int = 24) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }

        // 移除非法文件名字符与控制字符
        let illegalChars = CharacterSet(charactersIn: "/:\\*?\"<>|\r\n\t").union(.controlCharacters)
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(s.unicodeScalars.count)
        for sc in s.unicodeScalars {
            if illegalChars.contains(sc) || CharacterSet.whitespacesAndNewlines.contains(sc) {
                scalars.append("_")
            } else {
                scalars.append(sc)
            }
        }
        s = String(String.UnicodeScalarView(scalars))

        // 合并连续下划线，去除首尾点号与下划线
        while s.contains("__") {
            s = s.replacingOccurrences(of: "__", with: "_")
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "._ "))
        if s.count > maxLength {
            s = String(s.prefix(maxLength)).trimmingCharacters(in: CharacterSet(charactersIn: "._ "))
        }
        return s
    }

    static func suggestedFileName(
        for result: CaptureAnalysisResult,
        originalURL: URL,
        style: CaptureNamingStyle,
        sourceKind: CaptureSourceKind
    ) -> String {
        let ext = originalURL.pathExtension
        guard result.shouldRename else {
            return originalURL.lastPathComponent
        }

        let cleanTitle = sanitizeTitle(result.displayTitle, maxLength: 24)
        guard cleanTitle.count >= 2 else {
            return originalURL.lastPathComponent
        }

        let cleanCat = sanitizeTitle(result.category, maxLength: 8)
        let redundantKindCategory = (style == .kindFirst) && (
            cleanCat == sourceKind.kindPrefix || cleanCat == sourceKind.defaultCategory
        )
        let catSegment: String
        if cleanCat.isEmpty || cleanTitle.hasPrefix(cleanCat) || redundantKindCategory {
            catSegment = ""
        } else {
            catSegment = cleanCat
        }

        var parts: [String] = []
        switch style {
        case .dateFirst:
            parts.append(formatDateDashMinute(result.capturedDate))
        case .kindFirst:
            parts.append(sourceKind.kindPrefix)
            parts.append(formatDateCompactMinute(result.capturedDate))
        case .contentDateFirst:
            if let cd = result.contentDate, !cd.isEmpty {
                let sanitizedCD = cd.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ":", with: "")
                parts.append(sanitizedCD)
            } else {
                parts.append(formatDateDashMinute(result.capturedDate))
            }
        }

        if !catSegment.isEmpty {
            parts.append(catSegment)
        }
        parts.append(cleanTitle)

        var stem = parts.filter { !$0.isEmpty }.joined(separator: "_")
        stem = stem.trimmingCharacters(in: CharacterSet(charactersIn: "._ "))
        while stem.contains("__") {
            stem = stem.replacingOccurrences(of: "__", with: "_")
        }

        if stem.isEmpty {
            return originalURL.lastPathComponent
        }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    private static func formatDateDashMinute(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd_HHmm"
        return df.string(from: date)
    }

    private static func formatDateCompactMinute(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmm"
        return df.string(from: date)
    }
}

enum CaptureFileOperations {
    /// 仅在文件存在且大小 > 0 时执行原子防重名改名，同名自动追加 _1, _2...
    @discardableResult
    static func safeRenameFile(at oldURL: URL, toFileName targetFileName: String) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: oldURL.path),
              let attrs = try? fm.attributesOfItem(atPath: oldURL.path),
              let size = attrs[.size] as? UInt64, size > 0 else {
            return nil
        }

        let cleanName = targetFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return oldURL }
        if oldURL.lastPathComponent == cleanName {
            return oldURL
        }

        let dir = oldURL.deletingLastPathComponent()
        let destBase = dir.appendingPathComponent(cleanName)
        let stem = destBase.deletingPathExtension().lastPathComponent
        let ext = destBase.pathExtension

        var candidate = destBase
        var suffix = 1
        while fm.fileExists(atPath: candidate.path) {
            if candidate.path == oldURL.path {
                return oldURL
            }
            let nextName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
            candidate = dir.appendingPathComponent(nextName)
            suffix += 1
        }

        do {
            try fm.moveItem(at: oldURL, to: candidate)
            return candidate
        } catch {
            return nil
        }
    }

    /// 尽力写入 macOS Spotlight 注释（com.apple.metadata:kMDItemFinderComment），失败静默忽略。
    static func writeSpotlightComment(for url: URL, result: CaptureAnalysisResult) {
        var parts: [String] = []
        if !result.category.isEmpty {
            parts.append("分类：\(result.category)")
        }
        if !result.displayTitle.isEmpty {
            parts.append("标题：\(result.displayTitle)")
        }
        if let cd = result.contentDate, !cd.isEmpty {
            parts.append("内容日期：\(cd)")
        }
        if let app = result.appName, !app.isEmpty {
            parts.append("来源：\(app)")
        }
        if !result.summary.isEmpty {
            parts.append("摘要：\(result.summary)")
        }
        let comment = parts.joined(separator: " | ")
        guard !comment.isEmpty,
              let plistData = try? PropertyListSerialization.data(
                  fromPropertyList: comment,
                  format: .binary,
                  options: 0
              ) else {
            return
        }

        let attrName = "com.apple.metadata:kMDItemFinderComment"
        _ = url.path.withCString { pathPtr in
            plistData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return Int32(-1) }
                return setxattr(pathPtr, attrName, base, plistData.count, 0, 0)
            }
        }
    }
}

// MARK: - 旧文件批量整理扫描与撤销引擎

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

struct BatchRenamePair: Equatable {
    let oldPath: String
    let newPath: String
}

struct BatchUndoOutcome: Equatable {
    let restoredCount: Int
    let skippedCount: Int
    let pairs: [BatchRenamePair]
}

enum BatchOrganizerEngine {
    /// 扫描指定文件夹当前层非隐藏图片与视频（跳过符号链接与 0 字节文件）。
    static func scanFolder(_ folderURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            return []
        }

        return entries.filter { url in
            let ext = url.pathExtension.lowercased()
            guard CaptureAnalyzer.supportedAllExtensions.contains(ext) else { return false }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey, .fileSizeKey]),
                  vals.isHidden != true,
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  (vals.fileSize ?? 0) > 0 else {
                return false
            }
            return true
        }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func evaluateFile(_ url: URL, namingStyle: CaptureNamingStyle) -> BatchOrganizerItem {
        let sourceKind = CaptureSourceKind.infer(fromFileURL: url)
        let result = CaptureAnalyzer.analyzeFile(at: url)
        let suggested = CaptureNameFormatter.suggestedFileName(
            for: result,
            originalURL: url,
            style: namingStyle,
            sourceKind: sourceKind
        )

        let changed = suggested != url.lastPathComponent
        let skipReason: String?
        if !result.shouldRename {
            skipReason = "低置信度，保留原名"
        } else if !changed {
            skipReason = "名称已规范"
        } else {
            skipReason = nil
        }

        return BatchOrganizerItem(
            originalURL: url,
            sourceKind: sourceKind,
            analysis: result,
            suggestedFileName: suggested,
            isSelected: result.shouldRename && changed,
            skipReason: skipReason
        )
    }

    static func recomputeSuggestions(items: inout [BatchOrganizerItem], style: CaptureNamingStyle) {
        for idx in items.indices {
            let item = items[idx]
            let nextName = CaptureNameFormatter.suggestedFileName(
                for: item.analysis,
                originalURL: item.originalURL,
                style: style,
                sourceKind: item.sourceKind
            )
            items[idx].suggestedFileName = nextName
            let changed = nextName != item.originalFileName
            if !item.analysis.shouldRename {
                items[idx].skipReason = "低置信度，保留原名"
                items[idx].isSelected = false
            } else if !changed {
                items[idx].skipReason = "名称已规范"
                items[idx].isSelected = false
            } else {
                items[idx].skipReason = nil
                items[idx].isSelected = true
            }
        }
    }

    /// 执行批量改名并记录真实改名映射（支持随后 100% 安全撤销）。
    static func executeBatchRename(items: [BatchOrganizerItem]) -> [BatchRenamePair] {
        var applied: [BatchRenamePair] = []
        for item in items where item.isSelected && item.hasNameChange {
            if let renamedURL = CaptureFileOperations.safeRenameFile(at: item.originalURL, toFileName: item.suggestedFileName),
               renamedURL.path != item.originalURL.path {
                CaptureFileOperations.writeSpotlightComment(for: renamedURL, result: item.analysis)
                applied.append(BatchRenamePair(oldPath: item.originalURL.path, newPath: renamedURL.path))
            }
        }
        return applied
    }

    /// 撤销本次批量改名：逆序恢复；若原路径已被其他文件占用则跳过并统计。
    static func undoBatchRename(pairs: [BatchRenamePair]) -> BatchUndoOutcome {
        let fm = FileManager.default
        var restored = 0
        var skipped = 0
        var restoredPairs: [BatchRenamePair] = []

        for pair in pairs.reversed() {
            if !fm.fileExists(atPath: pair.newPath) || fm.fileExists(atPath: pair.oldPath) {
                skipped += 1
                continue
            }
            do {
                try fm.moveItem(atPath: pair.newPath, toPath: pair.oldPath)
                restored += 1
                restoredPairs.append(pair)
            } catch {
                skipped += 1
            }
        }
        return BatchUndoOutcome(restoredCount: restored, skippedCount: skipped, pairs: restoredPairs)
    }
}
