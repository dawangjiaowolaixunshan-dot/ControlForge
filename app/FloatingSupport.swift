import AppKit
import Carbon
import SwiftUI

enum HotKeyAction: String, CaseIterable, Identifiable, Codable {
    case togglePanel
    case screenshotRegion
    case screenshotFullscreen
    case ocrRegion
    case voiceAnnotateRegion
    case toggleRecordFullscreen
    case toggleRecordRegion
    case emergencyReset

    var id: String { rawValue }

    var title: String {
        switch self {
        case .togglePanel: return "呼出 / 收起控台"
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
        case .togglePanel: return 1
        case .screenshotRegion: return 2
        case .screenshotFullscreen: return 3
        case .toggleRecordFullscreen: return 4
        case .toggleRecordRegion: return 5
        case .emergencyReset: return 6
        case .ocrRegion: return 7
        case .voiceAnnotateRegion: return 8
        }
    }

    var defaultBinding: HotKeyBinding {
        let optShift = UInt32(optionKey | shiftKey)
        switch self {
        case .togglePanel:
            return HotKeyBinding(code: UInt32(kVK_ANSI_C), modifiers: optShift, key: "C")
        case .screenshotRegion:
            return HotKeyBinding(code: UInt32(kVK_ANSI_4), modifiers: optShift, key: "4")
        case .screenshotFullscreen:
            return HotKeyBinding(code: UInt32(kVK_ANSI_3), modifiers: optShift, key: "3")
        case .ocrRegion:
            return HotKeyBinding(code: UInt32(kVK_ANSI_O), modifiers: optShift, key: "O")
        case .voiceAnnotateRegion:
            return HotKeyBinding(code: UInt32(kVK_ANSI_V), modifiers: optShift, key: "V")
        case .toggleRecordFullscreen:
            return HotKeyBinding(code: UInt32(kVK_ANSI_5), modifiers: optShift, key: "5")
        case .toggleRecordRegion:
            return HotKeyBinding(code: UInt32(kVK_ANSI_6), modifiers: optShift, key: "6")
        case .emergencyReset:
            return HotKeyBinding(code: UInt32(kVK_ANSI_X), modifiers: optShift, key: "X")
        }
    }
}

struct HotKeyBinding: Codable, Equatable {
    static let modifierMask = UInt32(cmdKey | optionKey | controlKey | shiftKey)

    let code: UInt32
    let modifiers: UInt32
    let key: String

    var label: String {
        var prefix = ""
        if modifiers & UInt32(controlKey) != 0 { prefix += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { prefix += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { prefix += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { prefix += "⌘" }
        return prefix + key
    }

    static func from(event: NSEvent) -> HotKeyBinding? {
        let flags = event.modifierFlags
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }

        // 必须包含 ⌘ / ⌥ / ⌃ 至少一个修饰键，避免劫持正常打字
        guard (mods & UInt32(cmdKey | optionKey | controlKey)) != 0 else {
            return nil
        }

        let code = UInt32(event.keyCode)
        guard let label = displayKey(for: code, fallback: event.charactersIgnoringModifiers) else {
            return nil
        }
        return HotKeyBinding(code: code, modifiers: mods, key: label)
    }

    private static func displayKey(for code: UInt32, fallback: String?) -> String? {
        let table: [Int: String] = [
            kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
            kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
            kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
            kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
            kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
            kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
            kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
            kVK_ANSI_Z: "Z",
            kVK_Space: "␣",
            kVK_ANSI_Grave: "`",
            kVK_ANSI_Minus: "-",
            kVK_ANSI_Equal: "=",
            kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
            kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
            kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        ]
        if let mapped = table[Int(code)] {
            return mapped
        }
        guard let raw = fallback?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count == 1 else {
            return nil
        }
        return raw.uppercased()
    }
}

/// 原生 Carbon 多热键管理器：独占注册、准确按 ID 分发、支持设置页即时录键改键与冲突检测。
@MainActor
final class HotKeyCenter: ObservableObject {
    @Published private(set) var bindings: [HotKeyAction: HotKeyBinding] = [:]
    @Published private(set) var errors: [HotKeyAction: String] = [:]
    @Published var recordingAction: HotKeyAction? = nil
    @Published var feedbackMessage: String? = nil

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [HotKeyAction: EventHotKeyRef] = [:]
    private var recorderMonitor: Any?
    private let onTrigger: (HotKeyAction) -> Void

    private static let signature: OSType = 0x4346474B // 'CFGK'
    private static let defaultsKey = "ControlForge.HotKeyBindings.v1"

    init(onTrigger: @escaping (HotKeyAction) -> Void) {
        self.onTrigger = onTrigger
        loadBindings()
        installHandler()
        registerAll()
    }

    deinit {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    func label(for action: HotKeyAction) -> String {
        (bindings[action] ?? action.defaultBinding).label
    }

    func isActive(_ action: HotKeyAction) -> Bool {
        hotKeyRefs[action] != nil && errors[action] == nil
    }

    private func loadBindings() {
        var loaded: [HotKeyAction: HotKeyBinding] = [:]
        for action in HotKeyAction.allCases {
            loaded[action] = action.defaultBinding
        }
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: HotKeyBinding].self, from: data) {
            for (k, v) in decoded {
                if let action = HotKeyAction(rawValue: k) {
                    loaded[action] = v
                }
            }
        }
        bindings = loaded
    }

    private func saveBindings() {
        var raw: [String: HotKeyBinding] = [:]
        for (k, v) in bindings {
            raw[k.rawValue] = v
        }
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func installHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        _ = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                let center = Unmanaged<HotKeyCenter>.fromOpaque(userData).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    center.handleCarbonEvent(event)
                }
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
    }

