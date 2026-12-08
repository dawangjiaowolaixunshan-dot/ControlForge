import AppKit
import Carbon
import SwiftUI

enum HotKeyAction: String, CaseIterable, Identifiable, Codable {
    case togglePanel, screenshotRegion, screenshotFullscreen, ocrRegion, voiceAnnotateRegion
    case toggleRecordFullscreen, toggleRecordRegion, emergencyReset

    var id: String { rawValue }
    var title: String {
        switch self {
        case .togglePanel: return "呼出 / 收起棱影"
        case .screenshotRegion: return "极速选区截屏"
        case .screenshotFullscreen: return "极速全屏截屏"
        case .ocrRegion: return "框选秒识字（离线 OCR）"
        case .voiceAnnotateRegion: return "口播批注截屏"
        case .toggleRecordFullscreen: return "全屏录屏 / 停录"
        case .toggleRecordRegion: return "选区录屏 / 停录"
        case .emergencyReset: return "急救复位录屏"
        }
    }
    var hotKeyNumber: UInt32 {
        switch self {
        case .togglePanel: return 1; case .screenshotRegion: return 2; case .screenshotFullscreen: return 3
        case .toggleRecordFullscreen: return 4; case .toggleRecordRegion: return 5; case .emergencyReset: return 6
        case .ocrRegion: return 7; case .voiceAnnotateRegion: return 8
        }
    }
    var defaultBinding: HotKeyBinding {
        let m = UInt32(optionKey | shiftKey)
        switch self {
        case .togglePanel: return .init(code: UInt32(kVK_ANSI_C), modifiers: m, key: "C")
        case .screenshotRegion: return .init(code: UInt32(kVK_ANSI_4), modifiers: m, key: "4")
        case .screenshotFullscreen: return .init(code: UInt32(kVK_ANSI_3), modifiers: m, key: "3")
        case .ocrRegion: return .init(code: UInt32(kVK_ANSI_O), modifiers: m, key: "O")
        case .voiceAnnotateRegion: return .init(code: UInt32(kVK_ANSI_V), modifiers: m, key: "V")
        case .toggleRecordFullscreen: return .init(code: UInt32(kVK_ANSI_5), modifiers: m, key: "5")
        case .toggleRecordRegion: return .init(code: UInt32(kVK_ANSI_6), modifiers: m, key: "6")
        case .emergencyReset: return .init(code: UInt32(kVK_ANSI_X), modifiers: m, key: "X")
        }
    }
}

struct HotKeyBinding: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let key: String

    var label: String {
        (modifiers & UInt32(controlKey) != 0 ? "⌃" : "") + (modifiers & UInt32(optionKey) != 0 ? "⌥" : "") +
        (modifiers & UInt32(shiftKey) != 0 ? "⇧" : "") + (modifiers & UInt32(cmdKey) != 0 ? "⌘" : "") + key
    }

    static func from(event: NSEvent) -> Self? {
        let f = event.modifierFlags
        let mods = (f.contains(.command) ? UInt32(cmdKey) : 0) | (f.contains(.option) ? UInt32(optionKey) : 0) |
                   (f.contains(.control) ? UInt32(controlKey) : 0) | (f.contains(.shift) ? UInt32(shiftKey) : 0)
        guard (mods & UInt32(cmdKey | optionKey | controlKey)) != 0 else { return nil }
        let table: [Int: String] = [
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
            kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
            kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
            kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
            kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
            kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
            kVK_ANSI_Z: "Z", kVK_Space: "␣", kVK_ANSI_Grave: "`", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
            kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        let code = UInt32(event.keyCode)
        let k = table[Int(code)] ?? event.charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let k, !k.isEmpty, k.count <= 3 else { return nil }
        return HotKeyBinding(code: code, modifiers: mods, key: k)
    }
}

/// 原生 Carbon 多热键管理器
@MainActor
final class HotKeyCenter: ObservableObject {
    @Published private(set) var bindings: [HotKeyAction: HotKeyBinding] = [:]
    @Published private(set) var errors: [HotKeyAction: String] = [:]
    @Published var recordingAction: HotKeyAction?
    @Published var feedbackMessage: String?

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [HotKeyAction: EventHotKeyRef] = [:]
    private var recorderMonitor: Any?
    private let onTrigger: (HotKeyAction) -> Void
    private static let signature: OSType = 0x4346474B
    private static let defaultsKey = "ControlForge.HotKeyBindings.v1"

