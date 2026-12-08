import AppKit
import Foundation

struct ScreenCaptureRect: Codable, Equatable {
    let x: Int32
    let y: Int32
    let width: Int32
    let height: Int32
}

/// 真多屏统一坐标映射层（CG 全局左上角原点 <-> AppKit 主屏左下角原点）
enum DisplayCoordinateMapper {
    /// 主屏高度（CG 全局坐标原点在主屏左上角，即 NSScreen.screens.first）
    static func primaryScreenHeight() -> CGFloat {
        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
    }

    /// 匹配当前鼠标指针所在的显示器
    static func screenContainingMouse() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        let screens = NSScreen.screens
        if let hit = screens.first(where: { $0.frame.contains(mouse) }) { return hit }
        if let edge = screens.first(where: {
            mouse.x >= $0.frame.minX && mouse.x <= $0.frame.maxX &&
            mouse.y >= $0.frame.minY && mouse.y <= $0.frame.maxY
        }) { return edge }
        return NSScreen.main ?? screens.first ?? NSScreen()
    }

    /// 将 CG 全局坐标矩形中心换算为 AppKit 坐标后匹配所在显示器
    static func screenContaining(cgRect: CGRect) -> NSScreen {
        let screens = NSScreen.screens
        let appRect = appKitRect(fromCGRect: cgRect)
        let center = NSPoint(x: appRect.midX, y: appRect.midY)
        if let hit = screens.first(where: { $0.frame.contains(center) }) { return hit }
        if let edge = screens.first(where: {
            center.x >= $0.frame.minX && center.x <= $0.frame.maxX &&
            center.y >= $0.frame.minY && center.y <= $0.frame.maxY
        }) { return edge }
        if let maxOverlap = screens.max(by: {
            let i0 = $0.frame.intersection(appRect)
            let i1 = $1.frame.intersection(appRect)
            let a0 = i0.isNull ? 0 : i0.width * i0.height
            let a1 = i1.isNull ? 0 : i1.width * i1.height
            return a0 < a1
        }) {
            let inter = maxOverlap.frame.intersection(appRect)
            if !inter.isNull && inter.width > 0 && inter.height > 0 { return maxOverlap }
        }
        return NSScreen.main ?? screens.first ?? NSScreen()
    }

    /// CG 全局坐标 -> AppKit 全局坐标
    static func appKitRect(fromCGRect r: CGRect) -> NSRect {
        let primaryH = primaryScreenHeight()
        return NSRect(x: r.origin.x, y: primaryH - r.origin.y - r.size.height, width: r.size.width, height: r.size.height)
    }

    /// AppKit 全局坐标 -> CG 全局坐标
    static func cgRect(fromAppKitRect r: NSRect) -> CGRect {
        let primaryH = primaryScreenHeight()
        return CGRect(x: r.origin.x, y: primaryH - r.origin.y - r.size.height, width: r.size.width, height: r.size.height)
    }

    /// 提取显示器对应的 CGDirectDisplayID
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        return CGDirectDisplayID(num.uint32Value)
    }

    /// 返回鼠标所在屏在 NSScreen.screens 中的 1-based 索引，兜底 1
    static func displayNumberForMouse() -> UInt32 {
        let target = screenContainingMouse()
        let targetID = displayID(for: target)
        if let idx = NSScreen.screens.firstIndex(where: {
            $0 === target || (targetID != nil && displayID(for: $0) == targetID)
        }) {
            return UInt32(idx + 1)
        }
        return 1
    }
}

/// 原生全屏多显示器选区框选蒙版（绕开系统易卡死录屏条，主副屏均可直接拖拽框选）
final class RegionSelectionController {
    private var windows: [OverlayKeyWindow] = []
    private var completion: ((ScreenCaptureRect?) -> Void)?
    private var keyMonitor: Any?
    private var cursorPushed = false