    private func handleCarbonEvent(_ event: EventRef) -> OSStatus {
        var incoming = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &incoming
        )
        guard status == noErr, incoming.signature == Self.signature else {
            return OSStatus(eventNotHandledErr)
        }
        guard let action = HotKeyAction.allCases.first(where: { $0.hotKeyNumber == incoming.id }) else {
            return OSStatus(eventNotHandledErr)
        }
        DebugLogger.log("收到全局热键触发: \(action.rawValue) (\(label(for: action)))")
        onTrigger(action)
        return noErr
    }

    func registerAll() {
        unregisterAll()
        for action in HotKeyAction.allCases {
            let binding = bindings[action] ?? action.defaultBinding
            _ = registerSingle(action: action, binding: binding)
        }
    }

    private func unregisterAll() {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    @discardableResult
    private func registerSingle(action: HotKeyAction, binding: HotKeyBinding) -> Bool {
        if let old = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(old)
        }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: action.hotKeyNumber)
        let status = RegisterEventHotKey(
            binding.code,
            binding.modifiers,
            id,
            GetApplicationEventTarget(),
            UInt32(kEventHotKeyExclusive),
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[action] = ref
            errors[action] = nil
            return true
        }
        if status == eventHotKeyExistsErr {
            errors[action] = "已被其他软件或系统占用"
        } else {
            errors[action] = "注册失败（代码 \(status)）"
        }
        return false
    }

    func beginRecording(for action: HotKeyAction) {
        cancelRecording()
        recordingAction = action
        feedbackMessage = "请按下新组合键（需含 ⌥/⌘/⌃，按 Esc 取消）"
        // 录制期间先暂挂当前键，避免触发旧动作
        unregisterAll()

        recorderMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 { // Esc 取消录制
                self.cancelRecording()
                self.feedbackMessage = "已取消改键"
                return nil
            }
            guard let candidate = HotKeyBinding.from(event: event) else {
                self.feedbackMessage = "请搭配 ⌥ / ⌘ / ⌃ 与字母或数字组合"
                return nil
            }
            self.applyRecordedBinding(candidate, for: action)
            return nil
        }
    }

    func cancelRecording() {
        if let monitor = recorderMonitor {
            NSEvent.removeMonitor(monitor)
            recorderMonitor = nil
        }
        if recordingAction != nil {
            recordingAction = nil
            registerAll()
        }
    }

    private func applyRecordedBinding(_ candidate: HotKeyBinding, for action: HotKeyAction) {
        if let monitor = recorderMonitor {
            NSEvent.removeMonitor(monitor)
            recorderMonitor = nil
        }
        recordingAction = nil

        // 检查是否与控台内部另一条冲突
        if let conflict = bindings.first(where: { $0.key != action && $0.value == candidate })?.key {
            registerAll()
            feedbackMessage = "「\(candidate.label)」已分配给「\(conflict.title)」，请换一个组合键"
            return
        }

        let old = bindings[action] ?? action.defaultBinding
        bindings[action] = candidate
        registerAll()

        if isActive(action) {
            saveBindings()
            feedbackMessage = "「\(action.title)」已更新为 \(candidate.label)"
        } else {
            // 系统或其他应用占用了该按键，自动回退旧键并清晰提示
            bindings[action] = old
            registerAll()
            feedbackMessage = "「\(candidate.label)」已被系统或其他软件占用（若是 ⌘⇧3/4/5 请先在系统键盘设置里关闭自带截屏键）"
        }
    }

    func resetDefaults() {
        cancelRecording()
        for action in HotKeyAction.allCases {
            bindings[action] = action.defaultBinding
        }
        saveBindings()
        registerAll()
        feedbackMessage = "已恢复默认 8 组快捷键"
    }

    func openKeyboardShortcutsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 录屏专属迷你悬浮停止条：选区录屏自动紧贴选区红框外缘（优先正下方，空间不足自动翻转到正上方），并直接印出停录快捷键提示。
final class RecordingHUDController {
    private var panel: NSPanel?
    private let store: ControlCenterStore
    private let hotKeys: HotKeyCenter
    private let onOpenMainPanel: () -> Void

    init(store: ControlCenterStore, hotKeys: HotKeyCenter, onOpenMainPanel: @escaping () -> Void) {
        self.store = store
        self.hotKeys = hotKeys
        self.onOpenMainPanel = onOpenMainPanel
    }