    init(onTrigger: @escaping (HotKeyAction) -> Void) {
        self.onTrigger = onTrigger
        var loaded = Dictionary(uniqueKeysWithValues: HotKeyAction.allCases.map { ($0, $0.defaultBinding) })
        if let d = UserDefaults.standard.data(forKey: Self.defaultsKey), let dec = try? JSONDecoder().decode([String: HotKeyBinding].self, from: d) {
            for (k, v) in dec { if let a = HotKeyAction(rawValue: k) { loaded[a] = v } }
        }
        bindings = loaded
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        _ = InstallEventHandler(GetApplicationEventTarget(), { _, ev, ud in
            guard let ev, let ud else { return OSStatus(eventNotHandledErr) }
            let c = Unmanaged<HotKeyCenter>.fromOpaque(ud).takeUnretainedValue()
            return MainActor.assumeIsolated { c.handleEvent(ev) }
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef)
        registerAll()
    }

    deinit {
        hotKeyRefs.values.forEach { UnregisterEventHotKey($0) }
        if let h = eventHandlerRef { RemoveEventHandler(h) }
    }

    func label(for a: HotKeyAction) -> String { (bindings[a] ?? a.defaultBinding).label }
    func isActive(_ a: HotKeyAction) -> Bool { hotKeyRefs[a] != nil && errors[a] == nil }

    private func handleEvent(_ ev: EventRef) -> OSStatus {
        var inc = EventHotKeyID()
        let st = GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &inc)
        guard st == noErr, inc.signature == Self.signature, let a = HotKeyAction.allCases.first(where: { $0.hotKeyNumber == inc.id }) else {
            return OSStatus(eventNotHandledErr)
        }
        onTrigger(a); return noErr
    }

    func registerAll() {
        hotKeyRefs.values.forEach { UnregisterEventHotKey($0) }; hotKeyRefs.removeAll()
        for a in HotKeyAction.allCases {
            let b = bindings[a] ?? a.defaultBinding
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(b.code, b.modifiers, EventHotKeyID(signature: Self.signature, id: a.hotKeyNumber), GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &ref)
            if st == noErr, let ref { hotKeyRefs[a] = ref; errors[a] = nil }
            else { errors[a] = st == eventHotKeyExistsErr ? "已被其他软件或系统占用" : "注册失败（代码 \(st)）" }
        }
    }

    func beginRecording(for action: HotKeyAction) {
        cancelRecording(); recordingAction = action
        feedbackMessage = "请按下新组合键（需含 ⌥/⌘/⌃，按 Esc 取消）"
        hotKeyRefs.values.forEach { UnregisterEventHotKey($0) }; hotKeyRefs.removeAll()
        recorderMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self else { return ev }
            if ev.keyCode == 53 { self.cancelRecording(); self.feedbackMessage = "已取消改键"; return nil }
            guard let cand = HotKeyBinding.from(event: ev) else { self.feedbackMessage = "请搭配 ⌥ / ⌘ / ⌃ 与字母或数字组合"; return nil }
            self.applyRecorded(cand, for: action); return nil
        }
    }

    func cancelRecording() {
        if let m = recorderMonitor { NSEvent.removeMonitor(m); recorderMonitor = nil }
        if recordingAction != nil { recordingAction = nil; registerAll() }
    }

    private func applyRecorded(_ cand: HotKeyBinding, for action: HotKeyAction) {
        if let m = recorderMonitor { NSEvent.removeMonitor(m); recorderMonitor = nil }
        recordingAction = nil
        if let conflict = bindings.first(where: { $0.key != action && $0.value == cand })?.key {
            registerAll(); feedbackMessage = "「\(cand.label)」已分配给「\(conflict.title)」"; return
        }
        let old = bindings[action] ?? action.defaultBinding
        bindings[action] = cand; registerAll()
        if isActive(action) {
            if let d = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })) {
                UserDefaults.standard.set(d, forKey: Self.defaultsKey)
            }
            feedbackMessage = "「\(action.title)」已更新为 \(cand.label)"
        } else {
            bindings[action] = old; registerAll()
            feedbackMessage = "「\(cand.label)」已被系统或其他软件占用"
        }
    }

    func resetDefaults() {
        cancelRecording()
        HotKeyAction.allCases.forEach { bindings[$0] = $0.defaultBinding }
        if let d = try? JSONEncoder().encode(Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })) {
            UserDefaults.standard.set(d, forKey: Self.defaultsKey)
        }
        registerAll(); feedbackMessage = "已恢复默认 8 组快捷键"
    }

    func openKeyboardShortcutsSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") { NSWorkspace.shared.open(u) }
    }
}

