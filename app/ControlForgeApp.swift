import AppKit
import Carbon
import Darwin
import SwiftUI

@main
struct ControlForgeLauncher {
    private static var keptDelegate: AppDelegate?

    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--mcp") {
            exit(cf_run_mcp_stdio())
        }
        if let idx = args.firstIndex(of: "--cli") {
            let cliArgs = Array(args.dropFirst(idx + 1))
            let jsonArgs = (try? JSONEncoder().encode(cliArgs)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let output: String = jsonArgs.withCString { ptr in
                guard let resPtr = cf_run_cli_json(ptr) else { return "{\"ok\":false,\"message\":\"CLI 调用返回为空\"}" }
                defer { cf_string_free(resPtr) }
                return String(cString: resPtr)
            }
            print(output)
            fflush(stdout)
            let ok = (output.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["ok"] as? Bool ?? false
            exit(ok ? 0 : 1)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        keptDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

final class PinStateModel: ObservableObject { @Published var isPinned = false }
private final class ControlFloatingPanel: NSPanel { override var canBecomeKey: Bool { true }; override var canBecomeMain: Bool { false } }

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: ControlFloatingPanel!
    private var store: ControlCenterStore!
    private var hotKeys: HotKeyCenter!
    private let pinModel = PinStateModel()
    private var recordingHUD: RecordingHUDController!
    private var quickBar: QuickCaptureBarController!
    private var quickVideoBar: QuickVideoBarController!
    private let feedbackHUD = FeedbackHUDController()
    private var outsideMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastStatusKey = ""

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = ControlCenterStore()
        hotKeys = HotKeyCenter { [weak self] in self?.handleHotKey($0) }
        recordingHUD = RecordingHUDController(store: store, hotKeys: hotKeys) { [weak self] in self?.openPanel() }
        quickBar = QuickCaptureBarController(store: store)
        quickVideoBar = QuickVideoBarController(store: store)

        store.onStatusBarNeedUpdate = { [weak self] in self?.updateStatusBar(); self?.recordingHUD.syncVisibility() }
        store.onGlobalFeedback = { [weak self] msg, kind in self?.feedbackHUD.show(message: msg, kind: kind) }
        store.onPermissionBlocked = { [weak self] in self?.openPanel() }
        store.onQuickCaptureBar = { [weak self] path in self?.quickVideoBar.hide(); self?.quickBar.show(imagePath: path) }
        store.onQuickCaptureBarUpdate = { [weak self] path, boxes, qrs in
            self?.quickBar.updateAnalysis(for: path, sensitiveBoxes: boxes, qrCodes: qrs)
        }
        store.onQuickVideoBar = { [weak self] path, dur in self?.quickBar.hide(); self?.quickVideoBar.show(videoPath: path, durationSecs: dur) }
        store.onVideoPathRenamed = { [weak self] oldP, newP in self?.quickVideoBar.handlePathRenamed(from: oldP, to: newP) }

        let posKey = "NSStatusItem Preferred Position ControlForgeStatus"
        if UserDefaults.standard.object(forKey: posKey) == nil { UserDefaults.standard.set(160, forKey: posKey) }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "ControlForgeStatus"
        if let btn = statusItem.button {
            btn.target = self; btn.action = #selector(handleStatusClick(_:)); btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let root = ControlPanelView(store: store, hotKeys: hotKeys,
                                    isPinned: Binding(get: { self.pinModel.isPinned }, set: { self.pinModel.isPinned = $0 }),
                                    dismissPanel: { [weak self] in self?.closePanel(force: true) },
                                    quitApp: { NSApp.terminate(nil) })
        let p = ControlFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 392, height: 632), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true; p.level = .popUpMenu
        p.hidesOnDeactivate = false; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.contentViewController = NSHostingController(rootView: root); p.setContentSize(NSSize(width: 392, height: 632))
        panel = p
        updateStatusBar()

        if CommandLine.arguments.contains("--open-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.openPanel() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeMonitors(); hotKeys?.cancelRecording(); recordingHUD?.hide(); quickBar?.hide(); quickVideoBar?.hide(); feedbackHUD.hide(); cf_shutdown()
    }

    private func handleHotKey(_ action: HotKeyAction) {
        let close: () -> Void = { [weak self] in self?.closePanel(force: true) }
        switch action {
        case .togglePanel: panel.isVisible ? closePanel(force: true) : openPanel()
        case .screenshotRegion: store.takeScreenshot(mode: 0, dismissPanel: close)
        case .screenshotFullscreen: store.takeScreenshot(mode: 1, dismissPanel: close)
        case .ocrRegion: store.takeOCRScreenshot(dismissPanel: close)
        case .voiceAnnotateRegion: store.takeVoiceAnnotatedScreenshot(dismissPanel: close)
        case .toggleRecordFullscreen: store.recorder.isRecording ? store.stopRecording() : store.startFullscreenRecording(dismissPanel: close)
        case .toggleRecordRegion: store.recorder.isRecording ? store.stopRecording() : store.startRegionRecording(dismissPanel: close)
        case .emergencyReset: store.emergencyResetRecording()
        }
    }

    private lazy var menuBarCatIcon: NSImage? = {
        if let img = Bundle.main.image(forResource: "MenuBarIcon") {
            let copy = img.copy() as? NSImage ?? img
            copy.size = NSSize(width: 18, height: 18)
            copy.isTemplate = true
            return copy
        }
        let fallback = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "棱影")
        fallback?.isTemplate = true
        return fallback
    }()

    private func updateStatusBar() {
        guard let btn = statusItem?.button else { return }
        let keyHint = hotKeys?.label(for: .togglePanel) ?? "⌥⇧C"
        let key = store.recorder.isRecording ? "rec:\(store.recorder.elapsed_secs):\(store.isRecordingPaused)"
            : (store.transientStatusBarText.map { "b:\($0)" } ?? "idle:\(store.recorder.external_capture_count > 0):\(keyHint)")
        guard key != lastStatusKey else { return }
        lastStatusKey = key

        if store.recorder.isRecording {
            btn.image = nil
            if store.isRecordingPaused {
                btn.attributedTitle = NSAttributedString(string: " ❚❚ \(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))",
                                                         attributes: [.foregroundColor: NSColor.systemOrange, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold)])
                btn.toolTip = "棱影（PrismCap）：录屏已暂停（左键打开，右键继续或停录）"
            } else {
                btn.attributedTitle = NSAttributedString(string: " ● \(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))",
                                                         attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold)])
                btn.toolTip = "棱影（PrismCap）：正在录屏（左键打开，右键暂停或停录）"
            }
            return
        }
        if let badge = store.transientStatusBarText {
            btn.image = menuBarCatIcon
            btn.attributedTitle = NSAttributedString(string: " \(badge)", attributes: [.foregroundColor: NSColor.systemGreen, .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)])
            return
        }
        btn.attributedTitle = NSAttributedString(string: "")
        if store.recorder.external_capture_count > 0 {
            let warn = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "棱影")
            warn?.isTemplate = false
            btn.image = warn
        } else {
            btn.image = menuBarCatIcon
        }
        btn.toolTip = "棱影（PrismCap）· 左键或 \(keyHint) 打开面板，右键快捷操作"
    }

    @objc private func handleStatusClick(_ sender: Any?) {
        if NSApp.currentEvent?.type == .rightMouseUp { showContextMenu() }
        else { panel.isVisible ? closePanel(force: true) : openPanel() }
    }

    private func addMenu(_ m: NSMenu, _ title: String, _ sel: Selector, key: String = "") {
        let it = NSMenuItem(title: title, action: sel, keyEquivalent: key); it.target = self; m.addItem(it)
    }

    private func showContextMenu() {
        closePanel(force: true)
        let m = NSMenu()
        if store.recorder.isRecording {
            if store.isNativeSystemAudioRecording {
                addMenu(m, store.isRecordingPaused ? "继续录屏" : "暂停录屏", #selector(menuTogglePause))
            }
            addMenu(m, "停止并保存录屏", #selector(menuStop))
        } else {
            addMenu(m, "冻结框选截屏（\(hotKeys.label(for: .screenshotRegion)) · 吸附/取色/分流）", #selector(menuFrozenCapture))
            addMenu(m, "极速全屏截屏（\(hotKeys.label(for: .screenshotFullscreen))）", #selector(menuShotFull))
            addMenu(m, "口播涂鸦截屏（\(hotKeys.label(for: .voiceAnnotateRegion))）", #selector(menuVoice))
            addMenu(m, "框选秒识字（\(hotKeys.label(for: .ocrRegion))）", #selector(menuOCR))
            m.addItem(.separator())
            addMenu(m, "开始全屏录屏（\(hotKeys.label(for: .toggleRecordFullscreen))）", #selector(menuRecFull))
            if store.isReplayBufferActive {
                addMenu(m, "回放时光机：捞回过去 20 秒", #selector(menuSaveReplay))
            }
        }
        m.addItem(.separator())
        addMenu(m, "急救复位（\(hotKeys.label(for: .emergencyReset))）", #selector(menuReset))
        m.addItem(.separator())
        addMenu(m, "退出棱影", #selector(menuQuit), key: "q")
        statusItem.menu = m; statusItem.button?.performClick(nil); statusItem.menu = nil
    }

    @objc private func menuTogglePause() { store.togglePauseRecording() }
    @objc private func menuStop() { store.stopRecording() }
    @objc private func menuFrozenCapture() { store.startFrozenCapture(dismissPanel: {}) }
    @objc private func menuShotFull() { store.takeScreenshot(mode: 1, dismissPanel: {}) }
    @objc private func menuVoice() { store.takeVoiceAnnotatedScreenshot(dismissPanel: {}) }
    @objc private func menuOCR() { store.takeOCRScreenshot(dismissPanel: {}) }
    @objc private func menuRecFull() { store.startFullscreenRecording(dismissPanel: {}) }
    @objc private func menuSaveReplay() { store.saveReplaySnapshot() }
    @objc private func menuReset() { store.emergencyResetRecording() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    private func openPanel() {
        store.setPanelVisible(true)
        store.refreshAll()
        let screen = DisplayCoordinateMapper.screenContainingMouse()
        let vis = screen.visibleFrame, sz = panel.frame.size
        var ox = vis.maxX - sz.width - 12, oy = vis.maxY - sz.height - 8
        if let bw = statusItem.button?.window, bw.isVisible, bw.frame.width > 4,
           screen.frame.contains(NSPoint(x: bw.frame.midX, y: bw.frame.midY)),
           bw.frame.midX > screen.frame.midX, bw.frame.maxX <= screen.frame.maxX + 4 {
            ox = min(max(bw.frame.midX - sz.width / 2, vis.minX + 12), vis.maxX - sz.width - 12)
            oy = min(bw.frame.minY - sz.height - 6, vis.maxY - sz.height - 6)
        }
        panel.setFrameOrigin(NSPoint(x: round(ox), y: round(oy)))
        panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        removeMonitors()
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.panel.isVisible, !self.pinModel.isPinned, self.hotKeys.recordingAction == nil else { return }
            let pt = NSEvent.mouseLocation
            if !self.panel.frame.contains(pt) && !(self.statusItem.button?.window?.frame.contains(pt) ?? false) { self.closePanel(force: false) }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53, let self, self.panel.isVisible, self.hotKeys.recordingAction == nil { self.closePanel(force: true); return nil }
            return ev
        }
    }

    private func closePanel(force: Bool) {
        if !force && (pinModel.isPinned || hotKeys.recordingAction != nil) { return }
        hotKeys.cancelRecording(); panel.orderOut(nil); removeMonitors()
        store.setPanelVisible(false)
    }

    private func removeMonitors() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }
}
