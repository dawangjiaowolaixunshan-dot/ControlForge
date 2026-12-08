import AppKit
import Foundation
import SwiftUI

private final class ScanTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token = UUID()
    func current() -> UUID { lock.lock(); defer { lock.unlock() }; return token }
    func rotate() -> UUID { let n = UUID(); lock.lock(); token = n; lock.unlock(); return n }
}

@MainActor
final class BatchOrganizerViewModel: ObservableObject {
    @Published var folderPath = ""
    @Published var namingStyle: CaptureNamingStyle = .dateFirst
    @Published var items: [BatchOrganizerItem] = []
    @Published var isScanning = false
    @Published var processedCount = 0
    @Published var totalCount = 0
    @Published var statusMessage = "请选择包含截图或录屏的文件夹开始扫描"
    @Published var lastRenamePairs: [BatchRenamePair] = []

    private let scanTokenBox = ScanTokenBox()
    private let workQueue = DispatchQueue(label: "com.controlforge.batch_organizer", qos: .utility)
    var onBatchApplied: (([BatchRenamePair], [String: CaptureAnalysisResult]) -> Void)?
    var onBatchUndone: (([BatchRenamePair]) -> Void)?

    var selectedCount: Int { items.filter { $0.isSelected && $0.hasNameChange }.count }
    var selectableCount: Int { items.filter { $0.analysis.shouldRename && $0.hasNameChange }.count }

    func chooseAndScanFolder(initialPath: String?) {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.prompt = "扫描此文件夹"
        p.message = "选择需要离线分析并批量整理命名的截图或录屏文件夹（仅扫描当前层）"
        if let initP = initialPath, !initP.isEmpty {
            let exp = NSString(string: initP).expandingTildeInPath
            if FileManager.default.fileExists(atPath: exp) { p.directoryURL = URL(fileURLWithPath: exp) }
        }
        guard p.runModal() == .OK, let url = p.url else { return }
        startScan(folderURL: url)
    }

    func startScan(folderURL: URL) {
        let token = scanTokenBox.rotate()
        folderPath = folderURL.path; items = []; lastRenamePairs = []
        processedCount = 0; totalCount = 0; isScanning = true; statusMessage = "正在扫描文件夹…"
        let style = namingStyle, box = scanTokenBox
        workQueue.async { [weak self] in
            let files = CaptureFileOperations.scanFolder(folderURL)
            DispatchQueue.main.async {
                guard let self, box.current() == token else { return }
                self.totalCount = files.count
                if files.isEmpty { self.isScanning = false; self.statusMessage = "当前文件夹内没有可处理的图片或录屏文件"; return }
                self.statusMessage = "正在离线分析 0 / \(files.count)…"
            }
            for (idx, file) in files.enumerated() {
                if box.current() != token { return }
                let evaluated = CaptureFileOperations.evaluateFile(file, namingStyle: style)
                DispatchQueue.main.async {
                    guard let self, box.current() == token else { return }
                    self.items.append(evaluated); self.processedCount = idx + 1
                    if self.processedCount < files.count { self.statusMessage = "正在离线分析 \(self.processedCount) / \(files.count)…" }
                    else { self.isScanning = false; self.statusMessage = "分析完成：共 \(files.count) 个文件，\(self.selectableCount) 项可智能重命名" }
                }
            }
        }
    }

    func updateNamingStyle(_ newStyle: CaptureNamingStyle) {
        namingStyle = newStyle
        for i in items.indices {
            let next = CaptureAnalyzer.suggestedFileName(for: items[i].analysis, originalURL: items[i].originalURL, style: newStyle, sourceKind: items[i].sourceKind)
            items[i].suggestedFileName = next
            let changed = next != items[i].originalFileName
            items[i].isSelected = items[i].analysis.shouldRename && changed
            items[i].skipReason = !items[i].analysis.shouldRename ? "内容信息不足（保守保留）" : (changed ? nil : "名称已规范")
        }
        if !isScanning && !items.isEmpty { statusMessage = "已按「\(newStyle.displayName)」更新建议名称，\(selectableCount) 项可重命名" }
    }

    func selectAllValid() { for i in items.indices { items[i].isSelected = items[i].analysis.shouldRename && items[i].hasNameChange } }
    func deselectAll() { for i in items.indices { items[i].isSelected = false } }