/// 录屏迷你悬浮停止条（自动贴合选区红框外缘 + 显示停录快捷键）
final class RecordingHUDController {
    private var panel: NSPanel?
    private let store: ControlCenterStore
    private let hotKeys: HotKeyCenter
    private let onOpenMainPanel: () -> Void

    init(store: ControlCenterStore, hotKeys: HotKeyCenter, onOpenMainPanel: @escaping () -> Void) {
        self.store = store; self.hotKeys = hotKeys; self.onOpenMainPanel = onOpenMainPanel
    }

    func syncVisibility() {
        if store.recorder.isRecording || store.recorder.isStopping { showIfNeeded() } else { hide() }
    }

    private func showIfNeeded() {
        if let p = panel {
            resizeToFit(p, recenter: true)
            if !p.isVisible { position(p); p.orderFrontRegardless() }
            return
        }
        let size = NSSize(width: 298, height: 36)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true; p.level = .statusBar
        p.isMovableByWindowBackground = true; p.hidesOnDeactivate = false; p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentViewController = NSHostingController(rootView: RecordingHUDView(
            store: store,
            hotKeys: hotKeys,
            onTogglePause: { [weak self] in self?.store.togglePauseRecording() },
            onStop: { [weak self] in self?.store.stopRecording() },
            onOpenPanel: onOpenMainPanel
        ))
        resizeToFit(p, recenter: false)
        position(p); p.orderFrontRegardless(); panel = p
    }

    private func resizeToFit(_ p: NSPanel, recenter: Bool) {
        guard let v = p.contentViewController?.view else { return }
        v.layoutSubtreeIfNeeded()
        let fit = v.fittingSize
        let targetW = max(250, ceil(fit.width))
        let targetH = max(36, ceil(fit.height))
        let old = p.frame
        if abs(old.width - targetW) <= 1 && abs(old.height - targetH) <= 1 { return }
        p.setContentSize(NSSize(width: targetW, height: targetH))
        if recenter {
            let vis = (p.screen ?? DisplayCoordinateMapper.screenContainingMouse()).visibleFrame
            let nx = min(max(round(old.midX - targetW / 2), vis.minX + 10), vis.maxX - targetW - 10)
            p.setFrameOrigin(NSPoint(x: nx, y: old.origin.y))
        }
    }

    private func position(_ p: NSPanel) {
        guard let primary = NSScreen.screens.first else { return }
        let mouseScreen = DisplayCoordinateMapper.screenContainingMouse()
        let (pw, ph) = (p.frame.width, p.frame.height)
        if let r = store.recorder.region {
            let bottomY = primary.frame.height - CGFloat(r.y) - CGFloat(r.height)
            let topY = primary.frame.height - CGFloat(r.y)
            let regionRect = NSRect(x: CGFloat(r.x), y: bottomY, width: CGFloat(r.width), height: CGFloat(r.height))
            let vis = (NSScreen.screens.first(where: { $0.frame.intersects(regionRect) }) ?? mouseScreen).visibleFrame
            let cx = min(max(CGFloat(r.x) + CGFloat(r.width) / 2 - pw / 2, vis.minX + 10), vis.maxX - pw - 10)
            if bottomY - ph - 12 >= vis.minY + 6 { p.setFrameOrigin(NSPoint(x: round(cx), y: round(bottomY - ph - 12))); return }
            if topY + 12 + ph <= vis.maxY - 6 { p.setFrameOrigin(NSPoint(x: round(cx), y: round(topY + 12))); return }
            p.setFrameOrigin(NSPoint(x: round(vis.maxX - pw - 14), y: round(vis.maxY - ph - 8)))
            return
        }
        let vis = mouseScreen.visibleFrame
        p.setFrameOrigin(NSPoint(x: round(vis.maxX - pw - 14), y: round(vis.maxY - ph - 8)))
    }

    func hide() { panel?.orderOut(nil); panel = nil }
}

private struct RecordingHUDView: View {
    @ObservedObject var store: ControlCenterStore
    @ObservedObject var hotKeys: HotKeyCenter
    let onTogglePause: () -> Void
    let onStop: () -> Void
    let onOpenPanel: () -> Void

