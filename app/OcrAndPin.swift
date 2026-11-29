import AppKit
import Foundation
import Vision

/// 苹果原生 Vision 离线文字识别：零额外体积、零后台常驻、支持中英文高精度提取。
enum OfflineOCR {
    static func recognizeText(fromImageAt path: String, completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let url = URL(fileURLWithPath: path)
            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "ControlForge.OCR", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取截图图像"])))
                }
                return
            }

            let request = VNRecognizeTextRequest { req, error in
                if let error {
                    DispatchQueue.main.async { completion(.failure(error)) }
                    return
                }
                let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                // 按视觉从上到下、同列从左到右排序，保证中文段落阅读顺序自然
                let sorted = observations.sorted { lhs, rhs in
                    let dy = abs(lhs.boundingBox.midY - rhs.boundingBox.midY)
                    if dy > 0.018 {
                        return lhs.boundingBox.midY > rhs.boundingBox.midY
                    }
                    return lhs.boundingBox.minX < rhs.boundingBox.minX
                }
                let lines = sorted.compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let merged = lines.joined(separator: "\n")
                DispatchQueue.main.async {
                    completion(.success(merged))
                }
            }

            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }
}

/// 悬浮贴图置顶管理器：用完双击关闭即彻底销毁释放图像内存，平时 0 后台开销。
@MainActor
final class PinnedImageManager {
    private var windows: [UUID: PinnedImageWindow] = [:]

    var activeCount: Int { windows.count }

    @discardableResult
    func pinImage(at path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        guard let image = NSImage(contentsOf: url) else {
            return false
        }
        return pin(image: image, sourcePath: path)
    }

    @discardableResult
    func pin(image: NSImage, sourcePath: String?) -> Bool {
        let id = UUID()
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let rawSize = image.size.width > 0 && image.size.height > 0
            ? image.size
            : NSSize(width: 480, height: 320)

        // 首次贴图智能限制在合理舒适尺寸内，用户随后可滚轮自由缩放
        let maxW = min(visible.width * 0.52, 680)
        let maxH = min(visible.height * 0.56, 520)
        let ratio = min(1.0, min(maxW / rawSize.width, maxH / rawSize.height))
        let initSize = NSSize(
            width: max(180, round(rawSize.width * ratio)),
            height: max(120, round(rawSize.height * ratio))
        )

        // 多张贴图轻微错开避免完全重叠
        let offset = CGFloat(windows.count % 6) * 24
        let origin = NSPoint(
            x: round(visible.midX - initSize.width / 2 + offset),
            y: round(visible.midY - initSize.height / 2 - offset)
        )

        let win = PinnedImageWindow(
            id: id,
            image: image,
            sourcePath: sourcePath,
            initialFrame: NSRect(origin: origin, size: initSize),
            onCloseOne: { [weak self] closedID in
                self?.close(id: closedID)
            },
            onCloseAll: { [weak self] in
                self?.closeAll()
            }
        )
        windows[id] = win
        win.orderFrontRegardless()
        return true
    }

    func close(id: UUID) {
        if let win = windows.removeValue(forKey: id) {
            win.orderOut(nil)
        }
    }

    func closeAll() {
        let all = windows.values
        windows.removeAll()
        for w in all {
            w.orderOut(nil)
        }
    }
}

private final class PinnedImageWindow: NSPanel {
    let pinID: UUID
    private let baseSize: NSSize
    private let sourcePath: String?
    private let pinImage: NSImage
    private var currentScale: CGFloat = 1.0
    private let onCloseOne: (UUID) -> Void
    private let onCloseAll: () -> Void

    init(
        id: UUID,
        image: NSImage,
        sourcePath: String?,
        initialFrame: NSRect,
        onCloseOne: @escaping (UUID) -> Void,
        onCloseAll: @escaping () -> Void
    ) {
        self.pinID = id
        self.pinImage = image
        self.sourcePath = sourcePath
        self.baseSize = initialFrame.size
        self.onCloseOne = onCloseOne
        self.onCloseAll = onCloseAll

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = PinnedCanvasView(frame: NSRect(origin: .zero, size: initialFrame.size), image: image)
        view.onScrollScale = { [weak self] delta in
            self?.applyWheelScale(delta: delta)
        }
        view.onDoubleClick = { [weak self] in
            guard let self else { return }
            self.onCloseOne(self.pinID)
        }
        view.contextMenuProvider = { [weak self] in
            self?.buildContextMenu()
        }
        contentView = view
    }

    override var canBecomeKey: Bool { true }

    private func applyWheelScale(delta: CGFloat) {
        let factor = 1.0 + (delta * 0.04)
        let nextScale = min(max(currentScale * factor, 0.35), 3.0)
        guard abs(nextScale - currentScale) > 0.004 else { return }
        currentScale = nextScale

        let oldFrame = frame
        let newW = round(baseSize.width * currentScale)
        let newH = round(baseSize.height * currentScale)
        let newOrigin = NSPoint(
            x: round(oldFrame.midX - newW / 2),
            y: round(oldFrame.midY - newH / 2)
        )
        setFrame(NSRect(origin: newOrigin, size: NSSize(width: newW, height: newH)), display: true)
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let copyItem = NSMenuItem(title: "复制图片到剪贴板", action: #selector(copyImage), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        if sourcePath != nil {
            let revealItem = NSMenuItem(title: "在访达中定位原图", action: #selector(revealSource), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)
        }

        menu.addItem(.separator())

        let resetItem = NSMenuItem(title: "还原初始大小", action: #selector(resetScale), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        for (title, alpha) in [("不透明 (100%)", 1.0), ("微透明 (80%)", 0.8), ("半透明 (55%)", 0.55)] {
            let item = NSMenuItem(title: title, action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = alpha
            item.state = abs(alphaValue - alpha) < 0.05 ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭此贴图（也可双击关闭）", action: #selector(closeSelf), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        let closeAllItem = NSMenuItem(title: "关闭全部贴图", action: #selector(closeAllPins), keyEquivalent: "")
        closeAllItem.target = self
        menu.addItem(closeAllItem)

        return menu
    }

    @objc private func copyImage() {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let tiff = pinImage.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
        }
        pb.writeObjects([pinImage])
    }

    @objc private func revealSource() {
        if let path = sourcePath {
            SystemHardware.revealInFinder(path: path)
        }
    }

    @objc private func resetScale() {
        currentScale = 1.0
        let old = frame
        let origin = NSPoint(x: round(old.midX - baseSize.width / 2), y: round(old.midY - baseSize.height / 2))
        setFrame(NSRect(origin: origin, size: baseSize), display: true)
    }

    @objc private func setOpacity(_ sender: NSMenuItem) {
        if let alpha = sender.representedObject as? Double {
            alphaValue = CGFloat(alpha)
        }
    }

    @objc private func closeSelf() {
        onCloseOne(pinID)
    }

    @objc private func closeAllPins() {
        onCloseAll()
    }
}

private final class PinnedCanvasView: NSView {
    private let image: NSImage
    var onScrollScale: ((CGFloat) -> Void)?
    var onDoubleClick: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu?)?

    init(frame: NSRect, image: NSImage) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1.2
        layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY
        if abs(dy) > 0.01 {
            let normalized = event.hasPreciseScrollingDeltas ? dy * 0.12 : dy
            onScrollScale?(normalized)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?()
    }
}