    func executeRename() {
        guard !isScanning else { return }
        var metaMap: [String: CaptureAnalysisResult] = [:]
        var reqPairs: [(String, String)] = []
        for it in items where it.isSelected && it.hasNameChange {
            metaMap[it.originalURL.path] = it.analysis
            reqPairs.append((it.originalURL.path, it.originalURL.deletingLastPathComponent().appendingPathComponent(it.suggestedFileName).path))
        }
        guard !reqPairs.isEmpty else { statusMessage = "当前没有勾选任何需要改名的文件"; return }
        let res = CaptureAnalyzer.batchRename(mode: "rename", pairs: reqPairs)
        guard !res.applied.isEmpty else { statusMessage = "未能完成改名，请检查文件权限或文件是否仍存在"; return }
        lastRenamePairs = res.applied
        for pair in res.applied {
            if let meta = metaMap[pair.oldPath] { CaptureFileOperations.writeSpotlightComment(for: URL(fileURLWithPath: pair.newPath), result: meta) }
        }
        onBatchApplied?(res.applied, metaMap)
        let lookup = Dictionary(uniqueKeysWithValues: res.applied.map { ($0.oldPath, $0.newPath) })
        let style = namingStyle
        items = items.map { it in
            guard let np = lookup[it.originalURL.path] else { return it }
            let url = URL(fileURLWithPath: np)
            return BatchOrganizerItem(originalURL: url, sourceKind: it.sourceKind, analysis: it.analysis,
                                      suggestedFileName: CaptureAnalyzer.suggestedFileName(for: it.analysis, originalURL: url, style: style, sourceKind: it.sourceKind),
                                      isSelected: false, skipReason: "已改名 ✓")
        }
        statusMessage = "已完成批量改名 \(res.applied.count) 项，支持随时一键撤销"
    }

    func undoLastBatchRename() {
        guard !lastRenamePairs.isEmpty else { return }
        let res = CaptureAnalyzer.batchRename(mode: "undo", pairs: lastRenamePairs.map { ($0.oldPath, $0.newPath) })
        lastRenamePairs = []
        if !res.applied.isEmpty {
            onBatchUndone?(res.applied)
            let lookup = Dictionary(uniqueKeysWithValues: res.applied.map { ($0.newPath, $0.oldPath) })
            let style = namingStyle
            items = items.map { it in
                guard let op = lookup[it.originalURL.path] else { return it }
                let url = URL(fileURLWithPath: op)
                let sug = CaptureAnalyzer.suggestedFileName(for: it.analysis, originalURL: url, style: style, sourceKind: it.sourceKind)
                let changed = sug != url.lastPathComponent
                return BatchOrganizerItem(originalURL: url, sourceKind: it.sourceKind, analysis: it.analysis, suggestedFileName: sug,
                                          isSelected: it.analysis.shouldRename && changed, skipReason: changed ? nil : "名称已规范")
            }
        }
        statusMessage = res.failed > 0 ? "已撤销恢复 \(res.applied.count) 项，\(res.failed) 项因原路径被占用已跳过" : "已 100% 撤销恢复全部 \(res.applied.count) 个原文件名"
    }

    func cancelAndRelease() { _ = scanTokenBox.rotate(); items.removeAll(); lastRenamePairs.removeAll() }
}

@MainActor
final class BatchOrganizerController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let viewModel = BatchOrganizerViewModel()
    private var onWindowClosed: (() -> Void)?

    func show(initialDirectory: String?, namingStyle: CaptureNamingStyle,
              onBatchApplied: @escaping ([BatchRenamePair], [String: CaptureAnalysisResult]) -> Void,
              onBatchUndone: @escaping ([BatchRenamePair]) -> Void, onClose: @escaping () -> Void) {
        viewModel.namingStyle = namingStyle; viewModel.onBatchApplied = onBatchApplied
        viewModel.onBatchUndone = onBatchUndone; onWindowClosed = onClose
        if let win = window { win.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 560), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        win.title = "旧文件离线分析与批量整理"; win.minSize = NSSize(width: 700, height: 440)
        win.contentViewController = NSHostingController(rootView: BatchOrganizerView(viewModel: viewModel) { [weak self] in self?.window?.close() })
        win.center(); win.isReleasedWhenClosed = false; win.delegate = self
        window = win; win.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        if let dir = initialDirectory, !dir.isEmpty { viewModel.folderPath = NSString(string: dir).expandingTildeInPath }
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.cancelAndRelease(); window?.delegate = nil; window?.contentViewController = nil; window = nil
        let cb = onWindowClosed; onWindowClosed = nil; cb?()
    }
}

