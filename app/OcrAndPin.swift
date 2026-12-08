import AppKit
import Foundation
import Vision

/// 苹果原生 Vision 离线文字识别
enum OfflineOCR {
    static func recognizeText(fromImageAt path: String, completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                DispatchQueue.main.async { completion(.failure(NSError(domain: "ControlForge.OCR", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取截图图像"]))) }
                return
            }
            recognizeText(cgImage: cg, completion: completion)
        }
    }

    static func recognizeText(cgImage cg: CGImage, completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let req = VNRecognizeTextRequest { r, err in
                if let err { DispatchQueue.main.async { completion(.failure(err)) }; return }
                let sorted = ((r.results as? [VNRecognizedTextObservation]) ?? []).sorted { a, b in
                    abs(a.boundingBox.midY - b.boundingBox.midY) > 0.018 ? a.boundingBox.midY > b.boundingBox.midY : a.boundingBox.minX < b.boundingBox.minX
                }
                let text = sorted.compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
                DispatchQueue.main.async { completion(.success(text)) }
            }
            req.recognitionLevel = .accurate; req.usesLanguageCorrection = true; req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            do { try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req]) }
            catch { DispatchQueue.main.async { completion(.failure(error)) } }
        }
    }
}

/// 悬浮贴图置顶管理器：拖拽、滚轮缩放、透明度调节、右键秒识字、双击关闭即释放内存
@MainActor
final class PinnedImageManager {
    private var windows: [UUID: PinnedImageWindow] = [:]
    var activeCount: Int { windows.count }

    @discardableResult
    func pinImage(at path: String, resolvePath: ((String) -> String)? = nil, onFeedback: ((String, ToastKind) -> Void)? = nil) -> Bool {
        guard let image = NSImage(contentsOfFile: path) else { return false }
        return pin(image: image, sourcePath: path, resolvePath: resolvePath, onFeedback: onFeedback)
    }

    @discardableResult
    func pin(image: NSImage, sourcePath: String?, resolvePath: ((String) -> String)? = nil, onFeedback: ((String, ToastKind) -> Void)? = nil) -> Bool {
        let id = UUID()
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let raw = image.size.width > 0 && image.size.height > 0 ? image.size : NSSize(width: 480, height: 320)
        let ratio = min(1.0, min(min(visible.width * 0.52, 680) / raw.width, min(visible.height * 0.56, 520) / raw.height))
        let size = NSSize(width: max(180, round(raw.width * ratio)), height: max(120, round(raw.height * ratio)))
        let off = CGFloat(windows.count % 6) * 24
        let origin = NSPoint(x: round(visible.midX - size.width / 2 + off), y: round(visible.midY - size.height / 2 - off))

        let win = PinnedImageWindow(id: id, image: image, sourcePath: sourcePath, resolvePath: resolvePath, frame: NSRect(origin: origin, size: size),
                                    onCloseOne: { [weak self] in self?.close(id: $0) },
                                    onCloseAll: { [weak self] in self?.closeAll() },
                                    onFeedback: onFeedback)
        windows[id] = win
        win.orderFrontRegardless()
        return true
    }

    func close(id: UUID) { windows.removeValue(forKey: id)?.orderOut(nil) }
    func closeAll() { windows.values.forEach { $0.orderOut(nil) }; windows.removeAll() }
}

private final class PinnedImageWindow: NSPanel {
    let pinID: UUID
    private let baseSize: NSSize
    private let sourcePath: String?
    private let resolvePath: ((String) -> String)?
    private let pinImage: NSImage
    private var currentScale: CGFloat = 1.0
    private let onCloseOne: (UUID) -> Void
    private let onCloseAll: () -> Void
    private let onFeedback: ((String, ToastKind) -> Void)?

    init(id: UUID, image: NSImage, sourcePath: String?, resolvePath: ((String) -> String)?, frame: NSRect, onCloseOne: @escaping (UUID) -> Void, onCloseAll: @escaping () -> Void, onFeedback: ((String, ToastKind) -> Void)?) {
        self.pinID = id; self.pinImage = image; self.sourcePath = sourcePath; self.resolvePath = resolvePath; self.baseSize = frame.size
        self.onCloseOne = onCloseOne; self.onCloseAll = onCloseAll; self.onFeedback = onFeedback
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = true; level = .floating
        isMovableByWindowBackground = true; hidesOnDeactivate = false; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = PinnedCanvasView(frame: NSRect(origin: .zero, size: frame.size), image: image)
        view.onScrollScale = { [weak self] in self?.applyScale($0) }
        view.onDoubleClick = { [weak self] in guard let self else { return }; self.onCloseOne(self.pinID) }
        view.contextMenuProvider = { [weak self] in self?.buildMenu() }
        contentView = view
    }

