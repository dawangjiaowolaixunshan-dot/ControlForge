import AppKit
import Foundation

struct VideoBasketItem: Identifiable, Codable, Equatable {
    let id: String
    let sourcePath: String
    let kind: String // "screenshot" | "annotated" | "recording"
    var note: String
    let durationSecs: UInt64?

    var fileName: String {
        URL(fileURLWithPath: sourcePath).lastPathComponent
    }
}

struct ExportedAIBundle {
    let bundleDir: String
    let manifestPath: String
    let markdownPath: String
    let promptText: String
    let itemCount: Int
}

/// 轻量 AI Agent 素材篮：零后台开销，把截图/口播批注/录屏一键整理成标准素材包（含 manifest.json 与素材清单）并复制通用上下文指令，直接粘贴给任意 AI Agent 处理（视频剪辑、图文教程、问题复现分析等）。
enum VideoBasketExporter {
    static func exportBundle(items: [VideoBasketItem], baseDir: String) throws -> ExportedAIBundle {
        let validItems = items.filter { FileManager.default.fileExists(atPath: $0.sourcePath) }
        guard !validItems.isEmpty else {
            throw NSError(
                domain: "ControlForge.AgentBasket",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "素材篮中的原始文件已不存在，请重新加入有效截图或录屏"]
            )
        }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let folderName = "Agent素材包_\(df.string(from: Date()))"
        let bundleURL = URL(fileURLWithPath: baseDir).appendingPathComponent(folderName, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        var manifestEntries: [[String: Any]] = []
        var mdLines: [String] = [
            "# 控台 AI Agent 素材清单",
            "",
            "- 素材包目录：`\(bundleURL.path)`",
            "- 共包含素材：`\(validItems.count)` 项",
            "",
            "## 按序素材清单",
            ""
        ]

        var promptLines: [String] = [
            "以下是由「控台（ControlForge）」采集并按顺序整理的真实屏幕素材（含截图、口播批注与录屏），请结合下列文件路径与说明协助处理我的任务（例如剪辑演示短视频、撰写图文教程、整理需求文档或排查问题）：",
            "",
            "素材包目录：\(bundleURL.path)",
            "结构化清单：\(bundleURL.appendingPathComponent("manifest.json").path)",
            ""
        ]

        for (index, item) in validItems.enumerated() {
            let order = String(format: "%02d", index + 1)
            let srcURL = URL(fileURLWithPath: item.sourcePath)
            let ext = srcURL.pathExtension.isEmpty ? (item.kind == "recording" ? "mov" : "png") : srcURL.pathExtension
            let tag: String
            switch item.kind {
            case "recording": tag = "录屏"
            case "annotated": tag = "口播批注"
            default: tag = "截屏"
            }
            let destName = "\(order)_\(tag)_\(srcURL.deletingPathExtension().lastPathComponent).\(ext)"
            let destURL = bundleURL.appendingPathComponent(destName)
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: srcURL, to: destURL)

            let durationText = item.durationSecs.map { "（时长 \(ControlCenterStore.formatDuration($0))）" } ?? ""
            let noteText = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
            let noteSuffix = noteText.isEmpty ? "" : " ｜ 说明：\(noteText)"

            mdLines.append("\(index + 1). **[\(tag)]** `\(destName)`\(durationText)\(noteSuffix)")
            mdLines.append("   - 路径：`\(destURL.path)`")

            promptLines.append("\(index + 1). [\(tag)] \(destURL.path)\(durationText)\(noteSuffix)")

            var entry: [String: Any] = [
                "order": index + 1,
                "kind": item.kind,
                "label": tag,
                "file_name": destName,
                "path": destURL.path,
                "note": noteText
            ]
            if let dur = item.durationSecs {
                entry["duration_secs"] = dur
            }
            manifestEntries.append(entry)
        }

        let manifestObject: [String: Any] = [
            "generator": "ControlForge",
            "version": "0.4.0",
            "created_at": ISO8601DateFormatter().string(from: Date()),
            "bundle_dir": bundleURL.path,
            "items": manifestEntries
        ]
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObject, options: [.prettyPrinted, .sortedKeys])
        try manifestData.write(to: manifestURL, options: .atomic)

        let markdownURL = bundleURL.appendingPathComponent("素材清单.md")
        try mdLines.joined(separator: "\n").write(to: markdownURL, atomically: true, encoding: .utf8)

        let promptText = promptLines.joined(separator: "\n")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(promptText, forType: .string)

        return ExportedAIBundle(
            bundleDir: bundleURL.path,
            manifestPath: manifestURL.path,
            markdownPath: markdownURL.path,
            promptText: promptText,
            itemCount: validItems.count
        )
    }
}
