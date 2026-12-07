import AppKit
import Foundation
import SwiftUI

/// 生成 GitHub README 展示用的高颜值实机级预览图（命令行参数 `--render-showcase <output_dir>`）。
@MainActor
enum ShowcaseRenderer {
    static func renderAll(to outputDir: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        try renderControlPanelShowcase(to: URL(fileURLWithPath: outputDir).appendingPathComponent("showcase-panel.png"))
        try renderVoiceAnnotateShowcase(to: URL(fileURLWithPath: outputDir).appendingPathComponent("showcase-voice-annotate.png"))
    }

    private static func renderControlPanelShowcase(to url: URL) throws {
        let store = ControlCenterStore()
        store.hasScreenPermission = true
        store.wifi = WifiSnapshot(available: true, device: "en0", powered_on: true, network_name: "Studio-5G")
        store.bluetooth = BluetoothHardwareState(available: true, poweredOn: true)
        store.keepAwake = true
        store.darkMode = true
        store.brightness = 0.78
        store.outputVolume = 0.64
        store.config = ConfigSnapshot(
            screenshot_dir: "~/Pictures/ControlForge",
            recording_dir: "~/Movies/ControlForge",
            auto_copy_screenshot: true,
            record_microphone: true,
            record_system_audio: true,
            show_clicks_in_recording: true
        )
        store.history = [
            HistoryItem(
                id: "h1",
                kind: "screenshot",
                mode: "voice_annotated",
                path: "/tmp/2026-11-30_0912_截屏_导出按钮改深色并遮掉客户手机号.png",
                created_at_epoch: 1796001125,
                size_bytes: 428_000,
                duration_secs: nil,
                display_title: "导出按钮改深色并遮掉客户手机号",
                category: "截屏",
                summary: "项目数据看板 · 预览演示"
            ),
            HistoryItem(
                id: "h2",
                kind: "recording",
                mode: "fullscreen_sysaudio",
                path: "/tmp/2026-11-30_0908_录屏_控台演示.mov",
                created_at_epoch: 1796000894,
                size_bytes: 18_420_000,
                duration_secs: 42,
                display_title: "控台系统内录演示",
                category: "录屏"
            ),
            HistoryItem(
                id: "h3",
                kind: "screenshot",
                mode: "region",
                path: "/tmp/2026-11-30_0904_发票_京东办公用品_328元.png",
                created_at_epoch: 1796000661,
                size_bytes: 312_000,
                duration_secs: nil,
                display_title: "京东办公用品_328元",
                content_date: "2026-11-28",
                category: "发票",
                app_name: "Chrome",
                summary: "电子发票 价税合计 ¥328.00"
            ),
        ]
        store.videoBasket = [
            VideoBasketItem(id: "b1", sourcePath: "/tmp/口播批注_20261130_091205.png", kind: "annotated", note: "片头界面展示 + 口播亮点说明", durationSecs: nil),
            VideoBasketItem(id: "b2", sourcePath: "/tmp/内录录屏_20261130_090814.mov", kind: "recording", note: "完整演示零延迟截屏与系统内录声", durationSecs: 42),
        ]

        let hotKeys = HotKeyCenter { _ in }
        let showcase = ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.11, blue: 0.22),
                    Color(red: 0.14, green: 0.20, blue: 0.38),
                    Color(red: 0.24, green: 0.19, blue: 0.44),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            ControlPanelView(
                store: store,
                hotKeys: hotKeys,
                isPinned: .constant(true),
                isShowcaseMode: true,
                dismissPanel: {},
                quitApp: {}
            )
            .environment(\.colorScheme, .dark)
            .shadow(color: .black.opacity(0.45), radius: 28, x: 0, y: 16)
            .padding(32)
        }
        .frame(width: 444, height: 968)

        try exportSwiftUIView(showcase, size: CGSize(width: 444, height: 968), scale: 2.0, to: url)
    }

    private static func renderVoiceAnnotateShowcase(to url: URL) throws {
        // 绘制一张模拟真实桌面软件界面的清晰样图，再用真实 AnnotationImageRenderer 叠加红框 + 箭头 + 马赛克 + 口播大片字幕
        let sampleView = VStack(alignment: .leading, spacing: 14) {
            HStack {
                Circle().fill(Color.red).frame(width: 11, height: 11)
                Circle().fill(Color.yellow).frame(width: 11, height: 11)
                Circle().fill(Color.green).frame(width: 11, height: 11)
                Spacer()
                Text("项目数据看板 · 预览演示")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
            }
            Divider()
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("月度活跃留存")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("98.6%")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .foregroundColor(.blue)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 6) {
                    Text("客户联系电话（待打码）")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("138-0013-8000")
                        .font(.system(size: 20, weight: .bold).monospacedDigit())
                        .foregroundColor(.primary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.09))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                Text("导出报表按钮")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Spacer()
                Text("状态：已同步至云端")
                    .font(.system(size: 12))
                    .foregroundColor(.green)
            }
        }
        .padding(22)
        .frame(width: 560, height: 240)
        .background(Color(NSColor.windowBackgroundColor))

        let renderer = ImageRenderer(content: sampleView)
        renderer.scale = 2.0
        guard let baseImage = renderer.nsImage else {
            throw NSError(domain: "ControlForge.Showcase", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法渲染样图"])
        }

        let markups: [ImageMarkup] = [
            // 右侧电话号真实马赛克打码（避开上方标题文字，严密遮盖号码）
            ImageMarkup(tool: .mosaic, start: CGPoint(x: 0.53, y: 0.49), end: CGPoint(x: 0.89, y: 0.65)),
            // 左侧高亮红框精准贴合「导出报表按钮」
            ImageMarkup(tool: .rect, start: CGPoint(x: 0.035, y: 0.72), end: CGPoint(x: 0.27, y: 0.90)),
            // 指向按钮的红色箭头
            ImageMarkup(tool: .arrow, start: CGPoint(x: 0.45, y: 0.81), end: CGPoint(x: 0.285, y: 0.81)),
        ]

        let finalImage = AnnotationImageRenderer.render(
            sourceImage: baseImage,
            markups: markups,
            note: "这里导出按钮颜色改深一点更醒目，右边客户手机号已用马赛克一键遮掉。",
            style: .studioCard
        )

        guard let tiff = finalImage.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ControlForge.Showcase", code: 2, userInfo: [NSLocalizedDescriptionKey: "导出展示 PNG 失败"])
        }
        try png.write(to: url, options: .atomic)
    }

    private static func exportSwiftUIView<V: View>(_ view: V, size: CGSize, scale: CGFloat, to url: URL) throws {
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(size)
        renderer.scale = scale
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "ControlForge.Showcase", code: 3, userInfo: [NSLocalizedDescriptionKey: "渲染 SwiftUI 展示图失败"])
        }
        try png.write(to: url, options: .atomic)
    }
}
