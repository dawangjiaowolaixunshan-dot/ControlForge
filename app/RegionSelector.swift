import AppKit
import Foundation

struct ScreenCaptureRect: Codable, Equatable {
    let x: Int32
    let y: Int32
    let width: Int32
    let height: Int32
}

/// 原生全屏选区框选蒙版（绕开系统易卡死录屏条）
final class RegionSelectionController {
    private var window: OverlayKeyWindow?
    private var completion: ((ScreenCaptureRect?) -> Void)?

    func beginSelection(completion: @escaping (ScreenCaptureRect?) -> Void) {
        cancel()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { completion(nil); return }
        self.completion = completion
        let win = OverlayKeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.level = .screenSaver; win.isOpaque = false; win.backgroundColor = .clear
        win.hasShadow = false; win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let canvas = SelectionCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
        canvas.onFinish = { [weak self] local in
            guard let self else { return }
            let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
            let rect = ScreenCaptureRect(
                x: Int32(round(screen.frame.origin.x + local.origin.x)),
                y: Int32(round(primaryH - (screen.frame.origin.y + local.origin.y + local.size.height))),
                width: Int32(round(local.size.width)),
                height: Int32(round(local.size.height))
            )
            let cb = self.completion; self.cleanup(); cb?(rect)
        }
        canvas.onCancel = { [weak self] in let cb = self?.completion; self?.cleanup(); cb?(nil) }
        win.contentView = canvas
        win.makeKeyAndOrderFront(nil); win.makeFirstResponder(canvas)
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        self.window = win
    }

    func cancel() {
        guard window != nil else { return }
        let cb = completion; cleanup(); cb?(nil)
    }

    private func cleanup() {
        if window != nil { NSCursor.pop() }
        window?.orderOut(nil); window = nil; completion = nil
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
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onCancel?() } }
    override func rightMouseDown(with event: NSEvent) { onCancel?() }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        startPoint = p; currentRect = NSRect(origin: p, size: .zero); needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let s = startPoint else { return }
        let c = convert(event.locationInWindow, from: nil)
        currentRect = NSRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(c.x - s.x), height: abs(c.y - s.y))
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard startPoint != nil else { return }
        startPoint = nil
        if currentRect.width >= 20 && currentRect.height >= 20 { onFinish?(currentRect) } else { onCancel?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill(); bounds.fill()
        let tip = "拖动框选录屏区域，松手即开始录制  ·  按 Esc 或右键取消" as NSString
        let tipAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white]
        let ts = tip.size(withAttributes: tipAttrs)
        let pill = NSRect(x: (bounds.width - ts.width - 32) / 2, y: bounds.height - 64, width: ts.width + 32, height: 32)
        NSColor.black.withAlphaComponent(0.72).setFill(); NSBezierPath(roundedRect: pill, xRadius: 16, yRadius: 16).fill()
        tip.draw(at: NSPoint(x: pill.minX + 16, y: pill.minY + (pill.height - ts.height) / 2), withAttributes: tipAttrs)

        guard currentRect.width > 2 && currentRect.height > 2 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.compositingOperation = .clear
        NSColor.clear.setFill(); currentRect.fill()
        NSGraphicsContext.restoreGraphicsState()

        let border = NSBezierPath(rect: currentRect); border.lineWidth = 2
        NSColor.systemRed.withAlphaComponent(0.95).setStroke(); border.stroke()

        let badge = "\(Int(currentRect.width)) × \(Int(currentRect.height))" as NSString
        let bAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
        let bs = badge.size(withAttributes: bAttrs)
        let br = NSRect(x: currentRect.minX, y: min(currentRect.maxY + 6, bounds.height - 30), width: bs.width + 14, height: 22)
        NSColor.systemRed.withAlphaComponent(0.88).setFill(); NSBezierPath(roundedRect: br, xRadius: 6, yRadius: 6).fill()
        badge.draw(at: NSPoint(x: br.minX + 7, y: br.minY + 3), withAttributes: bAttrs)
    }
}

/// 选区录屏期间穿透红虚线框（不挡点击、防入镜）
final class RecordingBorderOverlay {
    private var window: NSWindow?

    func show(rect: ScreenCaptureRect) {
        hide()
        guard let primary = NSScreen.screens.first else { return }
        let pad: CGFloat = 3
        let frame = NSRect(
            x: CGFloat(rect.x) - pad,
            y: primary.frame.height - CGFloat(rect.y) - CGFloat(rect.height) - pad,
            width: CGFloat(rect.width) + pad * 2,
            height: CGFloat(rect.height) + pad * 2
        )
        let win = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.level = .floating; win.isOpaque = false; win.backgroundColor = .clear; win.hasShadow = false
        win.ignoresMouseEvents = true; win.sharingType = .none; win.collectionBehavior = [.canJoinAllSpaces, .stationary]
        win.contentView = BorderDrawView(frame: NSRect(origin: .zero, size: frame.size))
        win.orderFrontRegardless()
        self.window = win
    }

    func hide() { window?.orderOut(nil); window = nil }
}

private final class BorderDrawView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 3, yRadius: 3)
        p.lineWidth = 2; p.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.88).setStroke(); p.stroke()
    }
}