    private var stopKey: String {
        hotKeys.label(for: (store.recorder.mode.contains("region") || store.recorder.region != nil) ? .toggleRecordRegion : .toggleRecordFullscreen)
    }
    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(store.isRecordingPaused ? Color.yellow : Color.red).frame(width: 8, height: 8)
            if store.isRecordingPaused {
                Text("已暂停").font(.system(size: 10.5, weight: .semibold)).foregroundColor(.yellow).fixedSize()
            }
            Text(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))
                .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundColor(.white)
                .fixedSize()
            Divider().frame(height: 14).background(Color.white.opacity(0.25))
            if store.isNativeSystemAudioRecording && !store.recorder.isStopping {
                Button(action: onTogglePause) {
                    HStack(spacing: 3) {
                        Image(systemName: store.isRecordingPaused ? "play.fill" : "pause.fill").font(.system(size: 9))
                        Text(store.isRecordingPaused ? "继续" : "暂停").font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(store.isRecordingPaused ? Color.green : Color.orange)
                    .clipShape(Capsule())
                }.buttonStyle(.plain).disabled(store.isRecordingTransition)
            }
            Button(action: onStop) {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill").font(.system(size: 9))
                    Text(store.recorder.isStopping ? "收尾中…" : "停止").font(.system(size: 11.5, weight: .semibold))
                    if !store.recorder.isStopping {
                        Text(stopKey).font(.system(size: 10, weight: .medium).monospacedDigit()).padding(.horizontal, 4).padding(.vertical, 1).background(Color.white.opacity(0.22)).clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }.foregroundColor(.white).padding(.horizontal, 9).padding(.vertical, 4).background(Color.red).clipShape(Capsule())
            }.buttonStyle(.plain).disabled(store.recorder.isStopping)
            Button(action: onOpenPanel) { Image(systemName: "slider.horizontal.3").font(.system(size: 11)).foregroundColor(.white.opacity(0.8)) }.buttonStyle(.plain)
        }
        .fixedSize()
        .padding(.horizontal, 11).padding(.vertical, 6).background(Color.black.opacity(0.86))
        .overlay(Capsule().stroke((store.isRecordingPaused ? Color.yellow : Color.red).opacity(0.62), lineWidth: 1))
        .clipShape(Capsule())
    }
}

/// 全局轻量提示浮窗
final class FeedbackHUDController {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(message: String, kind: ToastKind) {
        hideWork?.cancel()
        let host = NSHostingController(rootView: FeedbackHUDView(message: message, kind: kind))
        host.view.layoutSubtreeIfNeeded()
        let f = host.view.fittingSize
        let size = NSSize(width: min(max(f.width, 160), 380), height: max(f.height, 36))
        let p = panel ?? {
            let np = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            np.isOpaque = false; np.backgroundColor = .clear; np.hasShadow = true; np.level = .statusBar
            np.ignoresMouseEvents = true; np.hidesOnDeactivate = false; np.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            self.panel = np; return np
        }()
        p.contentViewController = host; p.setContentSize(size)
        let vis = DisplayCoordinateMapper.screenContainingMouse().visibleFrame
        p.setFrameOrigin(NSPoint(x: round(vis.maxX - size.width - 14), y: round(vis.maxY - size.height - 50)))
        p.orderFrontRegardless()
        let w = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (kind == .error || kind == .warning ? 4.2 : 2.2), execute: w)
    }
    func hide() { hideWork?.cancel(); panel?.orderOut(nil); panel = nil }
}