private struct BatchOrganizerView: View {
    @ObservedObject var viewModel: BatchOrganizerViewModel
    let closeWindow: () -> Void
    private static let df: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"; return f }()

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button { viewModel.chooseAndScanFolder(initialPath: viewModel.folderPath) } label: { Label("选择文件夹并扫描…", systemImage: "folder.badge.plus") }
                    .buttonStyle(.borderedProminent).disabled(viewModel.isScanning)
                if !viewModel.folderPath.isEmpty {
                    Button { viewModel.startScan(folderURL: URL(fileURLWithPath: viewModel.folderPath)) } label: { Image(systemName: "arrow.clockwise") }
                        .help("重新扫描").disabled(viewModel.isScanning)
                    Text(viewModel.folderPath).font(.system(size: 11.5)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Picker("命名格式", selection: Binding(get: { viewModel.namingStyle }, set: { viewModel.updateNamingStyle($0) })) {
                    ForEach(CaptureNamingStyle.allCases) { Text($0.displayName).tag($0) }
                }.pickerStyle(.menu).frame(width: 170).disabled(viewModel.isScanning)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(viewModel.statusMessage).font(.system(size: 12, weight: .medium))
                    Spacer()
                    if !viewModel.items.isEmpty && !viewModel.isScanning {
                        Button("全选有效项") { viewModel.selectAllValid() }.controlSize(.small)
                        Button("取消全选") { viewModel.deselectAll() }.controlSize(.small)
                    }
                }
                if viewModel.isScanning && viewModel.totalCount > 0 {
                    ProgressView(value: Double(viewModel.processedCount), total: Double(viewModel.totalCount)).progressViewStyle(.linear)
                }
            }.padding(10).background(Color.primary.opacity(0.04)).clipShape(RoundedRectangle(cornerRadius: 8))

            if viewModel.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack").font(.system(size: 32)).foregroundColor(.secondary)
                    Text(viewModel.isScanning ? "正在离线分析图片与视频内容…" : "点击左上角「选择文件夹并扫描…」预览重命名建议").font(.system(size: 13)).foregroundColor(.secondary)
                    Text("纯本地识别，不联网、不上传、不覆盖已有文件，支持改名后一键撤销").font(.system(size: 11)).foregroundColor(.secondary.opacity(0.8))
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.primary.opacity(0.025)).clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                List {
                    ForEach($viewModel.items) { $item in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $item.isSelected).labelsHidden().disabled(!item.analysis.shouldRename || !item.hasNameChange)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(item.originalFileName).font(.system(size: 11.5)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                                    Image(systemName: "arrow.right").font(.system(size: 10)).foregroundColor(.secondary)
                                    Text(item.suggestedFileName).font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(item.hasNameChange && item.analysis.shouldRename ? .primary : .secondary).lineLimit(1).truncationMode(.middle)
                                }
                                HStack(spacing: 8) {
                                    Text(item.analysis.category).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 6).padding(.vertical, 1.5)
                                        .background(Color.accentColor.opacity(0.14)).foregroundColor(.accentColor).clipShape(Capsule())
                                    Text("拍摄 \(Self.df.string(from: item.analysis.capturedDate))").font(.system(size: 10.5).monospacedDigit()).foregroundColor(.secondary)
                                    if let cd = item.analysis.contentDate, !cd.isEmpty { Text("内容 \(cd)").font(.system(size: 10.5).monospacedDigit()).foregroundColor(.teal) }
                                    Spacer()
                                    if let reason = item.skipReason {
                                        Text(reason).font(.system(size: 10.5)).foregroundColor(reason.contains("✓") ? .green : .orange)
                                    } else {
                                        Text("置信 \(Int(round(item.analysis.confidence * 100)))%").font(.system(size: 10.5).monospacedDigit()).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }.padding(.vertical, 3).help(item.analysis.summary.isEmpty ? item.originalFileName : "\(item.originalFileName)\n摘要：\(item.analysis.summary)")
                    }
                }.listStyle(.inset).clipShape(RoundedRectangle(cornerRadius: 8))
            }

            HStack(spacing: 10) {
                if !viewModel.lastRenamePairs.isEmpty {
                    Button { viewModel.undoLastBatchRename() } label: { Label("撤销本次批量改名（\(viewModel.lastRenamePairs.count)）", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(.bordered).tint(.orange)
                }
                Spacer()
                Button("关闭", action: closeWindow)
                Button { viewModel.executeRename() } label: {
                    Text(viewModel.selectedCount > 0 ? "一键执行改名（\(viewModel.selectedCount) 项）" : "一键执行改名").fontWeight(.semibold)
                }.buttonStyle(.borderedProminent).disabled(viewModel.isScanning || viewModel.selectedCount == 0)
            }
        }.padding(14).frame(minWidth: 700, minHeight: 440)
    }
}
