import AppKit
import Carbon
import SwiftUI

@main
struct ControlForgeLauncher {
    // 强引用保活，彻底防止 -O 优化编译下 NSApplication.delegate 弱引用导致 AppDelegate 与热键被提前释放
    private static var keptDelegate: AppDelegate?

    @MainActor
    static func main() {
        if let idx = CommandLine.arguments.firstIndex(of: "--render-showcase"),
           idx + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[idx + 1]
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            do {
                try ShowcaseRenderer.renderAll(to: outDir)
                print("SHOWCASE_OK: \(outDir)")
                exit(0)
            } catch {
                fputs("SHOWCASE_ERR: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        keptDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

final class PinStateModel: ObservableObject {
    @Published var isPinned = false
}

private final class ControlFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: ControlFloatingPanel!
    private var store: ControlCenterStore!
    private var hotKeys: HotKeyCenter!
    private let pinModel = PinStateModel()
    private var recordingHUD: RecordingHUDController!
    private let feedbackHUD = FeedbackHUDController()
    private var outsideClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastStatusBarKey: String = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = ControlCenterStore()
        hotKeys = HotKeyCenter { [weak self] action in
            self?.handleHotKeyAction(action)
        }
        recordingHUD = RecordingHUDController(store: store, hotKeys: hotKeys) { [weak self] in
            self?.openPanel()
        }
        store.onStatusBarNeedUpdate = { [weak self] in
            self?.updateStatusBarAppearance()
            self?.recordingHUD.syncVisibility()
        }
        store.onGlobalFeedback = { [weak self] text, kind in
            self?.feedbackHUD.show(message: text, kind: kind)
        }
        store.onPermissionBlocked = { [weak self] in
            self?.openPanel()
        }

        // 优先尝试靠右侧排位，尽量避开 MacBook 刘海遮挡
        let posKey = "NSStatusItem Preferred Position ControlForgeStatus"
        if UserDefaults.standard.object(forKey: posKey) == nil {
            UserDefaults.standard.set(160, forKey: posKey)
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "ControlForgeStatus"
        statusItem.isVisible = true
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        setupFloatingPanel()
        updateStatusBarAppearance()

        if CommandLine.arguments.contains("--open-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.openPanel()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeMonitors()
        hotKeys?.cancelRecording()
        recordingHUD?.hide()
        feedbackHUD.hide()
        cf_shutdown()
    }

    private func handleHotKeyAction(_ action: HotKeyAction) {
        switch action {
        case .togglePanel:
            togglePanel()
        case .screenshotRegion:
            store.takeScreenshot(mode: 0) { [weak self] in self?.closePanel(force: true) }
        case .screenshotFullscreen:
            store.takeScreenshot(mode: 1) { [weak self] in self?.closePanel(force: true) }
        case .ocrRegion:
            store.takeOCRScreenshot { [weak self] in self?.closePanel(force: true) }
        case .voiceAnnotateRegion:
            store.takeVoiceAnnotatedScreenshot { [weak self] in self?.closePanel(force: true) }
        case .toggleRecordFullscreen:
            if store.recorder.isRecording {
                store.stopRecording()
            } else {
                store.startFullscreenRecording { [weak self] in self?.closePanel(force: true) }
            }
        case .toggleRecordRegion:
            if store.recorder.isRecording {
                store.stopRecording()
            } else {
                store.startRegionRecording { [weak self] in self?.closePanel(force: true) }
            }
        case .emergencyReset:
            store.emergencyResetRecording()
        }
    }

    private func setupFloatingPanel() {
        let rootView = ControlPanelView(
            store: store,
            hotKeys: hotKeys,
            isPinned: Binding(
                get: { self.pinModel.isPinned },
                set: { self.pinModel.isPinned = $0 }
            ),
            dismissPanel: { [weak self] in self?.closePanel(force: true) },
            quitApp: { NSApp.terminate(nil) }
        )
        let host = NSHostingController(rootView: rootView)
        let p = ControlFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 376, height: 600),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentViewController = host
        p.setContentSize(NSSize(width: 376, height: 600))
        self.panel = p
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem?.button else { return }
        let toggleHint = hotKeys?.label(for: .togglePanel) ?? "⌥⇧C"

        let renderKey: String
        if store.recorder.isRecording {
            renderKey = "rec:\(store.recorder.elapsed_secs)"
        } else if let badge = store.transientStatusBarText {
            renderKey = "badge:\(badge)"
        } else {
            renderKey = "idle:\(store.recorder.external_capture_count > 0):\(toggleHint)"
        }
        guard renderKey != lastStatusBarKey else { return }
        lastStatusBarKey = renderKey

        if store.recorder.isRecording {
            let text = " ● \(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))"
            let attr = NSMutableAttributedString(string: text)
            attr.addAttributes([
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold)
            ], range: NSRange(location: 0, length: attr.length))
            button.image = nil
            button.attributedTitle = attr
            button.toolTip = "控台：正在录屏（左键打开停止，右键快捷停止，快捷键 \(toggleHint)）"
            return
        }

        if let badge = store.transientStatusBarText {
            let attr = NSAttributedString(
                string: " \(badge)",
                attributes: [
                    .foregroundColor: NSColor.systemGreen,
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)
                ]
            )
            button.image = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "控台")
            button.attributedTitle = attr
            return
        }

        button.attributedTitle = NSAttributedString(string: "")
        let symbol = store.recorder.external_capture_count > 0
            ? "exclamationmark.triangle.fill"
            : "slider.horizontal.3"
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "控台")
        img?.isTemplate = store.recorder.external_capture_count == 0
        button.image = img
        button.toolTip = "控台（ControlForge）· 左键或 \(toggleHint) 打开面板，右键快捷操作"
    }

    @objc private func handleStatusBarClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            togglePanel()
            return
        }
        if event.type == .rightMouseUp {
            showQuickContextMenu()
        } else {
            togglePanel()
        }
    }

    private func showQuickContextMenu() {
        closePanel(force: true)
        let menu = NSMenu()
        if store.recorder.isRecording {
            let stopItem = NSMenuItem(title: "停止并保存录屏", action: #selector(menuStopRecording), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
        } else {
            let shotRegion = NSMenuItem(title: "极速选区截屏（\(hotKeys.label(for: .screenshotRegion))）", action: #selector(menuShotRegion), keyEquivalent: "")
            shotRegion.target = self
            menu.addItem(shotRegion)

            let shotFull = NSMenuItem(title: "极速全屏截屏（\(hotKeys.label(for: .screenshotFullscreen))）", action: #selector(menuShotFull), keyEquivalent: "")
            shotFull.target = self
            menu.addItem(shotFull)

            let voiceShot = NSMenuItem(title: "口播批注截屏（\(hotKeys.label(for: .voiceAnnotateRegion))）", action: #selector(menuVoiceAnnotate), keyEquivalent: "")
            voiceShot.target = self
            menu.addItem(voiceShot)

            let ocrShot = NSMenuItem(title: "框选秒识字（\(hotKeys.label(for: .ocrRegion))）", action: #selector(menuOCR), keyEquivalent: "")
            ocrShot.target = self
            menu.addItem(ocrShot)

            menu.addItem(.separator())

            let recFull = NSMenuItem(title: "开始全屏录屏（\(hotKeys.label(for: .toggleRecordFullscreen))）", action: #selector(menuRecFull), keyEquivalent: "")
            recFull.target = self
            menu.addItem(recFull)
        }

        menu.addItem(.separator())
        let resetItem = NSMenuItem(title: "急救复位（\(hotKeys.label(for: .emergencyReset))）", action: #selector(menuEmergencyReset), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出控台", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuStopRecording() { store.stopRecording() }
    @objc private func menuShotRegion() { store.takeScreenshot(mode: 0, dismissPanel: {}) }
    @objc private func menuShotFull() { store.takeScreenshot(mode: 1, dismissPanel: {}) }
    @objc private func menuVoiceAnnotate() { store.takeVoiceAnnotatedScreenshot(dismissPanel: {}) }
    @objc private func menuOCR() { store.takeOCRScreenshot(dismissPanel: {}) }
    @objc private func menuRecFull() { store.startFullscreenRecording(dismissPanel: {}) }
    @objc private func menuEmergencyReset() { store.emergencyResetRecording() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    private func togglePanel() {
        if panel.isVisible {
            closePanel(force: true)
        } else {
            openPanel()
        }
    }

    private func openPanel() {
        store.refreshAll()
        positionPanelSmartly()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        installMonitors()
    }

    /// 专治刘海屏：图标可见且位于屏幕右半侧时贴图标正下方；若被刘海藏住则稳稳停靠在主屏右上角顶栏正下方，永不飘左上角。
    private func positionPanelSmartly() {
        let screen = NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
        let visible = screen.visibleFrame
        let panelSize = panel.frame.size

        var originX = visible.maxX - panelSize.width - 12
        var originY = visible.maxY - panelSize.height - 8

        if let btnWin = statusItem.button?.window, btnWin.isVisible {
            let btnFrame = btnWin.frame
            if btnFrame.width > 4 && btnFrame.midX > screen.frame.midX && btnFrame.maxX <= screen.frame.maxX + 4 {
                let desiredX = btnFrame.midX - panelSize.width / 2
                originX = min(max(desiredX, visible.minX + 12), visible.maxX - panelSize.width - 12)
                originY = min(btnFrame.minY - panelSize.height - 6, visible.maxY - panelSize.height - 6)
            }
        }

        panel.setFrameOrigin(NSPoint(x: round(originX), y: round(originY)))
    }

    private func closePanel(force: Bool = false) {
        if !force && (pinModel.isPinned || hotKeys.recordingAction != nil) {
            return
        }
        hotKeys.cancelRecording()
        panel.orderOut(nil)
        removeMonitors()
    }

    private func installMonitors() {
        removeMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.panel.isVisible, !self.pinModel.isPinned, self.hotKeys.recordingAction == nil else { return }
            let mouse = NSEvent.mouseLocation
            if self.panel.frame.contains(mouse) { return }
            if let btnFrame = self.statusItem.button?.window?.frame, btnFrame.contains(mouse) { return }
            self.closePanel(force: false)
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self, self.panel.isVisible, self.hotKeys.recordingAction == nil {
                self.closePanel(force: true)
                return nil
            }
            return event
        }
    }

    private func removeMonitors() {
        if let m = outsideClickMonitor {
            NSEvent.removeMonitor(m)
            outsideClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }
}