private struct FeedbackHUDView: View {
    let message: String; let kind: ToastKind
    private var dot: Color { switch kind { case .info: return .blue; case .success: return .green; case .warning: return .orange; case .error: return .red } }
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(dot).frame(width: 8, height: 8)
            Text(message).font(.system(size: 12, weight: .semibold)).foregroundColor(.white).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 13).padding(.vertical, 8).background(Color.black.opacity(0.86))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(dot.opacity(0.55), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 截屏后 3 秒快捷轻浮条：不抢焦点，一键涂鸦/钉屏/秒识字/脱敏/扫码/进素材篮/定位/撤回删图，支持缩略图直拖，悬停自动暂停倒计时
@MainActor
private final class QuickCaptureBarModel: ObservableObject {
    @Published var imagePath: String = ""
    @Published var thumb: NSImage?
    @Published var sensitiveBoxes: [SensitiveBox] = []
    @Published var qrCodes: [DetectedQRCode] = []
}

@MainActor
final class QuickCaptureBarController {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var isHovered = false
    private let store: ControlCenterStore
    private let model = QuickCaptureBarModel()
    private var currentImagePath: String?
    private var currentSensitiveBoxes: [SensitiveBox] = []
    private var currentQRCodes: [DetectedQRCode] = []

    init(store: ControlCenterStore) { self.store = store }

    private func desiredSize() -> NSSize {
        let extraW: CGFloat = (currentSensitiveBoxes.isEmpty ? 0 : 52) + (currentQRCodes.isEmpty ? 0 : 48)
        return NSSize(width: 392 + extraW, height: 64)
    }

    func show(imagePath: String) {
        hideWork?.cancel(); isHovered = false
        currentImagePath = imagePath
        currentSensitiveBoxes = []
        currentQRCodes = []
        model.imagePath = imagePath
        model.thumb = NSImage(contentsOfFile: imagePath)
        model.sensitiveBoxes = []
        model.qrCodes = []

        let size = desiredSize()
        let p = panel ?? {
            let view = QuickCaptureBarView(
                model: model,
                resolvePath: { [weak self] raw in self?.store.resolveCurrentPath(raw) ?? raw },
                onHover: { [weak self] h in self?.handleHover(h) },
                onAnnotate: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.hide(); self?.store.annotateExistingImage(path: path, dismissPanel: {})
                },
                onPin: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.hide(); self?.store.pinImage(path: path)
                },
                onOCR: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.hide(); self?.store.ocrExistingImage(path: path)
                },
                onRedact: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.hide(); self?.store.redactAndCopyImage(path: path)
                },
                onQR: { [weak self] in
                    guard let qr = self?.currentQRCodes.first else { return }
                    if !qr.isPaymentLike { self?.hide() }
                    self?.store.handleQRCodeAction(qr)
                },
                onBasket: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.store.addBasketItem(path: path, kind: "screenshot", note: "", durationSecs: nil)
                    self?.store.showToast("已加入 AI Agent 素材篮 ✓", kind: .success, hud: true)
                    self?.hide()
                },
                onReveal: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.hide(); self?.store.revealFile(path: path)
                },
                onDelete: { [weak self] in
                    guard let path = self?.currentImagePath else { return }
                    self?.hide(); self?.store.deleteHistoryItem(path: path, deleteFile: true)
                },
                onClose: { [weak self] in self?.hide() }
            )
            let np = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            np.isOpaque = false; np.backgroundColor = .clear; np.hasShadow = true; np.level = .statusBar
            np.hidesOnDeactivate = false; np.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            np.contentViewController = NSHostingController(rootView: view)
            self.panel = np; return np
        }()
        p.setContentSize(size)
        let vis = DisplayCoordinateMapper.screenContainingMouse().visibleFrame
        p.setFrameOrigin(NSPoint(x: round(vis.maxX - size.width - 16), y: round(vis.minY + 18)))
        p.orderFrontRegardless()
        scheduleAutoHide(4.5)
    }

    func updateAnalysis(for imagePath: String, sensitiveBoxes: [SensitiveBox], qrCodes: [DetectedQRCode]) {
        guard let p = panel, p.isVisible, let cur = currentImagePath else { return }
        let resolvedCur = store.resolveCurrentPath(cur)
        let resolvedNew = store.resolveCurrentPath(imagePath)
        guard resolvedCur == resolvedNew || cur == imagePath else { return }

        currentImagePath = imagePath
        currentSensitiveBoxes = sensitiveBoxes
        currentQRCodes = qrCodes
        model.imagePath = imagePath
        if model.thumb == nil { model.thumb = NSImage(contentsOfFile: resolvedNew) }
        model.sensitiveBoxes = sensitiveBoxes
        model.qrCodes = qrCodes

        let newSize = desiredSize()
        if abs(p.frame.width - newSize.width) > 1 {
            let rightEdge = p.frame.maxX
            let y = p.frame.origin.y
            p.setContentSize(newSize)
            p.setFrameOrigin(NSPoint(x: round(rightEdge - newSize.width), y: round(y)))
        }
    }

    private func handleHover(_ hovering: Bool) {
        isHovered = hovering
        if hovering { hideWork?.cancel() } else { scheduleAutoHide(2.2) }
    }
    private func scheduleAutoHide(_ delay: TimeInterval) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in if self?.isHovered == false { self?.hide() } }
        hideWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
    func hide() { hideWork?.cancel(); panel?.orderOut(nil) }
}

