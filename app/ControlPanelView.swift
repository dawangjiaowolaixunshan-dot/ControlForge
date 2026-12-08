import AppKit
import CoreAudio
import SwiftUI

struct ControlPanelView: View {
    @ObservedObject var store: ControlCenterStore
    @ObservedObject var hotKeys: HotKeyCenter
    @Binding var isPinned: Bool
    let dismissPanel: () -> Void
    let quitApp: () -> Void

    @State private var showSettings = false
    @State private var showHardware = false
    @State private var searchText = ""
    @State private var selectedCategory = "全部"

    private var filteredHistory: [HistoryItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.history.filter { item in
            let catOK = selectedCategory == "全部" || (selectedCategory == "录屏" ? item.kind == "recording" : (item.category == selectedCategory || (selectedCategory == "截屏" && item.kind != "recording")))
            let qOK = q.isEmpty || item.searchableText.contains(q)
            return catOK && qOK
        }
    }

    private var displayedHistory: [HistoryItem] {
        if store.totalIndexedCount > 0 || !store.searchResults.isEmpty {
            return store.searchResults
        }
        return filteredHistory
    }

    var body: some View {
        ZStack {
            VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
            VStack(spacing: 9) {
                headerBar
                if let toast = store.toast { banner(toast.text, tint: toastColor(toast.kind), icon: toastIcon(toast.kind)) }
                if !store.hasScreenPermission { permissionBanner }
                if store.recorder.external_capture_count > 0 { stuckBanner }

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 9) {
                        if showSettings {
                            settingsSection
                        } else {
                            quickLaunchHero
                            recordingCard
                            videoBasketCard
                            recentHistoryCard
                            hardwareDrawerCard
                        }
                    }.padding(.bottom, 6)
                }
            }.padding(12)
        }
        .frame(width: 392, height: 632)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.primary.opacity(0.14), lineWidth: 1))
        .onAppear { store.searchMemoryLibrary(query: searchText, category: selectedCategory) }
        .onChange(of: searchText) { _, newVal in store.searchMemoryLibrary(query: newVal, category: selectedCategory) }
        .onChange(of: selectedCategory) { _, newVal in store.searchMemoryLibrary(query: searchText, category: newVal) }
        .onChange(of: store.history) { _, _ in store.searchMemoryLibrary(query: searchText, category: selectedCategory) }
    }

    // MARK: - 顶栏与提示条

    private var headerBar: some View {
        HStack(spacing: 7) {
            Image(systemName: "slider.horizontal.3").font(.system(size: 13, weight: .semibold)).foregroundColor(.accentColor)
                .frame(width: 25, height: 25).background(Color.accentColor.opacity(0.14)).clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 1) {
                Text("控台").font(.system(size: 13.5, weight: .semibold))
                Text(store.recorder.isRecording ? (store.isRecordingPaused ? "录屏已暂停 · 点击继续恢复" : "录屏进行中 · 防假死监护") : "极轻原生工作台 · 0% 空闲占用")
                    .font(.system(size: 9.5)).foregroundColor(.secondary)
            }
            Spacer()
            statusPill
            iconBtn(isPinned ? "pin.fill" : "pin", active: isPinned, tint: .orange, tip: isPinned ? "取消固定" : "固定面板") { isPinned.toggle() }
            iconBtn(showSettings ? "checkmark.circle.fill" : "gearshape", active: showSettings, tint: .accentColor, tip: showSettings ? "返回主面板" : "设置与快捷键") {
                if showSettings { hotKeys.cancelRecording() }
                showSettings.toggle()
            }
            iconBtn("power", active: false, tint: .red, tip: "退出控台", action: quitApp)
        }
    }

    private var statusPill: some View {
        let (dot, txt): (Color, String) = store.recorder.isRecording
            ? (store.isRecordingPaused ? (.orange, "暂停 \(ControlCenterStore.formatDuration(store.recorder.elapsed_secs))") : (.red, ControlCenterStore.formatDuration(store.recorder.elapsed_secs)))
            : (store.recorder.isStopping ? (.orange, "收尾…") : (store.recorder.external_capture_count > 0 ? (.orange, "有卡死") : (.green, "就绪")))
        return HStack(spacing: 4) {
            Circle().fill(dot).frame(width: 6.5, height: 6.5)
            Text(txt).font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        }.padding(.horizontal, 7.5).padding(.vertical, 3.5).background(dot.opacity(0.14)).foregroundColor(dot).clipShape(Capsule())
    }

    private func banner(_ text: String, tint: Color, icon: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon).foregroundColor(tint).font(.system(size: 11.5))
            Text(text).font(.system(size: 11)).lineLimit(2)
            Spacer(minLength: 0)
        }.padding(.horizontal, 9).padding(.vertical, 6).background(tint.opacity(0.13)).clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private var permissionBanner: some View {
        HStack(spacing: 7) {
            Image(systemName: "lock.shield.fill").foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("需要授予「录屏与系统录音」权限").font(.system(size: 11, weight: .semibold))
                Text("升级或首次使用请勾选控台后重开").font(.system(size: 9.5)).foregroundColor(.secondary)
            }
            Spacer()
            Button("去设置") { SystemHardware.openScreenCapturePrivacySettings() }.buttonStyle(.borderedProminent).tint(.orange).controlSize(.small)
        }.padding(8).background(Color.orange.opacity(0.14)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var stuckBanner: some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            Text("检测到 \(store.recorder.external_capture_count) 个卡死的系统录屏进程").font(.system(size: 11, weight: .semibold))
            Spacer()
            Button("一键清理") { store.emergencyResetRecording() }.buttonStyle(.borderedProminent).tint(.orange).controlSize(.small)
        }.padding(8).background(Color.orange.opacity(0.14)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 顶部 4 大高频直觉操作区 + 辅助截屏

    private var quickLaunchHero: some View {
        VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)], spacing: 7) {
                heroTile("选区截屏", sub: hotKeys.label(for: .screenshotRegion), icon: "crop", tint: .blue, disabled: store.isScreenshotRunning) {
                    store.takeScreenshot(mode: 0, dismissPanel: dismissPanel)
                }
                heroTile("口播涂鸦", sub: hotKeys.label(for: .voiceAnnotateRegion), icon: "mic.badge.plus", tint: .pink, disabled: store.isScreenshotRunning) {
                    store.takeVoiceAnnotatedScreenshot(dismissPanel: dismissPanel)
                }
                heroTile("框选秒识字", sub: hotKeys.label(for: .ocrRegion), icon: "text.viewfinder", tint: .teal, disabled: store.isScreenshotRunning) {
                    store.takeOCRScreenshot(dismissPanel: dismissPanel)
                }
                heroTile(store.recorder.isRecording ? "停止录屏" : "选区录屏", sub: hotKeys.label(for: .toggleRecordRegion), icon: store.recorder.isRecording ? "stop.circle.fill" : "rectangle.dashed.badge.record", tint: .red, disabled: store.isRecordingTransition) {
                    if store.recorder.isRecording { store.stopRecording() } else { store.startRegionRecording(dismissPanel: dismissPanel) }
                }
            }
            HStack(spacing: 6) {
                miniAction("全屏截屏", hotKeys.label(for: .screenshotFullscreen), "macwindow") { store.takeScreenshot(mode: 1, dismissPanel: dismissPanel) }
                miniAction("窗口截屏", nil, "uiwindow.split.2x1") { store.takeScreenshot(mode: 2, dismissPanel: dismissPanel) }
                miniAction("批量整理", nil, "sparkles.rectangle.stack") { dismissPanel(); store.openBatchOrganizer() }
                if store.pinnedCount > 0 { miniAction("关贴图(\(store.pinnedCount))", nil, "pin.slash") { store.closeAllPins() } }
            }
        }.modifier(PanelCard())
    }

    // MARK: - 防卡死录屏与画质预设

    private var recordingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("防卡死受控录屏", systemImage: "record.circle").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("急救复位") { store.emergencyResetRecording() }.buttonStyle(.bordered).tint(.orange).controlSize(.mini)
                    .help("强杀卡死录屏并复位（\(hotKeys.label(for: .emergencyReset))）")
            }
            if store.recorder.isRecording || store.recorder.isStopping {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Circle().fill(store.isRecordingPaused ? Color.yellow : Color.red).frame(width: 8, height: 8)
                        Text(ControlCenterStore.formatDuration(store.recorder.elapsed_secs)).font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                        if store.isRecordingPaused {
                            Text("已暂停").font(.system(size: 10, weight: .semibold)).foregroundColor(.orange)
                        } else {
                            let modeLabel = (store.recorder.mode.contains("region") ? "选区" : "全屏") + (store.recorder.mode.contains("sysaudio") ? "内录" : "")
                            Text(modeLabel).font(.system(size: 10)).foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if store.isNativeSystemAudioRecording && !store.recorder.isStopping {
                        Button { store.togglePauseRecording() } label: {
                            Label(store.isRecordingPaused ? "继续" : "暂停", systemImage: store.isRecordingPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(store.isRecordingPaused ? .green : .orange)
                        .controlSize(.small)
                        .disabled(store.isRecordingTransition)
                    }
                    Button { store.stopRecording() } label: {
                        Label(store.recorder.isStopping ? "封存中…" : "停止并保存", systemImage: "stop.fill").font(.system(size: 11, weight: .semibold))
                    }.buttonStyle(.borderedProminent).tint(.red).controlSize(.small).disabled(store.isRecordingTransition || store.recorder.isStopping)
                }.padding(8).background((store.isRecordingPaused ? Color.orange : Color.red).opacity(0.11)).clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                HStack(spacing: 6) {
                    Button { store.startFullscreenRecording(dismissPanel: dismissPanel) } label: {
                        Label("全屏录屏 \(hotKeys.label(for: .toggleRecordFullscreen))", systemImage: "display").font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity)
                    }.buttonStyle(.bordered).controlSize(.small).disabled(store.isRecordingTransition)
                    Picker("", selection: Binding(get: { RecordingQualityPreset.from(store.config.recording_preset) }, set: { p in store.updateConfig { $0.recording_preset = p.rawValue } })) {
                        ForEach(RecordingQualityPreset.allCases) { Text($0.label).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).frame(width: 96).controlSize(.small)
                }
                HStack(spacing: 4.5) {
                    chip("系统内录声", "speaker.wave.2.fill", store.config.record_system_audio) { store.updateConfig { $0.record_system_audio.toggle() } }
                    chip("同步录麦", "mic.fill", store.config.record_microphone) { store.updateConfig { $0.record_microphone.toggle() } }
                    chip("显示点击", "cursorarrow.click", store.config.show_clicks_in_recording) { store.updateConfig { $0.show_clicks_in_recording.toggle() } }
                    chip("按键回显", "command", store.showKeystrokesInRecording) { store.showKeystrokesInRecording.toggle() }
                }
            }
            replayBufferBar
        }.modifier(PanelCard())
    }

    private var replayBufferBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.arrow.2.circlepath")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(store.isReplayBufferActive ? .green : .secondary)
            Text("20秒回放时光机")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(store.isReplayBufferActive ? .primary : .secondary)
            Spacer(minLength: 4)
            if store.isReplayBufferActive {
                Button { store.saveReplaySnapshot() } label: {
                    Label(store.isReplaySaving ? "捞回中…" : "一键捞回过去 20 秒", systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.mini)
                .disabled(store.isReplaySaving)
                Button("关闭") { store.toggleReplayBuffer() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            } else {
                Button { store.toggleReplayBuffer() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "record.circle")
                            .font(.system(size: 9.5))
                        Text("开启回放缓冲（平时 0 占用）")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .background(Color.primary.opacity(0.06))
                    .foregroundColor(.secondary)
                    .clipShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(store.isReplayBufferActive ? Color.green.opacity(0.10) : Color.primary.opacity(0.035))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(store.isReplayBufferActive ? Color.green.opacity(0.30) : Color.clear, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 智能折叠 AI Agent 素材篮

    private var videoBasketCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Label("AI Agent 素材篮", systemImage: "tray.full.fill").font(.system(size: 12, weight: .semibold)).foregroundColor(.purple)
                if !store.videoBasket.isEmpty {
                    Text("\(store.videoBasket.count)").font(.system(size: 10, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 5.5).padding(.vertical, 1).background(Color.purple.opacity(0.18)).foregroundColor(.purple).clipShape(Capsule())
                }
                Spacer()
                Toggle("脱敏导出", isOn: $store.basketSafeRedact)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .help("开启后打包给云端 AI 时自动优先使用脱敏副本")
                Button("Bug单") { store.exportBugReport() }
                    .buttonStyle(.bordered).tint(.orange).controlSize(.mini)
                    .help("将素材篮或最近报错截图一键整理为脱敏 Bug 复现单")
            }
            if store.videoBasket.isEmpty {
                Text("点下方文件「+篮」即可按序收集打包，或直接点「Bug单」整理报错")
                    .font(.system(size: 9.5)).foregroundColor(.secondary)
            } else {
                HStack(spacing: 6) {
                    Text("按序整理后复制指令给 AI").font(.system(size: 9.5)).foregroundColor(.secondary)
                    Spacer()
                    Button("清空") { store.clearBasket() }.buttonStyle(.plain).font(.system(size: 10.5)).foregroundColor(.secondary)
                    Button("打包复制") { store.exportVideoBasket(openFolder: false) }.buttonStyle(.borderedProminent).tint(.purple).controlSize(.mini)
                    Button { store.exportVideoBasket(openFolder: true) } label: { Image(systemName: "folder") }.buttonStyle(.bordered).controlSize(.mini).help("打包并打开文件夹")
                }
                VStack(spacing: 5) {
                    ForEach(Array(store.videoBasket.enumerated()), id: \.element.id) { idx, item in
                        HStack(spacing: 6) {
                            Text("\(idx + 1)").font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundColor(.white)
                                .frame(width: 17, height: 17).background(Color.purple).clipShape(Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayTitle ?? item.fileName).font(.system(size: 10.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                TextField("补充给 AI 的说明（可选）", text: Binding(get: { item.note }, set: { store.updateBasketNote(id: item.id, note: $0) }))
                                    .textFieldStyle(.plain).font(.system(size: 10)).padding(.horizontal, 5).padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                            HStack(spacing: 2) {
                                Button { store.moveBasketItem(id: item.id, offset: -1) } label: { Image(systemName: "chevron.up").font(.system(size: 9)) }.buttonStyle(.plain).disabled(idx == 0)
                                Button { store.moveBasketItem(id: item.id, offset: 1) } label: { Image(systemName: "chevron.down").font(.system(size: 9)) }.buttonStyle(.plain).disabled(idx == store.videoBasket.count - 1)
                                Button { store.removeBasketItem(id: item.id) } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundColor(.secondary) }.buttonStyle(.plain)
                            }
                        }.padding(5).background(Color.primary.opacity(0.04)).clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                }
            }
        }.modifier(PanelCard())
    }

    // MARK: - 屏幕记忆库（5000 条本地索引 + 秒搜 + 报销归档 + 拖出文件）

    private var recentHistoryCard: some View {
        let hasMemory = !store.history.isEmpty || store.totalIndexedCount > 0 || !searchText.isEmpty || selectedCategory != "全部"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Label("屏幕记忆库", systemImage: "clock.arrow.circlepath").font(.system(size: 12, weight: .semibold))
                Text("已索引 \(store.totalIndexedCount) 条").font(.system(size: 9.5).monospacedDigit()).foregroundColor(.secondary)
                if store.isSearchingMemory {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                }
                Spacer()
                if !store.history.isEmpty || store.totalIndexedCount > 0 {
                    Button("清空") { store.clearHistory() }.buttonStyle(.plain).font(.system(size: 10.5)).foregroundColor(.secondary)
                }
            }
            if hasMemory {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 10.5)).foregroundColor(.secondary)
                    TextField("搜发票 / 报错 / OCR 内容 / 发票号…", text: $searchText).textFieldStyle(.plain).font(.system(size: 11))
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)).foregroundColor(.secondary) }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 8).padding(.vertical, 5).background(Color.primary.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 7))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(["全部", "截屏", "录屏", "发票", "付款", "报错", "聊天", "代码"], id: \.self) { cat in
                            Button(cat) { selectedCategory = cat }
                                .buttonStyle(.plain).font(.system(size: 10, weight: selectedCategory == cat ? .semibold : .regular))
                                .padding(.horizontal, 7).padding(.vertical, 2.5)
                                .background(selectedCategory == cat ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
                                .foregroundColor(selectedCategory == cat ? .accentColor : .secondary).clipShape(Capsule())
                        }
                    }
                }
            }

            if (selectedCategory == "发票" || selectedCategory == "付款") && store.matchedCount > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "yensign.circle.fill").font(.system(size: 12)).foregroundColor(.green)
                    HStack(spacing: 4) {
                        Text("共 \(store.matchedInvoiceCount) 笔 · 合计 ¥\(ControlCenterStore.formatYuan(store.matchedTotalAmountCents))")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .lineLimit(1).minimumScaleFactor(0.82)
                        if store.matchedDuplicateInvoiceCount > 0 {
                            Text("含 \(store.matchedDuplicateInvoiceCount) 笔重复")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 4.5).padding(.vertical, 1)
                                .background(Color.orange.opacity(0.18)).foregroundColor(.orange)
                                .clipShape(Capsule())
                        }
                    }
                    Spacer(minLength: 4)
                    Button("导出报销包") {
                        store.exportReimbursementPack(items: displayedHistory, title: "\(selectedCategory)报销凭证")
                    }.buttonStyle(.borderedProminent).tint(.green).controlSize(.mini)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Color.green.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.green.opacity(0.28), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if displayedHistory.isEmpty {
                Text((store.history.isEmpty && store.totalIndexedCount == 0) ? "暂无记录，截屏或录屏后自动出现在这里" : "没有匹配的记录").font(.system(size: 11)).foregroundColor(.secondary).padding(.vertical, 6)
            } else {
                VStack(spacing: 5) {
                    ForEach(displayedHistory.prefix(12)) { item in historyRow(item) }
                }
            }
        }.modifier(PanelCard())
    }

    private func historyRow(_ item: HistoryItem) -> some View {
        let isImg = item.kind != "recording"
        let inBasket = store.isInBasket(path: item.path)
        return HStack(spacing: 7) {
            HistoryThumbView(path: item.path, isVideo: !isImg)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let cat = item.category, !cat.isEmpty {
                        Text(cat).font(.system(size: 9, weight: .semibold)).padding(.horizontal, 4.5).padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.14)).foregroundColor(.accentColor).clipShape(Capsule())
                    }
                    if (item.sensitive_count ?? 0) > 0 {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 9.5))
                            .foregroundColor(.orange)
                            .help("含 \(item.sensitive_count ?? 0) 处敏感信息，可在更多菜单一键脱敏复制")
                    }
                    Text(item.display_title?.isEmpty == false ? item.display_title! : item.fileName)
                        .font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                }
                Text(metaLine(item)).font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1)
            }
            Spacer(minLength: 2)
            HStack(spacing: 3) {
                if isImg {
                    rowBtn("doc.on.doc", "复制图片") { store.copyHistoryImage(item) }
                    rowBtn("text.viewfinder", "离线识字") { store.ocrExistingImage(path: item.path) }
                    rowBtn("pencil.and.outline", "口播涂鸦") { store.annotateExistingImage(path: item.path, dismissPanel: dismissPanel) }
                    rowBtn("pin", "钉在屏幕上") { store.pinImage(path: item.path) }
                }
                rowBtn(inBasket ? "tray.and.arrow.down.fill" : "tray.and.arrow.down", inBasket ? "移出素材篮" : "加入素材篮", tint: inBasket ? .purple : .secondary) {
                    store.toggleBasketItem(from: item)
                }
                rowBtn("folder", "在访达定位") { store.revealFile(path: item.path) }
                Menu {
                    if isImg {
                        Button("一键脱敏复制") { store.redactAndCopyImage(path: item.path) }
                    } else {
                        Button("快速去头 1s") { store.quickTrimVideo(path: item.path, trimHeadSecs: 1, trimTailSecs: 0) }
                        Button("快速去尾 1s") { store.quickTrimVideo(path: item.path, trimHeadSecs: 0, trimTailSecs: 1) }
                        Button("去头尾各 1s（无损快剪）") { store.quickTrimVideo(path: item.path, trimHeadSecs: 1, trimTailSecs: 1) }
                        Divider()
                    }
                    Button("用系统默认程序打开") { SystemHardware.openFile(path: item.path) }
                    Button("重新离线识别命名") { store.reanalyzeHistoryItem(item) }
                    Divider()
                    Button("从记录与磁盘删除", role: .destructive) { store.deleteHistoryItem(path: item.path, deleteFile: true) }
                } label: { Image(systemName: "ellipsis.circle").font(.system(size: 11)).foregroundColor(.secondary) }
                    .menuStyle(.borderlessButton).frame(width: 18)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 5)
        .background(Color.primary.opacity(0.035)).clipShape(RoundedRectangle(cornerRadius: 8))
        .onDrag {
            let url = URL(fileURLWithPath: store.resolveCurrentPath(item.path))
            return NSItemProvider(contentsOf: url) ?? NSItemProvider(object: url as NSURL)
        }
        .help("\(item.fileName)\n按住可直接拖拽到微信、飞书或 AI 对话框")
    }

    // MARK: - 硬件控制抽屉（紧凑省空间）

    private var hardwareDrawerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeInOut(duration: 0.18)) { showHardware.toggle() } } label: {
                HStack {
                    Label("声音 · 亮度 · 系统开关", systemImage: "dial.medium").font(.system(size: 12, weight: .semibold)).foregroundColor(.primary)
                    Spacer()
                    HStack(spacing: 6) {
                        if store.keepAwake { badge("防休眠", .orange) }
                        if store.inputMuted { badge("闭麦", .red) }
                        if store.wifi.available { badge(store.wifi.powered_on ? (store.wifi.network_name ?? "Wi-Fi") : "断网", store.wifi.powered_on ? .blue : .gray) }
                    }
                    Image(systemName: showHardware ? "chevron.up" : "chevron.down").font(.system(size: 10.5)).foregroundColor(.secondary)
                }
            }.buttonStyle(.plain)

            if showHardware {
                if !store.outputDevices.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "hifispeaker").font(.system(size: 11)).foregroundColor(.secondary)
                        Picker("输出", selection: Binding(get: { store.selectedOutputDeviceID }, set: { store.selectOutputDevice($0) })) {
                            ForEach(store.outputDevices) { Text($0.name).tag($0.id) }
                        }.labelsHidden().controlSize(.small)
                    }
                }
                HStack(spacing: 7) {
                    Button { store.toggleOutputMute() } label: { Image(systemName: store.outputMuted ? "speaker.slash.fill" : "speaker.wave.2.fill").foregroundColor(store.outputMuted ? .red : .blue).frame(width: 18) }.buttonStyle(.plain)
                    Slider(value: Binding(get: { Double(store.outputVolume) }, set: { store.setVolume(Float($0)) }), in: 0...1).controlSize(.small)
                    Text("\(Int(round(store.outputVolume * 100)))%").font(.system(size: 10).monospacedDigit()).frame(width: 30, alignment: .trailing)
                }
                if let br = store.brightness {
                    HStack(spacing: 7) {
                        Image(systemName: "sun.max.fill").foregroundColor(.orange).frame(width: 18)
                        Slider(value: Binding(get: { Double(br) }, set: { store.setBrightness(Float($0)) }), in: 0.05...1).controlSize(.small)
                        Text("\(Int(round(br * 100)))%").font(.system(size: 10).monospacedDigit()).frame(width: 30, alignment: .trailing)
                    }
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    tileBtn("Wi-Fi", store.wifi.powered_on ? (store.wifi.network_name ?? "已开启") : "已关闭", "wifi", store.wifi.powered_on, .blue) { store.toggleWifi() }
                    tileBtn("蓝牙", store.bluetooth.poweredOn ? "已开启" : "已关闭", "dot.radiowaves.left.and.right", store.bluetooth.poweredOn, .indigo) { store.toggleBluetooth() }
                    tileBtn("防休眠", store.keepAwake ? "常亮中" : "正常", "cup.and.saucer.fill", store.keepAwake, .orange) { store.toggleKeepAwake() }
                    tileBtn("外观", store.darkMode ? "深色" : "浅色", store.darkMode ? "moon.fill" : "sun.max.fill", store.darkMode, .purple) { store.toggleDarkMode() }
                    tileBtn("全局闭麦", store.inputMuted ? "已闭麦" : "开启中", store.inputMuted ? "mic.slash.fill" : "mic.fill", store.inputMuted, .red) { store.toggleInputMute() }
                }
            }
        }.modifier(PanelCard())
    }

    // MARK: - 设置页

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 7) {
                Label("存储目录与行为", systemImage: "folder.badge.gearshape").font(.system(size: 12, weight: .semibold))
                dirRow("截屏目录", store.config.screenshot_dir) { p in store.updateConfig { $0.screenshot_dir = p } }
                dirRow("录屏目录", store.config.recording_dir) { p in store.updateConfig { $0.recording_dir = p } }
                Toggle("截屏后自动复制图片到剪贴板", isOn: Binding(get: { store.config.auto_copy_screenshot }, set: { v in store.updateConfig { $0.auto_copy_screenshot = v } })).font(.system(size: 11.5))
                Toggle("登录 macOS 时自动启动控台", isOn: Binding(get: { store.launchAtLogin }, set: { store.setLaunchAtLogin($0) })).font(.system(size: 11.5))
            }.modifier(PanelCard())

            VStack(alignment: .leading, spacing: 7) {
                Label("纯离线内容分析与命名", systemImage: "sparkles").font(.system(size: 12, weight: .semibold))
                Toggle("截屏 / 录屏后自动离线识别内容", isOn: Binding(get: { store.config.auto_analyze_capture }, set: { v in store.updateConfig { $0.auto_analyze_capture = v } })).font(.system(size: 11.5))
                Toggle("识别完成后自动重命名文件", isOn: Binding(get: { store.config.rename_analyzed_files }, set: { v in store.updateConfig { $0.rename_analyzed_files = v } })).font(.system(size: 11.5)).disabled(!store.config.auto_analyze_capture)
                Picker("命名风格", selection: Binding(get: { CaptureNamingStyle.from(store.config.naming_style) }, set: { s in store.updateConfig { $0.naming_style = s.rawValue } })) {
                    ForEach(CaptureNamingStyle.allCases) { Text($0.displayName).tag($0) }
                }.pickerStyle(.segmented).controlSize(.small)
                Button("打开旧文件批量整理与一键撤销…") { dismissPanel(); store.openBatchOrganizer() }.buttonStyle(.bordered).controlSize(.small)
            }.modifier(PanelCard())

            VStack(alignment: .leading, spacing: 7) {
                Label("AI Agent 零常驻 MCP 神经桥", systemImage: "point.3.connected.trianglepath.dotted").font(.system(size: 12, weight: .semibold))
                Text("通过 --mcp 按需标准输入输出通信，平时零后台常驻进程；支持 Claude Code / Cursor / Codex / Antigravity 直连检索屏幕记忆与素材篮。")
                    .font(.system(size: 10.5)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        store.copyMCPConfigSnippet()
                    } label: {
                        Label("一键复制 MCP 配置", systemImage: "doc.on.doc")
                    }.buttonStyle(.borderedProminent).controlSize(.small)
                    Spacer()
                    Text("参数: --mcp").font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                }
            }.modifier(PanelCard())

            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Label("全局快捷键（点击即可改键）", systemImage: "keyboard").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button("恢复默认") { hotKeys.resetDefaults() }.buttonStyle(.plain).font(.system(size: 10.5)).foregroundColor(.accentColor)
                }
                if let fb = hotKeys.feedbackMessage { Text(fb).font(.system(size: 10.5)).foregroundColor(.accentColor) }
                ForEach(HotKeyAction.allCases) { a in
                    HStack {
                        Text(a.title).font(.system(size: 11))
                        Spacer()
                        Button { hotKeys.recordingAction == a ? hotKeys.cancelRecording() : hotKeys.beginRecording(for: a) } label: {
                            Text(hotKeys.recordingAction == a ? "请按键…" : hotKeys.label(for: a))
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .padding(.horizontal, 7).padding(.vertical, 2.5)
                                .background(hotKeys.recordingAction == a ? Color.accentColor : Color.primary.opacity(0.08))
                                .foregroundColor(hotKeys.recordingAction == a ? .white : .primary).clipShape(RoundedRectangle(cornerRadius: 6))
                        }.buttonStyle(.plain)
                    }
                }
            }.modifier(PanelCard())
        }
    }

    // MARK: - 通用精简小组件

    private func iconBtn(_ sys: String, active: Bool, tint: Color, tip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: sys).font(.system(size: 11.5, weight: .semibold)).foregroundColor(active ? tint : .secondary)
                .frame(width: 24, height: 24).background(active ? tint.opacity(0.16) : Color.primary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).help(tip)
    }

    private func heroTile(_ title: String, sub: String, icon: String, tint: Color, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                    .frame(width: 30, height: 30).background(tint).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundColor(.primary)
                    Text(sub).font(.system(size: 10).monospacedDigit()).foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }.padding(8).background(tint.opacity(0.11)).clipShape(RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).disabled(disabled)
    }

    private func miniAction(_ title: String, _ shortcut: String?, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10))
                Text(title).font(.system(size: 10.5, weight: .medium))
                if let s = shortcut { Text(s).font(.system(size: 9).monospacedDigit()).foregroundColor(.secondary) }
            }.frame(maxWidth: .infinity).padding(.vertical, 5).background(Color.primary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain)
    }

    private func chip(_ title: String, _ icon: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: icon).font(.system(size: 9.5))
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
            }.padding(.horizontal, 6.5).padding(.vertical, 4.5)
                .background(on ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                .foregroundColor(on ? .accentColor : .secondary).clipShape(Capsule())
        }.buttonStyle(.plain)
    }

    private func tileBtn(_ title: String, _ sub: String, _ icon: String, _ on: Bool, _ tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(on ? .white : .secondary)
                    .frame(width: 24, height: 24).background(on ? tint : Color.primary.opacity(0.08)).clipShape(Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(.primary)
                    Text(sub).font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }.padding(7).background(on ? tint.opacity(0.13) : Color.primary.opacity(0.05)).clipShape(RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain)
    }

    private func rowBtn(_ icon: String, _ tip: String, tint: Color = .secondary, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 11)).foregroundColor(tint).frame(width: 19, height: 19) }.buttonStyle(.plain).help(tip)
    }

    private func dirRow(_ title: String, _ path: String, onChoose: @escaping (String) -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11, weight: .medium))
                Text(path).font(.system(size: 9.5)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("打开") { SystemHardware.openFolder(path: path) }.controlSize(.mini)
            Button("更改") { if let p = SystemHardware.chooseDirectory(initialPath: path) { onChoose(p) } }.controlSize(.mini)
        }
    }

    private func badge(_ text: String, _ tint: Color) -> some View {
        Text(text).font(.system(size: 9.5, weight: .medium)).padding(.horizontal, 5).padding(.vertical, 1.5).background(tint.opacity(0.15)).foregroundColor(tint).clipShape(Capsule())
    }

    private func metaLine(_ item: HistoryItem) -> String {
        var parts: [String] = []
        if let cents = item.amount_cents { parts.append("¥\(ControlCenterStore.formatYuan(cents))") }
        if let app = item.app_name, !app.isEmpty { parts.append(app) }
        if let dur = item.duration_secs { parts.append(ControlCenterStore.formatDuration(dur)) }
        if let cd = item.content_date, !cd.isEmpty { parts.append(cd) }
        parts.append(ByteCountFormatter.string(fromByteCount: Int64(item.size_bytes), countStyle: .file))
        return parts.joined(separator: " · ")
    }

    private func toastColor(_ k: ToastKind) -> Color { switch k { case .info: return .blue; case .success: return .green; case .warning: return .orange; case .error: return .red } }
    private func toastIcon(_ k: ToastKind) -> String { switch k { case .info: return "info.circle.fill"; case .success: return "checkmark.circle.fill"; case .warning: return "exclamationmark.triangle.fill"; case .error: return "xmark.octagon.fill" } }
}

private struct HistoryThumbView: View {
    let path: String; let isVideo: Bool
    @State private var thumb: NSImage?
    var body: some View {
        Group {
            if let thumb {
                Image(nsImage: thumb).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.primary.opacity(0.08)
                    Image(systemName: isVideo ? "video.fill" : "photo").font(.system(size: 12)).foregroundColor(isVideo ? .red : .blue)
                }
            }
        }
        .frame(width: 34, height: 26).clipShape(RoundedRectangle(cornerRadius: 5))
        .onAppear {
            guard !isVideo, thumb == nil else { return }
            DispatchQueue.global(qos: .utility).async {
                guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96] as CFDictionary) else { return }
                let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                DispatchQueue.main.async { self.thumb = img }
            }
        }
    }
}

private struct PanelCard: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(9).background(Color(NSColor.controlBackgroundColor).opacity(0.55))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

private struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material; let blendingMode: NSVisualEffectView.BlendingMode
    func makeNSView(context: Context) -> NSVisualEffectView { let v = NSVisualEffectView(); v.material = material; v.blendingMode = blendingMode; v.state = .active; return v }
    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material; v.blendingMode = blendingMode }
}