    func beginSelection(completion: @escaping (ScreenCaptureRect?) -> Void) {
        cancel()
        let screens = NSScreen.screens
        guard !screens.isEmpty else { completion(nil); return }
        self.completion = completion
        let mouseScreen = DisplayCoordinateMapper.screenContainingMouse()
        let mouseScreenID = DisplayCoordinateMapper.displayID(for: mouseScreen)

        var created: [OverlayKeyWindow] = []
        var keyTarget: (OverlayKeyWindow, SelectionCanvasView)?

        for screen in screens {
            let win = OverlayKeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.setFrame(screen.frame, display: false)
            win.level = .screenSaver; win.isOpaque = false; win.backgroundColor = .clear
            win.hasShadow = false; win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let canvas = SelectionCanvasView(frame: NSRect(origin: .zero, size: screen.frame.size))
            canvas.onFinish = { [weak self] local in
                guard let self else { return }
                let appKitGlobal = NSRect(
                    x: screen.frame.origin.x + local.origin.x,
                    y: screen.frame.origin.y + local.origin.y,
                    width: local.size.width,
                    height: local.size.height
                )
                let cg = DisplayCoordinateMapper.cgRect(fromAppKitRect: appKitGlobal)
                let rect = ScreenCaptureRect(
                    x: Int32(round(cg.origin.x)),
                    y: Int32(round(cg.origin.y)),
                    width: Int32(round(cg.size.width)),
                    height: Int32(round(cg.size.height))
                )
                let cb = self.completion; self.cleanup(); cb?(rect)
            }
            canvas.onCancel = { [weak self] in
                guard let self else { return }
                let cb = self.completion; self.cleanup(); cb?(nil)
            }
            win.contentView = canvas
            created.append(win)

            let isMouseScreen = (screen === mouseScreen) || (mouseScreenID != nil && DisplayCoordinateMapper.displayID(for: screen) == mouseScreenID)
            if isMouseScreen || keyTarget == nil {
                keyTarget = (win, canvas)
            }
        }

        self.windows = created
        for win in created {
            win.orderFrontRegardless()
        }
        if let (keyWin, keyCanvas) = keyTarget {
            keyWin.makeKeyAndOrderFront(nil)
            keyWin.makeFirstResponder(keyCanvas)
        }
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        cursorPushed = true

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                DispatchQueue.main.async { self?.cancel() }
                return nil
            }
            return event
        }
    }

    func cancel() {
        guard !windows.isEmpty else { return }
        let cb = completion; cleanup(); cb?(nil)
    }

    private func cleanup() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        for win in windows {
            win.orderOut(nil)
        }
        windows.removeAll()
        completion = nil
    }
}

private final class OverlayKeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class SelectionCanvasView: NSView {
    var onFinish: ((NSRect) -> Void)?
    var onCancel: (() -> Void)?
    private var startPoint: NSPoint?
    private var currentRect: NSRect = .zero

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onCancel?() } }
    override func rightMouseDown(with event: NSEvent) { onCancel?() }
    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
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

/// 选区录屏期间穿透红虚线框（不挡点击、防入镜、支持主副屏精准定位）
final class RecordingBorderOverlay {
    private var window: NSWindow?

    func show(rect: ScreenCaptureRect) {
        hide()
        guard !NSScreen.screens.isEmpty else { return }
        let pad: CGFloat = 3
        let cgRect = CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y), width: CGFloat(rect.width), height: CGFloat(rect.height))
        let frame = DisplayCoordinateMapper.appKitRect(fromCGRect: cgRect).insetBy(dx: -pad, dy: -pad)
        let win = UnconstrainedBorderWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.setFrame(frame, display: false)
        win.level = .floating; win.isOpaque = false; win.backgroundColor = .clear; win.hasShadow = false
        win.ignoresMouseEvents = true; win.sharingType = .none; win.collectionBehavior = [.canJoinAllSpaces, .stationary]
        win.contentView = BorderDrawView(frame: NSRect(origin: .zero, size: frame.size))
        win.orderFrontRegardless()
        self.window = win
    }

    func hide() { window?.orderOut(nil); window = nil }
}

private final class UnconstrainedBorderWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class BorderDrawView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 3, yRadius: 3)
        p.lineWidth = 2; p.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.88).setStroke(); p.stroke()
    }
}
