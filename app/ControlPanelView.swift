import AppKit
import CoreAudio
import SwiftUI

struct ControlPanelView: View {
    @ObservedObject var store: ControlCenterStore
    @ObservedObject var hotKeys: HotKeyCenter
    @Binding var isPinned: Bool
    var isShowcaseMode: Bool = false
    let dismissPanel: () -> Void
    let quitApp: () -> Void

    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 10) {
            headerBar

            if let toast = store.toast {
                toastBanner(toast)
            }

            if !store.hasScreenPermission {
                permissionWarningBanner
            }

            if store.recorder.external_capture_count > 0 {
                stuckExternalBanner
            }

            if showSettings {
                ScrollView(.vertical, showsIndicators: false) {
                    settingsSection
                        .padding(.bottom, 4)
                }
                .frame(maxHeight: 545)
            } else if isShowcaseMode {
                VStack(spacing: 10) {
                    recordingCard
                    screenshotCard
                    audioAndDisplayCard
                    quickTilesGrid
                    videoBasketCard
                    recentHistoryCard
                }
                .padding(.bottom, 4)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 10) {
                        recordingCard
                        screenshotCard
                        audioAndDisplayCard
                        quickTilesGrid
                        videoBasketCard
                        recentHistoryCard
                    }
                    .padding(.bottom, 4)
                }
                .frame(maxHeight: 545)
            }
        }
        .padding(12)
        .frame(width: 376)
        .background(
            Group {
                if isShowcaseMode {
                    Color(red: 0.11, green: 0.13, blue: 0.18).opacity(0.96)
                } else {
                    VisualEffectBlur()
                }
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 1)
        )
    }

    // MARK: - 顶栏

    private var headerBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: store.recorder.isRecording ? "record.circle.fill" : "slider.horizontal.3")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(store.recorder.isRecording ? .red : .accentColor)
                Text("控台")
                    .font(.system(size: 14, weight: .semibold))
                statusPill
            }

            Spacer()

            Text(hotKeys.label(for: .togglePanel))
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundColor(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.primary.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .help("全局快捷键 \(hotKeys.label(for: .togglePanel)) 随时呼出或收起控台")

            Button {
                isPinned.toggle()
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(isPinned ? .accentColor : .secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isPinned ? "已固定面板（点击取消固定）" : "固定面板在右上角不自动收起")

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showSettings.toggle()
                }
            } label: {
                Image(systemName: showSettings ? "chevron.left.circle.fill" : "gearshape")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showSettings ? "返回控制面板" : "目录与偏好设置")

            Button {
                store.refreshAll()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("立即同步硬件与录屏状态")

            Button {
                quitApp()
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("退出控台")
        }
    }

    private var statusPill: some View {
        let (label, color): (String, Color) = {
            if store.recorder.isRecording {
                return ("录屏中 \(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))", .red)
            } else if store.recorder.isStopping {
                return ("正在收尾…", .orange)
            } else if store.recorder.phase == "error" {
                return ("录屏异常", .orange)
            } else {
                return ("就绪", .green)
            }
        }()

        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundColor(color == .green ? .secondary : color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }

    // MARK: - 提示条与外部卡死预警

    private func toastBanner(_ toast: ToastMessage) -> some View {
        let color: Color = {
            switch toast.kind {
            case .info: return .accentColor
            case .success: return .green
            case .warning: return .orange
            case .error: return .red
            }
        }()
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(toast.text)
                .font(.system(size: 11.5))
                .foregroundColor(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(color.opacity(0.13))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(color.opacity(0.32), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private var permissionWarningBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .foregroundColor(.orange)
                .font(.system(size: 13))
            VStack(alignment: .leading, spacing: 1) {
                Text("录屏权限尚未生效")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("新版重编译后需在设置里先点减号删旧项再重开")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("去授权") {
                _ = SystemHardware.requestScreenCapturePermission()
                SystemHardware.openScreenCapturePrivacySettings()
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
        }
        .padding(9)
        .background(Color.orange.opacity(0.14))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.4), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var stuckExternalBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.system(size: 13))
            VStack(alignment: .leading, spacing: 1) {
                Text("检测到 \(store.recorder.external_capture_count) 个系统残留录屏/截屏进程")
                    .font(.system(size: 11.5, weight: .semibold))
                Text("可能导致苹果原生控制中心按钮假死")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("强杀清理") {
                store.emergencyResetRecording()
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
        }
        .padding(9)
        .background(Color.orange.opacity(0.14))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.orange.opacity(0.4), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 卡片 1：防卡死录屏

    private var recordingCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("防卡死录屏", systemImage: "video.circle.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(store.recorder.isRecording ? .red : .primary)
                Spacer()
                Button {
                    store.emergencyResetRecording()
                } label: {
                    Label("急救复位", systemImage: "bolt.shield")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.orange)
                }
                .buttonStyle(.plain)
                .help("强制终止当前或苹果原生卡死的全部录屏进程并复位状态")
            }

            if store.recorder.isRecording || store.recorder.isStopping {
                VStack(spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.recorder.mode.contains("region") ? "正在选区录屏" : "正在全屏录屏")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.red)
                            Text(recordingAudioSubtitle)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Text(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))
                            .font(.system(size: 22, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundColor(.red)
                    }

                    HStack(spacing: 8) {
                        Button {
                            store.stopRecording()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "stop.fill")
                                let stopKey = hotKeys.label(for: store.recorder.mode.contains("region") ? .toggleRecordRegion : .toggleRecordFullscreen)
                                Text(store.recorder.isStopping ? "正在保存视频…" : "停止并保存录屏（\(stopKey)）")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(store.isBusy || store.recorder.isStopping)
                    }
                }
            } else {
                if let err = store.recorder.last_error, !err.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 12))
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("权限") {
                            SystemHardware.openScreenCapturePrivacySettings()
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                    }
                    .padding(7)
                    .background(Color.orange.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                HStack(spacing: 8) {
                    actionBigButton(
                        title: "全屏录屏",
                        subtitle: hotKeys.label(for: .toggleRecordFullscreen) + " 开/停录",
                        icon: "rectangle.inset.filled.and.person.filled",
                        tint: .red
                    ) {
                        store.startFullscreenRecording(dismissPanel: dismissPanel)
                    }

                    actionBigButton(
                        title: "选区录屏",
                        subtitle: hotKeys.label(for: .toggleRecordRegion) + " 框选录",
                        icon: "rectangle.dashed.and.paperclip",
                        tint: .pink
                    ) {
                        store.startRegionRecording(dismissPanel: dismissPanel)
                    }
                }

                HStack(spacing: 6) {
                    toggleChip(
                        title: "系统内录声",
                        icon: store.config.record_system_audio ? "speaker.wave.2.fill" : "speaker.slash",
                        active: store.config.record_system_audio
                    ) {
                        store.updateConfig { $0.record_system_audio.toggle() }
                    }

                    toggleChip(
                        title: "麦克风",
                        icon: store.config.record_microphone ? "mic.fill" : "mic.slash",
                        active: store.config.record_microphone
                    ) {
                        store.updateConfig { $0.record_microphone.toggle() }
                    }

                    toggleChip(
                        title: "点按圈",
                        icon: "cursorarrow.click.2",
                        active: store.config.show_clicks_in_recording
                    ) {
                        store.updateConfig { $0.show_clicks_in_recording.toggle() }
                    }

                    Spacer()

                    Button {
                        SystemHardware.openFolder(path: store.config.recording_dir)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("打开录屏保存文件夹")
                }
            }
        }
        .panelCard(highlight: store.recorder.isRecording ? .red : nil)
    }

    // MARK: - 卡片 2：极速截屏

    private var screenshotCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("极速截屏", systemImage: "camera.viewfinder")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("零动画 · 秒存秒贴")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                Button {
                    SystemHardware.openFolder(path: store.config.screenshot_dir)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("打开截屏保存文件夹")
            }

            HStack(spacing: 8) {
                compactActionButton(title: "选区截屏", shortcut: hotKeys.label(for: .screenshotRegion), icon: "viewfinder") {
                    store.takeScreenshot(mode: 0, dismissPanel: dismissPanel)
                }
                compactActionButton(title: "全屏截屏", shortcut: hotKeys.label(for: .screenshotFullscreen), icon: "macwindow") {
                    store.takeScreenshot(mode: 1, dismissPanel: dismissPanel)
                }
                compactActionButton(title: "窗口截屏", shortcut: nil, icon: "macwindow.on.rectangle") {
                    store.takeScreenshot(mode: 2, dismissPanel: dismissPanel)
                }
            }

            HStack(spacing: 8) {
                actionBigButton(
                    title: "口播批注",
                    subtitle: hotKeys.label(for: .voiceAnnotateRegion) + " 说话+画框打码",
                    icon: "mic.badge.plus",
                    tint: .purple
                ) {
                    store.takeVoiceAnnotatedScreenshot(dismissPanel: dismissPanel)
                }

                actionBigButton(
                    title: "框选识字",
                    subtitle: hotKeys.label(for: .ocrRegion) + " 离线 OCR",
                    icon: "text.viewfinder",
                    tint: .teal
                ) {
                    store.takeOCRScreenshot(dismissPanel: dismissPanel)
                }
            }
        }
        .panelCard()
    }

    // MARK: - 卡片 3：声音与屏幕

    private var audioAndDisplayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 声音输出设备
            HStack(spacing: 8) {
                Label("声音", systemImage: store.outputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 58, alignment: .leading)

                if !store.outputDevices.isEmpty && !isShowcaseMode {
                    Picker("", selection: Binding(
                        get: { store.selectedOutputDeviceID },
                        set: { store.selectOutputDevice($0) }
                    )) {
                        ForEach(store.outputDevices) { dev in
                            Text(dev.name).tag(dev.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                } else {
                    Text(isShowcaseMode ? "MacBook Pro 扬声器" : "默认音频设备")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            }

            // 音量滑块 + 静音 + 麦克风静音
            HStack(spacing: 8) {
                Button {
                    store.toggleOutputMute()
                } label: {
                    Image(systemName: store.outputMuted || store.outputVolume < 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12))
                        .foregroundColor(store.outputMuted ? .red : .primary)
                        .frame(width: 24, height: 24)
                        .background(Color.primary.opacity(0.07))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(store.outputMuted ? "取消静音" : "一键静音")

                if isShowcaseMode {
                    showcaseSliderBar(value: Double(store.outputVolume), tint: .accentColor)
                } else {
                    Slider(
                        value: Binding(
                            get: { Double(store.outputVolume) },
                            set: { store.setVolume(Float($0)) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.small)
                }

                Button {
                    store.toggleInputMute()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: store.inputMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11))
                        Text(store.inputMuted ? "已闭麦" : "麦开")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(store.inputMuted ? .white : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(store.inputMuted ? Color.red : Color.primary.opacity(0.08))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("全局系统麦克风一键静音切换")
            }

            // 屏幕亮度
            HStack(spacing: 8) {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 12))
                    .foregroundColor(.orange)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(Circle())

                if let bright = store.brightness {
                    if isShowcaseMode {
                        showcaseSliderBar(value: Double(bright), tint: .orange)
                    } else {
                        Slider(
                            value: Binding(
                                get: { Double(bright) },
                                set: { store.setBrightness(Float($0)) }
                            ),
                            in: 0.05...1.0
                        )
                        .controlSize(.small)
                    }
                    Text("\(Int(round(bright * 100)))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(width: 34, alignment: .trailing)
                } else {
                    Text("当前外接显示器不支持软件调节亮度")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                }
            }
        }
        .panelCard()
    }

    // MARK: - 卡片 4：高频快捷开关

    private var quickTilesGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        return LazyVGrid(columns: columns, spacing: 8) {
            quickTile(
                title: "无线网络",
                subtitle: store.wifi.powered_on ? (store.wifi.network_name ?? "已开启") : "已关闭",
                icon: store.wifi.powered_on ? "wifi" : "wifi.slash",
                active: store.wifi.powered_on,
                accent: .blue
            ) {
                store.toggleWifi()
            }

            quickTile(
                title: "蓝牙",
                subtitle: store.bluetooth.available ? (store.bluetooth.poweredOn ? "已开启" : "已关闭") : "打开设置",
                icon: "dot.radiowaves.left.and.right",
                active: store.bluetooth.poweredOn,
                accent: .indigo
            ) {
                store.toggleBluetooth()
            }

            quickTile(
                title: "防息屏休眠",
                subtitle: store.keepAwake ? "常亮防锁屏中" : "跟随系统",
                icon: store.keepAwake ? "cup.and.saucer.fill" : "cup.and.saucer",
                active: store.keepAwake,
                accent: .orange
            ) {
                store.toggleKeepAwake()
            }

            quickTile(
                title: store.darkMode ? "深色外观" : "浅色外观",
                subtitle: "点击立即切换",
                icon: store.darkMode ? "moon.stars.fill" : "sun.max.fill",
                active: store.darkMode,
                accent: .purple
            ) {
                store.toggleDarkMode()
            }
        }
    }

    // MARK: - 卡片 5：AI Agent 素材篮（零后台交接桥）

    private var videoBasketCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("AI Agent 素材篮", systemImage: "tray.full.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(store.videoBasket.isEmpty ? .primary : .purple)
                if !store.videoBasket.isEmpty {
                    Text("\(store.videoBasket.count)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Color.purple)
                        .clipShape(Capsule())
                }
                Spacer()
                if !store.videoBasket.isEmpty {
                    Button("清空") {
                        store.clearBasket()
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                }
            }

            if store.videoBasket.isEmpty {
                Text("在下方「最近文件」点收集图标加入截图或录屏，一键打包并交给任意 AI Agent（剪视频、写教程、提需求）")
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(store.videoBasket.enumerated()), id: \.element.id) { idx, item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("\(idx + 1).")
                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                .foregroundColor(.purple)
                                .frame(width: 16, alignment: .leading)
                            Text(item.fileName)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            if idx > 0 {
                                Button {
                                    store.moveBasketItem(id: item.id, offset: -1)
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(.plain)
                                .help("上移镜头顺序")
                            }
                            if idx < store.videoBasket.count - 1 {
                                Button {
                                    store.moveBasketItem(id: item.id, offset: 1)
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(.plain)
                                .help("下移镜头顺序")
                            }
                            Button {
                                store.removeBasketItem(id: item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("移出素材篮")
                        }

                        if isShowcaseMode {
                            Text(item.note.isEmpty ? "可选：写一句镜头解说或画面说明…" : item.note)
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        } else {
                            TextField(
                                "可选：写一句镜头解说或画面说明…",
                                text: Binding(
                                    get: { item.note },
                                    set: { store.updateBasketNote(id: item.id, note: $0) }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.mini)
                            .font(.system(size: 10.5))
                        }
                    }
                    .padding(.vertical, 2)
                }

                HStack(spacing: 6) {
                    Button {
                        store.exportVideoBasket(openFolder: false)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11))
                            Text("打包并复制给 AI Agent")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.purple)
                    .controlSize(.small)

                    Button {
                        store.exportVideoBasket(openFolder: true)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("打包复制并打开素材包文件夹")
                }
            }
        }
        .panelCard(highlight: store.videoBasket.isEmpty ? nil : .purple)
    }

    // MARK: - 卡片 6：最近截屏与录屏

    private var recentHistoryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("最近文件", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if store.pinnedCount > 0 {
                    Button("关贴图(\(store.pinnedCount))") {
                        store.closeAllPins()
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundColor(.orange)
                }
                Button {
                    store.openBatchOrganizer()
                } label: {
                    Label("整理旧文件", systemImage: "wand.and.stars")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.plain)
                .help("扫描已有截图或录屏文件夹，离线分析并批量智能重命名")

                if !store.history.isEmpty {
                    Button("清空") {
                        store.clearHistory()
                    }
                    .font(.system(size: 11))
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                }
            }

            if store.history.isEmpty {
                Text("暂无记录，拍张截屏或录段屏马上出现在这里")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(store.history.prefix(5)) { item in
                    let inBasket = store.isInBasket(path: item.path)
                    let isAnalyzing = store.analyzingPaths.contains(item.path)
                    HStack(spacing: 6) {
                        Image(systemName: item.kind == "recording" ? "film" : (item.mode == "voice_annotated" ? "mic.circle" : "photo"))
                            .font(.system(size: 12))
                            .foregroundColor(item.kind == "recording" ? .red : (item.mode == "voice_annotated" ? .purple : .accentColor))
                            .frame(width: 18)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(historyPrimaryTitle(item))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if isAnalyzing {
                                    Text("分析中…")
                                        .font(.system(size: 9, weight: .semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.16))
                                        .foregroundColor(.orange)
                                        .clipShape(Capsule())
                                } else if let cat = item.category, !cat.isEmpty {
                                    Text(cat)
                                        .font(.system(size: 9, weight: .semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.14))
                                        .foregroundColor(.accentColor)
                                        .clipShape(Capsule())
                                }
                            }
                            Text(historyMetaText(item))
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        .help(historyHelpText(item))

                        Spacer(minLength: 4)

                        if item.kind == "screenshot" {
                            Button {
                                store.pinImage(path: item.path)
                            } label: {
                                Image(systemName: "pin")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .help("钉在屏幕上悬浮对照（滚轮缩放，双击关闭）")

                            Button {
                                store.annotateExistingImage(path: item.path, dismissPanel: dismissPanel)
                            } label: {
                                Image(systemName: "mic")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .help("为这张截图追加口播批注或大片美化")

                            Button {
                                store.copyHistoryImage(item)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                            .help("复制图片到剪贴板")
                        }

                        Button {
                            store.toggleBasketItem(from: item)
                        } label: {
                            Image(systemName: inBasket ? "tray.full.fill" : "tray.and.arrow.down")
                                .font(.system(size: 11))
                                .foregroundColor(inBasket ? .purple : .primary)
                        }
                        .buttonStyle(.plain)
                        .help(inBasket ? "已加入 AI Agent 素材篮（点击移出）" : "加入 AI Agent 素材篮")

                        Button {
                            SystemHardware.openFile(path: item.path)
                        } label: {
                            Image(systemName: "eye")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("打开预览")

                        Button {
                            SystemHardware.revealInFinder(path: item.path)
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("在访达中定位")

                        Button {
                            store.reanalyzeHistoryItem(item)
                        } label: {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10.5))
                                .foregroundColor(isAnalyzing ? .orange : .secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(isAnalyzing)
                        .help("离线重新分析并更新命名与元数据")
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .panelCard()
    }

    // MARK: - 设置页

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("全局快捷键（点击即可改键）")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("恢复默认") {
                        hotKeys.resetDefaults()
                    }
                    .controlSize(.mini)
                }

                if let msg = hotKeys.feedbackMessage {
                    Text(msg)
                        .font(.system(size: 10.5))
                        .foregroundColor(.accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ForEach(HotKeyAction.allCases) { action in
                    let isRecording = hotKeys.recordingAction == action
                    let err = hotKeys.errors[action]
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isRecording ? Color.orange : (err == nil ? Color.green : Color.red))
                            .frame(width: 6, height: 6)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(action.title)
                                .font(.system(size: 11.5))
                            if let err {
                                Text(err)
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.red)
                            }
                        }
                        Spacer()
                        Button {
                            if isRecording {
                                hotKeys.cancelRecording()
                            } else {
                                hotKeys.beginRecording(for: action)
                            }
                        } label: {
                            Text(isRecording ? "请按键…" : hotKeys.label(for: action))
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(isRecording ? .white : .primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(isRecording ? Color.accentColor : Color.primary.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Button("打开系统键盘快捷键设置（如需接管 ⌘⇧3/4/5）") {
                    hotKeys.openKeyboardShortcutsSettings()
                }
                .font(.system(size: 10.5))
                .buttonStyle(.link)
            }
            .panelCard()

            VStack(alignment: .leading, spacing: 8) {
                Text("保存目录")
                    .font(.system(size: 12, weight: .semibold))

                directoryRow(title: "截屏目录", path: store.config.screenshot_dir) { newPath in
                    store.updateConfig { $0.screenshot_dir = newPath }
                }

                directoryRow(title: "录屏目录", path: store.config.recording_dir) { newPath in
                    store.updateConfig { $0.recording_dir = newPath }
                }
            }
            .panelCard()

            VStack(alignment: .leading, spacing: 8) {
                Text("行为偏好")
                    .font(.system(size: 12, weight: .semibold))

                Toggle("极速截屏后自动写入剪贴板", isOn: Binding(
                    get: { store.config.auto_copy_screenshot },
                    set: { val in store.updateConfig { $0.auto_copy_screenshot = val } }
                ))
                .font(.system(size: 12))

                Toggle("默认录制电脑内部声音（免虚拟声卡）", isOn: Binding(
                    get: { store.config.record_system_audio },
                    set: { val in store.updateConfig { $0.record_system_audio = val } }
                ))
                .font(.system(size: 12))

                Toggle("默认同时录制麦克风声音", isOn: Binding(
                    get: { store.config.record_microphone },
                    set: { val in store.updateConfig { $0.record_microphone = val } }
                ))
                .font(.system(size: 12))

                Toggle("录屏时显示鼠标点击圆圈", isOn: Binding(
                    get: { store.config.show_clicks_in_recording },
                    set: { val in store.updateConfig { $0.show_clicks_in_recording = val } }
                ))
                .font(.system(size: 12))

                Toggle("开机登录后自动启动控台", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { val in store.setLaunchAtLogin(val) }
                ))
                .font(.system(size: 12))

                Divider()
                    .padding(.vertical, 2)

                Toggle("截屏/录屏后自动离线分析内容", isOn: Binding(
                    get: { store.config.auto_analyze_capture },
                    set: { val in store.updateConfig { $0.auto_analyze_capture = val } }
                ))
                .font(.system(size: 12))

                Toggle("分析后自动智能重命名文件", isOn: Binding(
                    get: { store.config.rename_analyzed_files },
                    set: { val in store.updateConfig { $0.rename_analyzed_files = val } }
                ))
                .font(.system(size: 12))

                HStack {
                    Text("智能命名格式")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("", selection: Binding(
                        get: { store.config.naming_style },
                        set: { val in store.updateConfig { $0.naming_style = val } }
                    )) {
                        ForEach(CaptureNamingStyle.allCases) { style in
                            Text(style.displayName).tag(style.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 140)
                }

                Button {
                    store.openBatchOrganizer()
                } label: {
                    Label("批量整理已有截图 / 录屏…", systemImage: "wand.and.stars")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
            .panelCard()

            VStack(alignment: .leading, spacing: 8) {
                Text("系统权限与排错")
                    .font(.system(size: 12, weight: .semibold))
                Text("首次截屏或录屏如被系统拦截，请在“录屏与系统录音”权限页中勾选本应用。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                HStack(spacing: 8) {
                    Button("打开录屏权限设置") {
                        SystemHardware.openScreenCapturePrivacySettings()
                    }
                    .controlSize(.small)

                    Button("强制清理卡死录屏") {
                        store.emergencyResetRecording()
                    }
                    .controlSize(.small)
                }
            }
            .panelCard()
        }
    }

    // MARK: - 通用子组件

    private func directoryRow(title: String, path: String, onChoose: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                Spacer()
                Button("更改") {
                    if let selected = SystemHardware.chooseDirectory(initialPath: path) {
                        onChoose(selected)
                    }
                }
                .controlSize(.mini)
                Button("打开") {
                    SystemHardware.openFolder(path: path)
                }
                .controlSize(.mini)
            }
            Text(path)
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func actionBigButton(title: String, subtitle: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(tint)
                    .frame(width: 28, height: 28)
                    .background(tint.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(Color.primary.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(store.isBusy)
    }

    private func compactActionButton(title: String, shortcut: String?, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.accentColor)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.primary)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                        .foregroundColor(.secondary)
                } else {
                    Text("点选窗口")
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary.opacity(0.75))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.055))
            .clipShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(store.isBusy)
    }

    private func toggleChip(title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(active ? .white : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(active ? Color.accentColor : Color.primary.opacity(0.07))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func quickTile(title: String, subtitle: String, icon: String, active: Bool, accent: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(active ? .white : .primary)
                    .frame(width: 28, height: 28)
                    .background(active ? accent : Color.primary.opacity(0.08))
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(active ? accent.opacity(0.12) : Color.primary.opacity(0.045))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(active ? accent.opacity(0.35) : Color.primary.opacity(0.07), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
    }

    private func showcaseSliderBar(value: Double, tint: Color) -> some View {
        GeometryReader { g in
            let w = max(12, g.size.width * CGFloat(min(max(value, 0), 1)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.14)).frame(height: 5)
                Capsule().fill(tint).frame(width: w, height: 5)
                Circle()
                    .fill(Color.white)
                    .frame(width: 13, height: 13)
                    .shadow(radius: 1.5)
                    .offset(x: max(0, min(w - 6.5, g.size.width - 13)))
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 16)
    }

    private var recordingAudioSubtitle: String {
        let hasSys = store.recorder.mode.contains("sysaudio") || store.isNativeSystemAudioRecording
        switch (hasSys, store.recorder.with_mic) {
        case (true, true): return "同步录制：电脑系统声 + 麦克风"
        case (true, false): return "同步录制：电脑内部声音（免虚拟声卡）"
        case (false, true): return "同步录制：屏幕画面 + 麦克风"
        case (false, false): return "仅录制屏幕画面"
        }
    }

    private func historyPrimaryTitle(_ item: HistoryItem) -> String {
        if let title = item.display_title, !title.isEmpty {
            return title
        }
        return item.fileName
    }

    private func historyMetaText(_ item: HistoryItem) -> String {
        let df = Self.historyDateFormatter
        let capturedStr = df.string(from: Date(timeIntervalSince1970: TimeInterval(item.created_at_epoch)))
        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(item.size_bytes), countStyle: .file)

        var parts = [capturedStr]
        if let cd = item.content_date, !cd.isEmpty {
            parts.append("内容 \(cd)")
        }
        if let dur = item.duration_secs {
            parts.append(ControlCenterStore.formatDuration(dur))
        }
        parts.append(sizeStr)
        return parts.joined(separator: " · ")
    }

    private func historyHelpText(_ item: HistoryItem) -> String {
        if let sum = item.summary, !sum.isEmpty {
            return "\(item.fileName)\n摘要：\(sum)"
        }
        return item.fileName
    }

    private static let historyDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}

private struct PanelCardModifier: ViewModifier {
    var highlight: Color? = nil

    func body(content: Content) -> some View {
        content
            .padding(10)
            .background(
                (highlight?.opacity(0.08)) ?? Color.primary.opacity(0.045)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(highlight?.opacity(0.38) ?? Color.primary.opacity(0.08), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

private extension View {
    func panelCard(highlight: Color? = nil) -> some View {
        modifier(PanelCardModifier(highlight: highlight))
    }
}

private struct VisualEffectBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