    override var canBecomeKey: Bool { true }

    private func applyScale(_ delta: CGFloat) {
        let next = min(max(currentScale * (1.0 + delta * 0.04), 0.35), 3.0)
        guard abs(next - currentScale) > 0.004 else { return }
        currentScale = next
        let old = frame
        let (w, h) = (round(baseSize.width * next), round(baseSize.height * next))
        setFrame(NSRect(x: round(old.midX - w / 2), y: round(old.midY - h / 2), width: w, height: h), display: true)
    }

    private func addItem(_ menu: NSMenu, _ title: String, _ sel: Selector, obj: Any? = nil, checked: Bool = false) {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        it.target = self; it.representedObject = obj; it.state = checked ? .on : .off
        menu.addItem(it)
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        addItem(m, "复制图片到剪贴板", #selector(copyImage))
        if sourcePath != nil {
            addItem(m, "提取图中文字（离线 OCR）", #selector(ocrSelf))
            addItem(m, "在访达中定位原图", #selector(revealSource))
        }
        m.addItem(.separator())
        addItem(m, "还原初始大小", #selector(resetScale))
        for (t, a) in [("不透明 (100%)", 1.0), ("微透明 (80%)", 0.8), ("半透明 (55%)", 0.55)] {
            addItem(m, t, #selector(setOpacity(_:)), obj: a, checked: abs(alphaValue - a) < 0.05)
        }
        m.addItem(.separator())
        addItem(m, "关闭此贴图（也可双击关闭）", #selector(closeSelf))
        addItem(m, "关闭全部贴图", #selector(closeAllPins))
        return m
    }

    @objc private func copyImage() {
        let pb = NSPasteboard.general; pb.clearContents()
        if let tiff = pinImage.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
        }
        pb.writeObjects([pinImage])
    }
    @objc private func ocrSelf() {
        let handle: (Result<String, Error>) -> Void = { [weak self] res in
            if case .success(let text) = res, !text.isEmpty {
                SystemHardware.copyTextToPasteboard(text)
                self?.onFeedback?("已从贴图提取 \(text.count) 字并复制 ✓", .success)
            } else {
                self?.onFeedback?("贴图中未识别到文字", .warning)
            }
        }
        if let cg = pinImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            OfflineOCR.recognizeText(cgImage: cg, completion: handle)
        } else if let p = sourcePath {
            OfflineOCR.recognizeText(fromImageAt: resolvePath?(p) ?? p, completion: handle)
        }
    }
    @objc private func revealSource() {
        if let p = sourcePath { SystemHardware.revealInFinder(path: resolvePath?(p) ?? p) }
    }
    @objc private func resetScale() {
        currentScale = 1.0
        let old = frame
        setFrame(NSRect(x: round(old.midX - baseSize.width / 2), y: round(old.midY - baseSize.height / 2), width: baseSize.width, height: baseSize.height), display: true)
    }
    @objc private func setOpacity(_ s: NSMenuItem) { if let a = s.representedObject as? Double { alphaValue = CGFloat(a) } }
    @objc private func closeSelf() { onCloseOne(pinID) }
    @objc private func closeAllPins() { onCloseAll() }
}

private final class PinnedCanvasView: NSView {
    private let image: NSImage
    var onScrollScale: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu?)?

    init(frame: NSRect, image: NSImage) {
        self.image = image; super.init(frame: frame)
        wantsLayer = true; layer?.cornerRadius = 10; layer?.masksToBounds = true
        layer?.borderWidth = 1.2; layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) { image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0) }
    override func scrollWheel(with e: NSEvent) {
        let dy = e.scrollingDeltaY
        if abs(dy) > 0.01 { onScrollScale?(e.hasPreciseScrollingDeltas ? dy * 0.12 : dy) }
    }
    override func mouseDown(with e: NSEvent) { if e.clickCount == 2 { onDoubleClick?() } else { super.mouseDown(with: e) } }
    override func menu(for e: NSEvent) -> NSMenu? { contextMenuProvider?() }
}
