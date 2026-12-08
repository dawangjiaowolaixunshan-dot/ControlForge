import AppKit
import Foundation
import QuartzCore

struct ScreenCaptureRect: Codable, Equatable {
    let x: Int32
    let y: Int32
    let width: Int32
    let height: Int32
}

/// 冻结万能框选动作类型
enum FrozenCaptureAction: String {
    case saveAndCopy
    case redactAndCopy
    case ocr
    case annotate
    case pin
    case addToBasket
}

/// 冻结万能框选返回结果（内存直出零临时文件）
struct FrozenCaptureSelection {
    let action: FrozenCaptureAction
    let cgImage: CGImage
    let cgRect: CGRect
    let pickedHexColor: String?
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

// MARK: - 多屏瞬时冻结万能框选（窗口吸附 + 9×9 放大镜取色 + 八向微调 + 贴边分流工具栏）

final class FrozenCaptureOverlayController {
    private var sessions: [(win: OverlayKeyWindow, canvas: FrozenCanvasView, screen: NSScreen)] = []
    private weak var lockedCanvas: FrozenCanvasView?
    private var completion: ((FrozenCaptureSelection?) -> Void)?
    private var onColorPicked: ((String) -> Void)?
    private var presetAction: FrozenCaptureAction?
    private var localMonitor: Any?
    private var cursorPushed = false

    func beginCapture(
        presetAction: FrozenCaptureAction? = nil,
        onColorPicked: ((String) -> Void)? = nil,
        completion: @escaping (FrozenCaptureSelection?) -> Void
    ) {
        cancel()
        let screens = NSScreen.screens
        guard !screens.isEmpty else { completion(nil); return }

        self.presetAction = presetAction
        let windowRects = Self.collectVisibleWindowRects(screens: screens)
        var created: [(OverlayKeyWindow, FrozenCanvasView, NSScreen)] = []
        let mouseScreen = DisplayCoordinateMapper.screenContainingMouse()
        let mouseScreenID = DisplayCoordinateMapper.displayID(for: mouseScreen)
        var keyTarget: (OverlayKeyWindow, FrozenCanvasView)?

        for screen in screens {
            guard let did = DisplayCoordinateMapper.displayID(for: screen),
                  let frozen = CGDisplayCreateImage(did) else { continue }

            let localWindowRects: [NSRect] = windowRects.compactMap { cgWin in
                let appWin = DisplayCoordinateMapper.appKitRect(fromCGRect: cgWin)
                let inter = appWin.intersection(screen.frame)
                guard !inter.isNull, inter.width >= 16, inter.height >= 16 else { return nil }
                return NSRect(
                    x: inter.origin.x - screen.frame.origin.x,
                    y: inter.origin.y - screen.frame.origin.y,
                    width: inter.width,
                    height: inter.height
                )
            }

            let win = OverlayKeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.setFrame(screen.frame, display: false)
            win.level = .screenSaver
            win.isOpaque = true
            win.backgroundColor = .black
            win.hasShadow = false
            win.acceptsMouseMovedEvents = true
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let canvas = FrozenCanvasView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                frozenImage: frozen,
                contentsScale: screen.backingScaleFactor,
                snapWindowRects: localWindowRects,
                presetAction: presetAction
            )
            canvas.onDidStartInteraction = { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                self.lockedCanvas = canvas
                for item in self.sessions where item.canvas !== canvas {
                    item.canvas.clearSelectionAndCursor()
                }
            }
            canvas.onCompleteAction = { [weak self, weak canvas] action, localRect, hex in
                guard let self, let canvas else { return }
                self.finish(canvas: canvas, screen: screen, action: action, localRect: localRect, hex: hex)
            }
            canvas.onCancel = { [weak self] in
                self?.cancel()
            }

            win.contentView = canvas
            created.append((win, canvas, screen))

            let isMouseScreen = (screen === mouseScreen) || (mouseScreenID != nil && DisplayCoordinateMapper.displayID(for: screen) == mouseScreenID)
            if isMouseScreen || keyTarget == nil {
                keyTarget = (win, canvas)
            }
        }

        guard !created.isEmpty else {
            completion(nil)
            return
        }

        self.sessions = created
        self.onColorPicked = onColorPicked
        self.completion = completion