    func syncVisibility() {
        if store.recorder.isRecording || store.recorder.isStopping {
            showIfNeeded()
        } else {
            hide()
        }
    }

    private func showIfNeeded() {
        if let panel {
            if !panel.isVisible {
                positionSmartly(panel)
                panel.orderFrontRegardless()
            }
            return
        }

        let hudView = RecordingHUDView(
            store: store,
            hotKeys: hotKeys,
            onStop: { [weak self] in self?.store.stopRecording() },
            onOpenPanel: onOpenMainPanel
        )
        let host = NSHostingController(rootView: hudView)
        let size = NSSize(width: 254, height: 36)

        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.sharingType = .none // 尽量不把自身红胶囊录进画面
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentViewController = host
        p.setContentSize(size)

        positionSmartly(p)
        p.orderFrontRegardless()
        self.panel = p
    }

    private func positionSmartly(_ panel: NSPanel) {
        guard let primary = NSScreen.screens.first else { return }
        let screen = NSScreen.main ?? primary
        let visible = screen.visibleFrame
        let panelW = panel.frame.width
        let panelH = panel.frame.height
        let gap: CGFloat = 12

        if let rect = store.recorder.region {
            let primaryHeight = primary.frame.height
            let regionBottomY = primaryHeight - CGFloat(rect.y) - CGFloat(rect.height)
            let regionTopY = primaryHeight - CGFloat(rect.y)
            let regionMidX = CGFloat(rect.x) + CGFloat(rect.width) / 2

            let clampedX = min(
                max(regionMidX - panelW / 2, visible.minX + 10),
                visible.maxX - panelW - 10
            )

            // 优先紧贴选区红框正下方外缘；底部空间不够时自动翻到正上方外缘
            let belowY = regionBottomY - panelH - gap
            let aboveY = regionTopY + gap
            if belowY >= visible.minY + 6 {
                panel.setFrameOrigin(NSPoint(x: round(clampedX), y: round(belowY)))
                return
            } else if aboveY + panelH <= visible.maxY - 6 {
                panel.setFrameOrigin(NSPoint(x: round(clampedX), y: round(aboveY)))
                return
            }
        }

        // 全屏录屏或选区撑满上下边缘时，稳稳停靠在右上角顶栏正下方
        let x = visible.maxX - panelW - 14
        let y = visible.maxY - panelH - 8
        panel.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct RecordingHUDView: View {
    @ObservedObject var store: ControlCenterStore
    @ObservedObject var hotKeys: HotKeyCenter
    let onStop: () -> Void
    let onOpenPanel: () -> Void

    private var stopShortcutLabel: String {
        let isRegion = store.recorder.mode.contains("region") || store.recorder.region != nil
        return hotKeys.label(for: isRegion ? .toggleRecordRegion : .toggleRecordFullscreen)
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)

            Text(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))
                .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundColor(.white)

            Divider()
                .frame(height: 14)
                .background(Color.white.opacity(0.25))

            Button(action: onStop) {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9))
                    Text(store.recorder.isStopping ? "收尾中…" : "停止")
                        .font(.system(size: 11.5, weight: .semibold))
                    if !store.recorder.isStopping {
                        Text(stopShortcutLabel)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.22))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.red)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.recorder.isStopping)
            .help("点击停止并保存，或直接按键盘快捷键 \(stopShortcutLabel)")

            Button(action: onOpenPanel) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.8))
            }
            .buttonStyle(.plain)
            .help("展开控台面板")
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.86))
        .overlay(
            Capsule()
                .stroke(Color.red.opacity(0.6), lineWidth: 1)
        )
        .clipShape(Capsule())
    }
}

/// 全局轻量提示浮窗：面板关闭时按下快捷键也能立刻在屏幕右上角看到清晰反馈，绝不静默吞错。
final class FeedbackHUDController {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    func show(message: String, kind: ToastKind) {
        hideWork?.cancel()

        let view = FeedbackHUDView(message: message, kind: kind)
        let host = NSHostingController(rootView: view)
        host.view.layoutSubtreeIfNeeded()
        let fitted = host.view.fittingSize
        let size = NSSize(width: min(max(fitted.width, 160), 380), height: max(fitted.height, 36))

        let p: NSPanel
        if let existing = panel {
            p = existing
            p.contentViewController = host
        } else {
            p = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.contentViewController = host
            self.panel = p
        }

        p.setContentSize(size)
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let x = visible.maxX - size.width - 14
            let y = visible.maxY - size.height - 50
            p.setFrameOrigin(NSPoint(x: round(x), y: round(y)))
        }
        p.orderFrontRegardless()

        let work = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (kind == .error || kind == .warning ? 4.2 : 2.2), execute: work)
    }

    func hide() {
        hideWork?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct FeedbackHUDView: View {
    let message: String
    let kind: ToastKind

    private var dotColor: Color {
        switch kind {
        case .info: return .blue
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(message)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.86))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(dotColor.opacity(0.55), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
