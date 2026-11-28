import AppKit
import Foundation

struct ScreenCaptureRect: Codable, Equatable {
    let x: Int32
    let y: Int32
    let width: Int32
    let height: Int32
}

/// 原生全屏选区框选蒙版：用于选区录屏，彻底绕开苹果系统易卡死的录屏工具条。
final class RegionSelectionController {
    private var window: OverlayKeyWindow?
    private var completion: ((ScreenCaptureRect?) -> Void)?

    func beginSelection(completion: @escaping (ScreenCaptureRect?) -> Void) {
        cancel()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            completion(nil)
            return
        }
        self.completion = completion

        let win = OverlayKeyWindow(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = false
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let canvas = SelectionCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
        canvas.onFinish = { [weak self] localRect in
            guard let self else { return }
            let screenFrame = screen.frame
            // AppKit 原点在左下角，screencapture -R 原点在主屏左上角
            let primaryHeight = (NSScreen.screens.first?.frame.height ?? screenFrame.height)
            let globalX = screenFrame.origin.x + localRect.origin.x
            let globalBottomY = screenFrame.origin.y + localRect.origin.y
            let topY = primaryHeight - (globalBottomY + localRect.size.height)

            let rect = ScreenCaptureRect(
                x: Int32(round(globalX)),
                y: Int32(round(topY)),
                width: Int32(round(localRect.size.width)),
                height: Int32(round(localRect.size.height))
            )
            let cb = self.completion
            self.cleanup()
            cb?(rect)
        }
        canvas.onCancel = { [weak self] in
            guard let self else { return }
            let cb = self.completion
            self.cleanup()
            cb?(nil)
        }

        win.contentView = canvas
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(canvas)
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        self.window = win
    }

    func cancel() {
        if window != nil {
            let cb = completion
            cleanup()
            cb?(nil)
        }
    }

    private func cleanup() {
        if window != nil {
            NSCursor.pop()
        }
        window?.orderOut(nil)
        window = nil
        completion = nil
    }
}

private final class OverlayKeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class SelectionCanvasView: NSView {
    var onFinish: ((NSRect) -> Void)?
    var onCancel: (() -> Void)?

    private var startPoint: NSPoint?
    private var currentRect: NSRect = .zero

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            onCancel?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel?()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        startPoint = p
        currentRect = NSRect(origin: p, size: .zero)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = startPoint else { return }
        let cur = convert(event.locationInWindow, from: nil)
        currentRect = NSRect(
            x: min(start.x, cur.x),
            y: min(start.y, cur.y),
            width: abs(cur.x - start.x),
            height: abs(cur.y - start.y)
        )
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard startPoint != nil else { return }
        startPoint = nil
        if currentRect.width >= 20 && currentRect.height >= 20 {
            onFinish?(currentRect)
        } else {
            onCancel?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        bounds.fill()

        // 顶部居中操作提示胶囊
        let tip = "拖动框选录屏区域，松手即开始录制  ·  按 Esc 或右键取消" as NSString
        let tipAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let tipSize = tip.size(withAttributes: tipAttrs)
        let pillRect = NSRect(
            x: (bounds.width - tipSize.width - 32) / 2,
            y: bounds.height - 64,
            width: tipSize.width + 32,
            height: 32
        )
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 16, yRadius: 16)
        NSColor.black.withAlphaComponent(0.72).setFill()
        pillPath.fill()
        tip.draw(
            at: NSPoint(x: pillRect.minX + 16, y: pillRect.minY + (pillRect.height - tipSize.height) / 2),
            withAttributes: tipAttrs
        )

        guard currentRect.width > 2 && currentRect.height > 2 else { return }

        // 挖空选区内部保持原亮度
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        NSColor.clear.setFill()
        currentRect.fill()
        NSGraphicsContext.restoreGraphicsState()

        // 醒目白色 + 红色外描边
        let borderPath = NSBezierPath(rect: currentRect)
        borderPath.lineWidth = 2
        NSColor.systemRed.withAlphaComponent(0.95).setStroke()
        borderPath.stroke()

        // 选区实时尺寸角标
        let sizeText = "\(Int(currentRect.width)) × \(Int(currentRect.height))" as NSString
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = sizeText.size(withAttributes: badgeAttrs)
        let badgeRect = NSRect(
            x: currentRect.minX,
            y: min(currentRect.maxY + 6, bounds.height - 30),
            width: textSize.width + 14,
            height: 22
        )
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6)
        NSColor.systemRed.withAlphaComponent(0.88).setFill()
        badgePath.fill()
        sizeText.draw(
            at: NSPoint(x: badgeRect.minX + 7, y: badgeRect.minY + 3),
            withAttributes: badgeAttrs
        )
    }
}

/// 选区录屏期间的纯穿透红虚线框：不拦截任何鼠标键盘事件，只清晰标明正在录制的范围。
final class RecordingBorderOverlay {
    private var window: NSWindow?

    func show(rect: ScreenCaptureRect) {
        hide()
        guard let primary = NSScreen.screens.first else { return }
        let pad: CGFloat = 3
        let primaryHeight = primary.frame.height
        let appKitY = primaryHeight - CGFloat(rect.y) - CGFloat(rect.height)
        let frame = NSRect(
            x: CGFloat(rect.x) - pad,
            y: appKitY - pad,
            width: CGFloat(rect.width) + pad * 2,
            height: CGFloat(rect.height) + pad * 2
        )

        let win = NSWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        win.level = .floating
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.sharingType = .none // macOS 尽量不把红框本身录进画面
        win.collectionBehavior = [.canJoinAllSpaces, .stationary]

        let view = BorderDrawView(frame: NSRect(origin: .zero, size: frame.size))
        win.contentView = view
        win.orderFrontRegardless()
        self.window = win
    }

    func hide() {
        window?.orderOut(nil)
        window = nil
    }
}

private final class BorderDrawView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let inset = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = NSBezierPath(roundedRect: inset, xRadius: 3, yRadius: 3)
        path.lineWidth = 2
        let dash: [CGFloat] = [6, 4]
        path.setLineDash(dash, count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.88).setStroke()
        path.stroke()
    }
}