        for (win, _, _) in created {
            win.orderFrontRegardless()
        }
        if let (keyWin, keyCanvas) = keyTarget {
            keyWin.makeKeyAndOrderFront(nil)
            keyWin.makeFirstResponder(keyCanvas)
            let pt = keyCanvas.convert(keyWin.mouseLocationOutsideOfEventStream, from: nil)
            if keyCanvas.bounds.contains(pt) {
                keyCanvas.updateHoverCursor(at: pt)
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.push()
        cursorPushed = true

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .keyDown]) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .mouseMoved:
                self.handleGlobalMouseMove()
                return event
            case .keyDown:
                if event.keyCode == 53 {
                    DispatchQueue.main.async { self.cancel() }
                    return nil
                }
                if self.presetAction == nil {
                    if event.keyCode == 36 || event.keyCode == 76 {
                        if let active = self.lockedCanvas, active.triggerConfirmIfLocked() {
                            return nil
                        }
                    }
                    let chars = event.charactersIgnoringModifiers?.lowercased()
                    if event.keyCode == 8 || chars == "c" {
                        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                        if mods.isDisjoint(with: [.command, .control, .option]) {
                            DispatchQueue.main.async { self.pickColorUnderMouseAndClose() }
                            return nil
                        }
                    }
                }
                return event
            default:
                return event
            }
        }
    }

    func cancel() {
        guard !sessions.isEmpty || completion != nil else { return }
        let cb = completion
        cleanup()
        cb?(nil)
    }

    private func handleGlobalMouseMove() {
        if let locked = lockedCanvas, locked.isSelectionLockedOrDragging {
            return
        }
        let mouseGlobal = NSEvent.mouseLocation
        for (win, canvas, screen) in sessions {
            if screen.frame.contains(mouseGlobal) {
                if NSApp.keyWindow !== win {
                    win.makeKey()
                    win.makeFirstResponder(canvas)
                }
                let local = NSPoint(x: mouseGlobal.x - screen.frame.minX, y: mouseGlobal.y - screen.frame.minY)
                canvas.updateHoverCursor(at: local)
            } else {
                canvas.clearHoverCursorOnly()
            }
        }
    }

    private func pickColorUnderMouseAndClose() {
        let mouseGlobal = NSEvent.mouseLocation
        let targetSession = sessions.first(where: { $0.screen.frame.contains(mouseGlobal) }) ?? sessions.first
        guard let item = targetSession else { cancel(); return }
        let local = NSPoint(x: mouseGlobal.x - item.screen.frame.minX, y: mouseGlobal.y - item.screen.frame.minY)
        if let hex = item.canvas.sampleHexColor(at: local) {
            SystemHardware.copyTextToPasteboard(hex)
            let pickedCb = onColorPicked
            let finishCb = completion
            cleanup()
            pickedCb?(hex)
            finishCb?(nil)
        } else {
            cancel()
        }
    }

    private func finish(canvas: FrozenCanvasView, screen: NSScreen, action: FrozenCaptureAction, localRect: NSRect, hex: String?) {
        let bounds = canvas.bounds
        let img = canvas.frozenImage
        let sx = CGFloat(img.width) / max(1, bounds.width)
        let sy = CGFloat(img.height) / max(1, bounds.height)
        let cropRect = CGRect(
            x: max(0, round(localRect.minX * sx)),
            y: max(0, round((bounds.height - localRect.maxY) * sy)),
            width: max(1, min(CGFloat(img.width) - round(localRect.minX * sx), round(localRect.width * sx))),
            height: max(1, min(CGFloat(img.height) - round((bounds.height - localRect.maxY) * sy), round(localRect.height * sy)))
        )
        guard let cropped = img.cropping(to: cropRect) else {
            cancel()
            return
        }
        let appKitGlobal = NSRect(
            x: screen.frame.origin.x + localRect.origin.x,
            y: screen.frame.origin.y + localRect.origin.y,
            width: localRect.size.width,
            height: localRect.size.height
        )
        let cgRect = DisplayCoordinateMapper.cgRect(fromAppKitRect: appKitGlobal)
        let result = FrozenCaptureSelection(action: action, cgImage: cropped, cgRect: cgRect, pickedHexColor: hex)
        let cb = completion
        cleanup()
        cb?(result)
    }

    private func cleanup() {
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        for (win, canvas, _) in sessions {
            canvas.teardownToolbar()
            win.orderOut(nil)
        }
        sessions.removeAll()
        lockedCanvas = nil
        completion = nil
        onColorPicked = nil
        presetAction = nil
    }

    private static func collectVisibleWindowRects(screens: [NSScreen]) -> [CGRect] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let ignoredOwners: Set<String> = [
            "Dock", "程序坞", "Window Server", "Control Center", "控制中心",
            "Wallpaper", "壁纸", "Notification Center", "通知中心", "Cua Driver",
        ]
        let screenSizes = screens.map { $0.frame.size }
        var rects: [CGRect] = []
        for info in rawList {
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == selfPID { continue }
            // 仅吸附普通应用窗口层（layer == 0），剔除 Dock(20) 全屏占位层与 Menubar(24) 等系统层
            if let layer = info[kCGWindowLayer as String] as? Int, layer != 0 { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
            if let onscreen = info[kCGWindowIsOnscreen as String] as? Bool, !onscreen { continue }
            let owner = (info[kCGWindowOwnerName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if ignoredOwners.contains(owner) { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: boundsDict),
                  r.width >= 24, r.height >= 24 else { continue }
            // 剔除覆盖整屏的无标题透明覆盖窗，防止误把整屏当作可吸附窗口
            let title = (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty && screenSizes.contains(where: { r.width >= $0.width - 2 && r.height >= $0.height - 2 }) {
                continue
            }
            rects.append(r)
        }
        return rects
    }
}

private enum FrozenSelectionStage {
    case hovering
    case dragging
    case locked
}

private enum ResizeHandle: Int, CaseIterable {
    case topLeft = 0, top, topRight, right, bottomRight, bottom, bottomLeft, left

    func point(in r: NSRect) -> NSPoint {
        switch self {
        case .topLeft: return NSPoint(x: r.minX, y: r.maxY)
        case .top: return NSPoint(x: r.midX, y: r.maxY)
        case .topRight: return NSPoint(x: r.maxX, y: r.maxY)
        case .right: return NSPoint(x: r.maxX, y: r.midY)
        case .bottomRight: return NSPoint(x: r.maxX, y: r.minY)
        case .bottom: return NSPoint(x: r.midX, y: r.minY)
        case .bottomLeft: return NSPoint(x: r.minX, y: r.minY)
        case .left: return NSPoint(x: r.minX, y: r.midY)
        }
    }

    var cursor: NSCursor {
        switch self {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        default: return .crosshair
        }
    }
}

private final class FrozenBackdropView: NSView {
    private let backdropLayer = CALayer()

    init(frame: NSRect, frozenImage: CGImage, contentsScale: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.isOpaque = true

        backdropLayer.frame = NSRect(origin: .zero, size: frame.size)
        backdropLayer.contents = frozenImage
        backdropLayer.contentsGravity = .resize
        backdropLayer.contentsScale = contentsScale
        backdropLayer.isOpaque = true
        layer?.addSublayer(backdropLayer)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
    }
}

private final class FrozenOverlayDrawView: NSView {
    weak var owner: FrozenCanvasView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        owner?.drawOverlay(in: bounds)
    }
}

private final class FrozenToolbarContainerView: NSVisualEffectView {
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
}

private final class FrozenCanvasView: NSView {
    let frozenImage: CGImage
    private let snapWindowRects: [NSRect]
    private let presetAction: FrozenCaptureAction?
    private let backdropView: FrozenBackdropView
    private let overlayDrawView: FrozenOverlayDrawView

    var onDidStartInteraction: (() -> Void)?
    var onCompleteAction: ((FrozenCaptureAction, NSRect, String?) -> Void)?
    var onCancel: (() -> Void)?

    private var stage: FrozenSelectionStage = .hovering
    private var cursorPoint: NSPoint?
    private var hoveredWindowRect: NSRect?
    private var selectionRect: NSRect = .zero

    private var dragStartPoint: NSPoint?
    private var dragInitialRect: NSRect = .zero
    private var activeHandle: ResizeHandle?
    private var isMovingSelection = false
    private var reselectPreviousRect: NSRect?
    private var lastPickedHex: String?

    private var toolbarContainer: FrozenToolbarContainerView?

    var isSelectionLockedOrDragging: Bool { stage != .hovering }

    init(
        frame: NSRect,
        frozenImage: CGImage,
        contentsScale: CGFloat,
        snapWindowRects: [NSRect],
        presetAction: FrozenCaptureAction?
    ) {
        self.frozenImage = frozenImage
        self.snapWindowRects = snapWindowRects
        self.presetAction = presetAction
        self.backdropView = FrozenBackdropView(
            frame: NSRect(origin: .zero, size: frame.size),
            frozenImage: frozenImage,
            contentsScale: contentsScale
        )
        self.overlayDrawView = FrozenOverlayDrawView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        wantsLayer = true
        layer?.isOpaque = true

        overlayDrawView.owner = self
        addSubview(backdropView)
        addSubview(overlayDrawView)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        backdropView.frame = bounds
        overlayDrawView.frame = bounds
    }

    private func redrawOverlay() {
        overlayDrawView.needsDisplay = true
    }

    func updateHoverCursor(at pt: NSPoint) {
        guard stage == .hovering else { return }
        cursorPoint = pt
        hoveredWindowRect = snapWindowRects.first(where: { $0.contains(pt) })
        redrawOverlay()
    }

    func clearHoverCursorOnly() {
        guard stage == .hovering else { return }
        if cursorPoint != nil || hoveredWindowRect != nil {
            cursorPoint = nil
            hoveredWindowRect = nil
            redrawOverlay()
        }
    }

    func clearSelectionAndCursor() {
        stage = .hovering
        cursorPoint = nil
        hoveredWindowRect = nil
        selectionRect = .zero
        activeHandle = nil
        isMovingSelection = false
        reselectPreviousRect = nil
        teardownToolbar()
        redrawOverlay()
    }

    func triggerConfirmIfLocked() -> Bool {
        guard stage == .locked, selectionRect.width >= 8, selectionRect.height >= 8 else { return false }
        onCompleteAction?(.saveAndCopy, selectionRect, lastPickedHex)
        return true
    }

    func teardownToolbar() {
        toolbarContainer?.removeFromSuperview()
        toolbarContainer = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        if stage == .locked {
            stage = .hovering
            selectionRect = .zero
            reselectPreviousRect = nil
            teardownToolbar()
            let p = convert(event.locationInWindow, from: nil)
            updateHoverCursor(at: p)
        } else {
            onCancel?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if let bar = toolbarContainer, !bar.isHidden, bar.frame.contains(p) {
            return
        }
        cursorPoint = p
        onDidStartInteraction?()

        if stage == .locked {
            if let h = hitHandle(at: p) {
                activeHandle = h
                dragStartPoint = p
                dragInitialRect = selectionRect
                toolbarContainer?.isHidden = true
                redrawOverlay()
                return
            }
            if selectionRect.contains(p) {
                if event.clickCount == 2 {
                    onCompleteAction?(.saveAndCopy, selectionRect, lastPickedHex)
                    return
                }
                isMovingSelection = true
                dragStartPoint = p
                dragInitialRect = selectionRect
                toolbarContainer?.isHidden = true
                NSCursor.closedHand.set()
                redrawOverlay()
                return
            }
            // 点击锁定选区外：暂存原选区，只有真正拖出新框时才替换，防止轻点误吸附全屏/大窗
            reselectPreviousRect = selectionRect
            toolbarContainer?.isHidden = true
            stage = .hovering
            selectionRect = .zero
            hoveredWindowRect = nil
            dragStartPoint = p
            redrawOverlay()
            return
        }

        reselectPreviousRect = nil
        dragStartPoint = p
        hoveredWindowRect = snapWindowRects.first(where: { $0.contains(p) })
        redrawOverlay()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = clampedPoint(convert(event.locationInWindow, from: nil))
        cursorPoint = p

        if stage == .locked {
            if let h = activeHandle, let s = dragStartPoint {
                selectionRect = resizedRect(initial: dragInitialRect, handle: h, deltaX: p.x - s.x, deltaY: p.y - s.y)
                redrawOverlay()
                return
            }
            if isMovingSelection, let s = dragStartPoint {
                let dx = p.x - s.x
                let dy = p.y - s.y
                let nx = min(max(0, dragInitialRect.origin.x + dx), bounds.width - dragInitialRect.width)
                let ny = min(max(0, dragInitialRect.origin.y + dy), bounds.height - dragInitialRect.height)
                selectionRect = NSRect(x: round(nx), y: round(ny), width: dragInitialRect.width, height: dragInitialRect.height)
                redrawOverlay()
                return
            }
            return
        }

        guard let s = dragStartPoint else { return }
        if stage == .hovering {
            if hypot(p.x - s.x, p.y - s.y) >= 5 {
                stage = .dragging
                hoveredWindowRect = nil
            } else {
                return
            }
        }
        if stage == .dragging {
            selectionRect = NSRect(
                x: round(min(s.x, p.x)),
                y: round(min(s.y, p.y)),
                width: round(abs(p.x - s.x)),
                height: round(abs(p.y - s.y))
            )
            redrawOverlay()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = clampedPoint(convert(event.locationInWindow, from: nil))
        cursorPoint = p

        if stage == .locked {
            activeHandle = nil
            isMovingSelection = false
            dragStartPoint = nil
            NSCursor.crosshair.set()
            layoutAndShowToolbar()
            redrawOverlay()
            return
        }

        defer { dragStartPoint = nil }
        if stage == .hovering {
            if let prev = reselectPreviousRect {
                reselectPreviousRect = nil
                selectionRect = prev
                stage = .locked
                layoutAndShowToolbar()
                redrawOverlay()
                return
            }
            if let snap = hoveredWindowRect, snap.width >= 8, snap.height >= 8 {
                if let preset = presetAction {
                    onCompleteAction?(preset, snap, lastPickedHex)
                    return
                }
                selectionRect = snap
                stage = .locked
                hoveredWindowRect = nil
                layoutAndShowToolbar()
                redrawOverlay()
                return
            }
            updateHoverCursor(at: p)
            return
        }

        if stage == .dragging {
            if selectionRect.width >= 8, selectionRect.height >= 8 {
                reselectPreviousRect = nil
                if let preset = presetAction {
                    onCompleteAction?(preset, selectionRect, lastPickedHex)
                    return
                }
                stage = .locked
                layoutAndShowToolbar()
            } else if let prev = reselectPreviousRect {
                reselectPreviousRect = nil
                selectionRect = prev
                stage = .locked
                layoutAndShowToolbar()
            } else {
                stage = .hovering
                selectionRect = .zero
                updateHoverCursor(at: p)
            }
            redrawOverlay()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if stage == .locked {
            if let h = hitHandle(at: p) {
                h.cursor.set()
            } else if selectionRect.contains(p) {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        } else {
            NSCursor.crosshair.set()
            updateHoverCursor(at: p)
        }
    }

    private func clampedPoint(_ p: NSPoint) -> NSPoint {
        NSPoint(x: min(max(0, p.x), bounds.width), y: min(max(0, p.y), bounds.height))
    }

    private func hitHandle(at p: NSPoint) -> ResizeHandle? {
        for h in ResizeHandle.allCases {
            let hp = h.point(in: selectionRect)
            if hypot(p.x - hp.x, p.y - hp.y) <= 10 {
                return h
            }
        }
        return nil
    }

    private func resizedRect(initial r: NSRect, handle: ResizeHandle, deltaX: CGFloat, deltaY: CGFloat) -> NSRect {
        var minX = r.minX
        var maxX = r.maxX
        var minY = r.minY
        var maxY = r.maxY
        let minSize: CGFloat = 8

        switch handle {
        case .topLeft:
            minX = min(max(0, r.minX + deltaX), maxX - minSize)
            maxY = max(min(bounds.height, r.maxY + deltaY), minY + minSize)
        case .top:
            maxY = max(min(bounds.height, r.maxY + deltaY), minY + minSize)
        case .topRight:
            maxX = max(min(bounds.width, r.maxX + deltaX), minX + minSize)
            maxY = max(min(bounds.height, r.maxY + deltaY), minY + minSize)
        case .right:
            maxX = max(min(bounds.width, r.maxX + deltaX), minX + minSize)
        case .bottomRight:
            maxX = max(min(bounds.width, r.maxX + deltaX), minX + minSize)
            minY = min(max(0, r.minY + deltaY), maxY - minSize)
        case .bottom:
            minY = min(max(0, r.minY + deltaY), maxY - minSize)
        case .bottomLeft:
            minX = min(max(0, r.minX + deltaX), maxX - minSize)
            minY = min(max(0, r.minY + deltaY), maxY - minSize)
        case .left:
            minX = min(max(0, r.minX + deltaX), maxX - minSize)
        }
        return NSRect(x: round(minX), y: round(minY), width: round(maxX - minX), height: round(maxY - minY))
    }

    // MARK: - 贴边万能分流工具栏

    private func layoutAndShowToolbar() {
        let bar: FrozenToolbarContainerView
        if let existing = toolbarContainer {
            bar = existing
        } else {
            let v = FrozenToolbarContainerView(frame: .zero)
            v.material = .hudWindow
            v.blendingMode = .withinWindow
            v.state = .active
            v.wantsLayer = true
            v.layer?.cornerRadius = 10
            v.layer?.borderWidth = 0.8
            v.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
            v.layer?.masksToBounds = true

            let stack = NSStackView()
            stack.orientation = .horizontal
            stack.spacing = 4
            stack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
            stack.translatesAutoresizingMaskIntoConstraints = false

            let buttons: [(String, String, Int, Bool)] = [
                ("复制", "doc.on.doc", 1, true),
                ("脱敏", "eye.slash", 2, false),
                ("识字", "text.viewfinder", 3, false),
                ("涂鸦", "pencil.tip.crop.circle", 4, false),
                ("钉屏", "pin", 5, false),
                ("入篮", "tray.and.arrow.down", 6, false),
                ("✕", "xmark", 7, false),
            ]
            for (title, icon, tag, primary) in buttons {
                let btn = NSButton(title: title, target: self, action: #selector(handleToolbarButton(_:)))
                btn.tag = tag
                btn.bezelStyle = .recessed
                btn.isBordered = false
                btn.wantsLayer = true
                btn.layer?.cornerRadius = 6
                btn.layer?.backgroundColor = primary
                    ? NSColor.systemBlue.withAlphaComponent(0.82).cgColor
                    : NSColor.white.withAlphaComponent(0.10).cgColor
                btn.contentTintColor = .white
                btn.font = NSFont.systemFont(ofSize: 12, weight: primary ? .semibold : .medium)
                if tag != 7, let img = NSImage(systemSymbolName: icon, accessibilityDescription: title) {
                    btn.image = img
                    btn.imagePosition = .imageLeading
                }
                btn.translatesAutoresizingMaskIntoConstraints = false
                btn.widthAnchor.constraint(greaterThanOrEqualToConstant: tag == 7 ? 30 : 54).isActive = true
                btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
                stack.addArrangedSubview(btn)
            }
            v.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: v.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: v.trailingAnchor),
                stack.topAnchor.constraint(equalTo: v.topAnchor),
                stack.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            ])
            addSubview(v)
            toolbarContainer = v
            bar = v
        }

        bar.isHidden = false
        let barW: CGFloat = 416
        let barH: CGFloat = 36
        let margin: CGFloat = 8

        var bx = selectionRect.midX - barW / 2
        bx = min(max(margin, bx), bounds.width - barW - margin)

        var by = selectionRect.minY - barH - margin
        if by < margin {
            let above = selectionRect.maxY + margin
            if above + barH <= bounds.height - margin {
                by = above
            } else {
                by = max(margin, selectionRect.minY + margin)
            }
        }
        bar.frame = NSRect(x: round(bx), y: round(by), width: barW, height: barH)
    }

    @objc private func handleToolbarButton(_ sender: NSButton) {
        guard stage == .locked, selectionRect.width >= 8, selectionRect.height >= 8 else {
            onCancel?()
            return
        }
        let action: FrozenCaptureAction?
        switch sender.tag {
        case 1: action = .saveAndCopy
        case 2: action = .redactAndCopy
        case 3: action = .ocr
        case 4: action = .annotate
        case 5: action = .pin
        case 6: action = .addToBasket
        default: action = nil
        }
        if let action {
            onCompleteAction?(action, selectionRect, lastPickedHex)
        } else {
            onCancel?()
        }
    }

    // MARK: - 顶层交互遮罩绘制（底图由独立静态 CALayer 承载，避免拖动时软件重绘全屏）

    private func hoverTipText() -> String {
        switch presetAction {
        case .ocr:
            return "秒识字框选：单击高亮窗口或拖拽选区，松手即离线识字  ·  Esc 取消"
        case .annotate:
            return "口播批注框选：单击高亮窗口或拖拽选区，松手即进入涂鸦批注  ·  Esc 取消"
        case .some:
            return "单击选中高亮窗口 / 拖拽自由框选，松手即执行  ·  Esc 取消"
        case nil:
            return "单击选中高亮窗口 / 拖拽自由框选  ·  按 C 复制色值  ·  Esc 取消"
        }
    }

    func drawOverlay(in bounds: NSRect) {
        let activeCutout: NSRect?
        let isSnapPreview: Bool
        switch stage {
        case .hovering:
            activeCutout = hoveredWindowRect
            isSnapPreview = hoveredWindowRect != nil
        case .dragging, .locked:
            activeCutout = (selectionRect.width >= 2 && selectionRect.height >= 2) ? selectionRect : nil
            isSnapPreview = false
        }

        // 1. 绘制四周半透明暗遮罩（选区内部保持完全透明，直接透出底层静态 CALayer 原图）
        NSColor.black.withAlphaComponent(0.32).setFill()
        if let hole = activeCutout {
            let clipped = hole.intersection(bounds)
            if !clipped.isNull {
                NSRect(x: 0, y: clipped.maxY, width: bounds.width, height: bounds.height - clipped.maxY).fill()
                NSRect(x: 0, y: 0, width: bounds.width, height: clipped.minY).fill()
                NSRect(x: 0, y: clipped.minY, width: clipped.minX, height: clipped.height).fill()
                NSRect(x: clipped.maxX, y: clipped.minY, width: bounds.width - clipped.maxX, height: clipped.height).fill()
            } else {
                bounds.fill()
            }
        } else {
            bounds.fill()
        }

        // 2. 顶部提示条（未锁定时展示）
        if stage == .hovering {
            let tip = hoverTipText() as NSString
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.white]
            let ts = tip.size(withAttributes: attrs)
            let pill = NSRect(x: (bounds.width - ts.width - 28) / 2, y: bounds.height - 54, width: ts.width + 28, height: 30)
            NSColor.black.withAlphaComponent(0.72).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 15, yRadius: 15).fill()
            tip.draw(at: NSPoint(x: pill.minX + 14, y: pill.minY + (pill.height - ts.height) / 2), withAttributes: attrs)
        }

        // 3. 选区边框 + 尺寸角标 + 8 手柄
        if let r = activeCutout {
            let strokeColor = isSnapPreview ? NSColor.systemTeal : NSColor.systemBlue
            let border = NSBezierPath(rect: r.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = isSnapPreview ? 2.5 : 2.0
            strokeColor.withAlphaComponent(0.95).setStroke()
            border.stroke()

            let label = isSnapPreview
                ? "\(Int(r.width)) × \(Int(r.height))  单击选中"
                : "\(Int(r.width)) × \(Int(r.height))"
            let bAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let bs = (label as NSString).size(withAttributes: bAttrs)
            let badgeY = r.maxY + 6 + 22 <= bounds.height ? r.maxY + 6 : max(6, r.maxY - 26)
            let badgeRect = NSRect(x: min(max(6, r.minX), bounds.width - bs.width - 20), y: badgeY, width: bs.width + 14, height: 22)
            NSColor.black.withAlphaComponent(0.76).setFill()
            NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6).fill()
            (label as NSString).draw(at: NSPoint(x: badgeRect.minX + 7, y: badgeRect.minY + 3.5), withAttributes: bAttrs)

            if stage == .locked {
                for h in ResizeHandle.allCases {
                    let pt = h.point(in: r)
                    let dot = NSRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9)
                    let path = NSBezierPath(ovalIn: dot)
                    NSColor.white.setFill()
                    path.fill()
                    NSColor.systemBlue.setStroke()
                    path.lineWidth = 1.6
                    path.stroke()
                }
            }
        }

        // 4. 9×9 放大镜 + 实时 HEX 取色器
        let showLoupe = (stage == .hovering || stage == .dragging || activeHandle != nil)
        if showLoupe, let pt = cursorPoint, bounds.contains(pt) {
            drawLoupe(at: pt)
        }
    }

    // MARK: - 9×9 像素采样与放大镜绘制

    func sampleHexColor(at localPt: NSPoint) -> String? {
        let sx = CGFloat(frozenImage.width) / max(1, bounds.width)
        let sy = CGFloat(frozenImage.height) / max(1, bounds.height)
        let px = min(max(Int(floor(localPt.x * sx)), 0), frozenImage.width - 1)
        let py = min(max(Int(floor((bounds.height - localPt.y) * sy)), 0), frozenImage.height - 1)
        let grid = sampleGrid9x9(centerX: px, centerY: py)
        let centerIdx = (4 * 9 + 4) * 4
        let r = grid[centerIdx]
        let g = grid[centerIdx + 1]
        let b = grid[centerIdx + 2]
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func sampleGrid9x9(centerX: Int, centerY: Int) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 9 * 9 * 4)
        let srcRect = CGRect(x: centerX - 4, y: centerY - 4, width: 9, height: 9)
        let valid = srcRect.intersection(CGRect(x: 0, y: 0, width: frozenImage.width, height: frozenImage.height))
        guard !valid.isNull, let patch = frozenImage.cropping(to: valid),
              let ctx = CGContext(
                data: &buf,
                width: 9,
                height: 9,
                bitsPerComponent: 8,
                bytesPerRow: 9 * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return buf }
        // CGContext 原点在左下角；patch 在 srcRect 中的偏移需要同步对齐
        let dx = valid.minX - srcRect.minX
        let dy = srcRect.maxY - valid.maxY
        ctx.draw(patch, in: CGRect(x: dx, y: dy, width: valid.width, height: valid.height))
        return buf
    }

    private func drawLoupe(at pt: NSPoint) {
        let sx = CGFloat(frozenImage.width) / max(1, bounds.width)
        let sy = CGFloat(frozenImage.height) / max(1, bounds.height)
        let px = min(max(Int(floor(pt.x * sx)), 0), frozenImage.width - 1)
        let py = min(max(Int(floor((bounds.height - pt.y) * sy)), 0), frozenImage.height - 1)

        let grid = sampleGrid9x9(centerX: px, centerY: py)
        let cIdx = (4 * 9 + 4) * 4
        let hex = String(format: "#%02X%02X%02X", grid[cIdx], grid[cIdx + 1], grid[cIdx + 2])
        lastPickedHex = hex

        let cellSize: CGFloat = 12
        let gridSide: CGFloat = cellSize * 9 // 108
        let footerH: CGFloat = 42
        let boxW = gridSide
        let boxH = gridSide + footerH

        var lx = pt.x + 18
        var ly = pt.y - boxH - 18
        if lx + boxW > bounds.width - 8 { lx = pt.x - boxW - 18 }
        if ly < 8 { ly = pt.y + 18 }
        lx = min(max(8, lx), bounds.width - boxW - 8)
        ly = min(max(8, ly), bounds.height - boxH - 8)

        let card = NSRect(x: round(lx), y: round(ly), width: boxW, height: boxH)
        let cardPath = NSBezierPath(roundedRect: card, xRadius: 10, yRadius: 10)
        NSGraphicsContext.saveGraphicsState()
        cardPath.addClip()

        // 1. 9×9 像素网格（顶部区域）
        let gridOriginY = card.minY + footerH
        for row in 0..<9 {
            for col in 0..<9 {
                let idx = (row * 9 + col) * 4
                let r = CGFloat(grid[idx]) / 255.0
                let g = CGFloat(grid[idx + 1]) / 255.0
                let b = CGFloat(grid[idx + 2]) / 255.0
                NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0).setFill()
                // row 0 在顶部，AppKit Y 向上，故从顶向下排列
                let cy = gridOriginY + CGFloat(8 - row) * cellSize
                let cx = card.minX + CGFloat(col) * cellSize
                NSRect(x: cx, y: cy, width: cellSize, height: cellSize).fill()
            }
        }

        // 像素细网格线
        NSColor.black.withAlphaComponent(0.22).setStroke()
        let gridLines = NSBezierPath()
        gridLines.lineWidth = 0.5
        for i in 1..<9 {
            let x = card.minX + CGFloat(i) * cellSize
            gridLines.move(to: NSPoint(x: x, y: gridOriginY))
            gridLines.line(to: NSPoint(x: x, y: card.maxY))
            let y = gridOriginY + CGFloat(i) * cellSize
            gridLines.move(to: NSPoint(x: card.minX, y: y))
            gridLines.line(to: NSPoint(x: card.maxX, y: y))
        }
        gridLines.stroke()

        // 中心像素红框十字
        let centerRect = NSRect(
            x: card.minX + 4 * cellSize,
            y: gridOriginY + 4 * cellSize,
            width: cellSize,
            height: cellSize
        )
        NSColor.systemRed.setStroke()
        let cPath = NSBezierPath(rect: centerRect.insetBy(dx: 0.75, dy: 0.75))
        cPath.lineWidth = 1.6
        cPath.stroke()

        // 2. 底部信息栏（色块 + HEX + 坐标）
        NSColor(calibratedWhite: 0.10, alpha: 0.94).setFill()
        NSRect(x: card.minX, y: card.minY, width: boxW, height: footerH).fill()

        let swatch = NSRect(x: card.minX + 8, y: card.minY + footerH - 19, width: 12, height: 12)
        NSColor(srgbRed: CGFloat(grid[cIdx]) / 255.0, green: CGFloat(grid[cIdx + 1]) / 255.0, blue: CGFloat(grid[cIdx + 2]) / 255.0, alpha: 1.0).setFill()
        NSBezierPath(roundedRect: swatch, xRadius: 3, yRadius: 3).fill()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        NSBezierPath(roundedRect: swatch, xRadius: 3, yRadius: 3).stroke()

        let hexAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        (hex as NSString).draw(at: NSPoint(x: card.minX + 25, y: card.minY + footerH - 20), withAttributes: hexAttrs)

        let sub = "\(px), \(py) · C取色" as NSString
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.72),
        ]
        sub.draw(at: NSPoint(x: card.minX + 8, y: card.minY + 6), withAttributes: subAttrs)

        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.45).setStroke()
        cardPath.lineWidth = 1.2
        cardPath.stroke()
    }
}