private struct QuickCaptureBarView: View {
    @ObservedObject var model: QuickCaptureBarModel
    let resolvePath: (String) -> String
    let onHover: (Bool) -> Void
    let onAnnotate, onPin, onOCR, onRedact, onQR, onBasket, onReveal, onDelete, onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let thumb = model.thumb {
                Image(nsImage: thumb).resizable().scaledToFill().frame(width: 52, height: 42).clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.25), lineWidth: 1))
                    .onDrag {
                        let url = URL(fileURLWithPath: resolvePath(model.imagePath))
                        return NSItemProvider(contentsOf: url) ?? NSItemProvider(object: url as NSURL)
                    }
                    .help("按住缩略图可直接拖拽到微信、飞书或 AI 对话框")
            }
            HStack(spacing: 4) {
                quickBtn("涂鸦", "pencil.and.outline", .pink, onAnnotate)
                quickBtn("钉屏", "pin.fill", .orange, onPin)
                quickBtn("识字", "text.viewfinder", .blue, onOCR)
                if !model.sensitiveBoxes.isEmpty {
                    quickBtn("脱敏(\(model.sensitiveBoxes.count))", "shield.lefthalf.filled", .orange, highlight: true, width: 48, onRedact)
                }
                if let qr = model.qrCodes.first {
                    quickBtn("扫码", "qrcode.viewfinder", .cyan, highlight: qr.isPaymentLike, width: 44, onQR)
                }
                quickBtn("入篮", "tray.and.arrow.down.fill", .purple, onBasket)
                quickBtn("定位", "folder", .gray, onReveal)
                quickBtn("删除", "trash", .red, onDelete)
            }
            Button(action: onClose) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundColor(.white.opacity(0.55)) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.black.opacity(0.86))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover(perform: onHover)
    }

    private func quickBtn(_ title: String, _ icon: String, _ tint: Color, highlight: Bool = false, width: CGFloat = 44, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 12.5, weight: .semibold)).foregroundColor(tint)
                Text(title).font(.system(size: 9.5, weight: highlight ? .semibold : .medium)).foregroundColor(.white.opacity(0.95)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: width, height: 42)
            .background(highlight ? tint.opacity(0.24) : Color.white.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(highlight ? tint.opacity(0.65) : Color.clear, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }
}

/// 录屏完成后右下角悬浮轻浮条：不抢焦点，支持封面直拖、极速视频工坊、一键复制文件、转 GIF 与快剪，悬停暂停倒计时
@MainActor
private final class QuickVideoBarModel: ObservableObject {
    @Published var videoPath: String = ""
    @Published var thumb: NSImage?
    @Published var durationSecs: UInt64 = 0
}

@MainActor
final class QuickVideoBarController {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var isHovered = false
    private let store: ControlCenterStore
    private let model = QuickVideoBarModel()
    private var currentVideoPath: String?
    private var currentDurationSecs: UInt64 = 0
    private var thumbToken: UInt64 = 0

    init(store: ControlCenterStore) { self.store = store }

    func show(videoPath: String, durationSecs: UInt64) {
        hideWork?.cancel(); isHovered = false
        let resolved = store.resolveCurrentPath(videoPath)
        currentVideoPath = resolved
        currentDurationSecs = durationSecs
        model.videoPath = resolved
        model.durationSecs = durationSecs
        model.thumb = nil
        loadThumbnailAsync(for: resolved)

        let p = panel ?? {
            let view = QuickVideoBarView(
                model: model,
                resolvePath: { [weak self] raw in self?.store.resolveCurrentPath(raw) ?? raw },
                onHover: { [weak self] h in self?.handleHover(h) },
                onEdit: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.hide(); self.store.openVideoStudio(path: path)
                },
                onCopy: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.store.copyFileToPasteboard(path: path)
                },
                onGIF: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.hide(); self.store.exportQuickGIF(path: path)
                },
                onTrim: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.hide(); self.store.quickTrimVideo(path: path, trimHeadSecs: 1, trimTailSecs: 1)
                },
                onBasket: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.store.addBasketItem(path: path, kind: "recording", note: "", durationSecs: self.currentDurationSecs)
                    self.store.showToast("已加入 AI Agent 素材篮 ✓", kind: .success, hud: true)
                    self.hide()
                },
                onReveal: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.hide(); self.store.revealFile(path: path)
                },
                onDelete: { [weak self] in
                    guard let self, let raw = self.currentVideoPath else { return }
                    let path = self.store.resolveCurrentPath(raw)
                    self.hide(); self.store.deleteHistoryItem(path: path, deleteFile: true)
                },
                onClose: { [weak self] in self?.hide() }
            )
            let np = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 446, height: 64), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            np.isOpaque = false; np.backgroundColor = .clear; np.hasShadow = true; np.level = .statusBar
            np.hidesOnDeactivate = false; np.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            np.contentViewController = NSHostingController(rootView: view)
            self.panel = np; return np
        }()

        p.contentViewController?.view.layoutSubtreeIfNeeded()
        let fit = p.contentViewController?.view.fittingSize ?? NSSize(width: 446, height: 64)
        let size = NSSize(width: max(436, ceil(fit.width)), height: max(64, ceil(fit.height)))
        p.setContentSize(size)
        let vis = DisplayCoordinateMapper.screenContainingMouse().visibleFrame
        p.setFrameOrigin(NSPoint(x: round(vis.maxX - size.width - 16), y: round(vis.minY + 18)))
        p.orderFrontRegardless()
        scheduleAutoHide(6.0)
    }

    func handlePathRenamed(from oldPath: String, to newPath: String) {
        guard let cur = currentVideoPath else { return }
        let resolvedCur = store.resolveCurrentPath(cur)
        guard cur == oldPath || resolvedCur == oldPath || resolvedCur == newPath || cur == newPath else { return }
        currentVideoPath = newPath
        model.videoPath = newPath
        if model.thumb == nil {
            loadThumbnailAsync(for: newPath)
        }
    }

    private func loadThumbnailAsync(for path: String) {
        thumbToken &+= 1
        let token = thumbToken
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = VideoStudioExporter.generateCoverThumbnail(for: path)
            DispatchQueue.main.async {
                guard let self, self.thumbToken == token else { return }
                self.model.thumb = img
            }
        }
    }

    private func handleHover(_ hovering: Bool) {
        isHovered = hovering
        if hovering { hideWork?.cancel() } else { scheduleAutoHide(2.5) }
    }

    private func scheduleAutoHide(_ delay: TimeInterval) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in if self?.isHovered == false { self?.hide() } }
        hideWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    func hide() { hideWork?.cancel(); panel?.orderOut(nil) }
}

private struct QuickVideoBarView: View {
    @ObservedObject var model: QuickVideoBarModel
    let resolvePath: (String) -> String
    let onHover: (Bool) -> Void
    let onEdit, onCopy, onGIF, onTrim, onBasket, onReveal, onDelete, onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let thumb = model.thumb {
                        Image(nsImage: thumb).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Color(white: 0.14)
                            Image(systemName: "video.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white.opacity(0.65))
                        }
                    }
                }
                .frame(width: 60, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 7))

                Text(ControlCenterStore.formatDuration(model.durationSecs))
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.75))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(3)
            }
            .frame(width: 60, height: 44)
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.25), lineWidth: 1))
            .onDrag {
                let url = URL(fileURLWithPath: resolvePath(model.videoPath))
                return NSItemProvider(contentsOf: url) ?? NSItemProvider(object: url as NSURL)
            }
            .help("按住封面可直接拖拽到微信、飞书、剪映或 AI 对话框")

            HStack(spacing: 4) {
                quickBtn("编辑", "wand.and.stars", .pink, onEdit)
                quickBtn("复制", "doc.on.doc", .blue, onCopy)
                quickBtn("转GIF", "sparkles.tv", .cyan, onGIF)
                quickBtn("去头尾", "scissors", .orange, onTrim)
                quickBtn("入篮", "tray.and.arrow.down.fill", .purple, onBasket)
                quickBtn("定位", "folder", .gray, onReveal)
                quickBtn("删除", "trash", .red, onDelete)
            }
            Button(action: onClose) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundColor(.white.opacity(0.55)) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.black.opacity(0.86))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.18), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover(perform: onHover)
    }

    private func quickBtn(_ title: String, _ icon: String, _ tint: Color, width: CGFloat = 44, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 12.5, weight: .semibold)).foregroundColor(tint)
                Text(title).font(.system(size: 9.5, weight: .medium)).foregroundColor(.white.opacity(0.95)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: width, height: 42)
            .background(Color.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
    }
}
