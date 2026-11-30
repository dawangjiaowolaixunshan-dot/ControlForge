<p align="center">
  <img src="docs/app-icon.png" width="128" height="128" alt="控台 ControlForge 图标" />
</p>

<h1 align="center">控台（ControlForge）</h1>

<p align="center">
  基于 <strong>Rust 零依赖静态核心 + macOS 原生 SwiftUI / AppKit</strong> 的独立菜单栏控制中心。<br/>
  专治 macOS 原生控制中心录屏假死、状态不明与截屏动画延迟，集成<strong>免虚拟声卡系统内录、口播与涂鸦批注截图、离线秒识字、悬浮贴图与 AI Agent 素材篮</strong>。
</p>

<p align="center">
  <a href="https://github.com/dawangjiaowolaixunshan-dot/ControlForge/actions/workflows/ci.yml">
    <img alt="CI" src="https://github.com/dawangjiaowolaixunshan-dot/ControlForge/actions/workflows/ci.yml/badge.svg" />
  </a>
  <img alt="Version" src="https://img.shields.io/badge/Version-v0.4.0-blueviolet" />
  <img alt="Platform" src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon)-blue" />
  <img alt="Core" src="https://img.shields.io/badge/Core-Rust%20(Zero%20Deps)-orange" />
  <img alt="Idle CPU" src="https://img.shields.io/badge/Idle%20CPU-0.0%25-brightgreen" />
  <img alt="License" src="https://img.shields.io/badge/License-MIT-green" />
</p>

---

## 界面与效果预览

<table>
  <tr>
    <td align="center" width="44%">
      <img src="docs/showcase-panel.png" width="320" alt="控台原生毛玻璃主面板" /><br/>
      <sub><b>独立右上角原生控制面板</b>（含防卡死录屏、极速截屏、硬件开关与 AI Agent 素材篮）</sub>
    </td>
    <td align="center" width="56%">
      <img src="docs/showcase-voice-annotate.png" width="460" alt="口播批注 + 红框箭头马赛克一键成图效果" /><br/>
      <sub><b>口播批注 + 红框 / 箭头 / 马赛克打码一键出大片</b></sub>
    </td>
  </tr>
</table>

---

## 设计原则：轻巧克制，零后台常驻负担

- **极小体积**：完整原生应用主程序仅约 `2.7 MB`（压缩安装包约 `1.8 MB`），零浏览器内核、零第三方重型运行时。
- **零空闲开销**：后台巡检纯内存无外部子进程，实测空闲 CPU 占用 **`0.0%`**。
- **按需唤醒、用完即释放**：口播语音识别、离线文字识别（OCR）、涂鸦批注、悬浮贴图与系统声音内录仅在触发时运行，停用或关窗立刻释放麦克风与内存，绝不后台偷听。

---

## 核心特性

### 1. 防卡死受控录屏 + 免虚拟声卡系统内录（`v0.4.0` 升级）
- **免虚拟声卡内录电脑声音**：点亮「系统内录声」后自动切换至 macOS 原生 `ScreenCaptureKit` + `AVAssetWriter` 硬件加速管线，无需安装 BlackHole 等第三方虚拟声卡即可录制网页视频、会议对方人声与音乐（macOS 15+ 支持同步叠加麦克风双音轨）。
- **Rust 看门狗防假死**：普通录屏由 Rust 独立状态机每 250ms 真实核查进程存活，任何意外中断或权限拦截立刻同步归位；停止时优先优雅封存 `.mov`，超时自动强杀兜底。
- **刘海屏友好状态指示**：录制中顶部菜单栏变为醒目红点秒表，同时在屏幕右上角浮出可拖动的迷你红胶囊 **`● 00:15 ｜ 停止`**，菜单栏挤满也一眼看清、一点即停。
- **原生框选选区录屏**：自研半透明框选蒙版，彻底绕开易卡死的系统录屏工具条；选区录制期间附带不挡点击的淡红虚线范围框。
- **一键急救复位**：内置「急救复位」按钮与快捷键，可一键中止自身及苹果系统残留卡死的 `screencapture` / `screencaptureui` 进程。

### 2. 零动画极速截屏 + 口播与涂鸦批注 + 离线秒识字（`v0.4.0` 升级）
- **零动画极速截屏**：选区 / 全屏 / 窗口三模式，彻底绕开系统右下角浮动缩略图等待动画，松手瞬间落盘并自动写入剪贴板。
- **按键口播 + 涂鸦四件套批注（`⌥⇧V`）**：
  - 框选截图后弹出独立批注窗，可直接在图上拖拽绘制 **红框、红色箭头、真实像素马赛克打码（`CIPixellate` 遮蔽手机号/敏感信息）** 并支持逐笔撤销；
  - 点击「开始口播说话」调用 macOS 原生离线语音识别（`Speech`），实时将口播转为中文（支持手改），高清合成为 **「字幕批注条」** 或 **「大片渐变卡」**，一键保存复制、钉屏或送入 AI Agent 素材篮。
- **框选秒识字 · 离线 OCR（`⌥⇧O`）**：调用苹果原生 `Vision` 框架高精度离线识别简中 / 繁中 / 英文，框选屏幕任意不可复制的图片或弹窗，松手文字毫秒级进剪贴板，不产生冗余截图文件。
- **悬浮贴图置顶（Pin）**：最近文件里的任意截图或口播成品图可一键「钉」在屏幕最前，支持拖拽移动、鼠标滚轮丝滑缩放（`35% ~ 300%`）、右键调节透明度与双击关闭。

### 3. AI Agent 素材篮（零后台多模态交接桥）
- 在控台「最近文件」里一键将任意截图、口播批注图与录屏加入 **AI Agent 素材篮**，支持调整顺序与补充单条说明。
- 点击 **「打包并复制给 AI Agent」**，自动按序归档完整素材文件夹（含结构化 `manifest.json` 与 `素材清单.md`），并把一段标准通用上下文指令写入剪贴板——无论你使用哪一款 AI Agent，直接粘贴即可开展视频剪辑成片、图文教程撰写、需求整理或问题复现分析，同时让控台本身始终保持 `2.7 MB` 轻巧无负担。

### 4. 原生硬件控制与高频开关
- **声音控制**：CoreAudio 直连，支持输出设备（耳机/扬声器）秒切、音量滑块、一键静音、全局系统麦克风一键闭麦。
- **屏幕与外观**：主屏亮度调节（不支持软调的外接屏优雅提示）、深色 / 浅色模式一键切换。
- **系统开关**：无线网络（Wi-Fi）开关与当前热点头衔、蓝牙状态与一键开关、防息屏休眠（`caffeinate` 托管）、原生登录开机自启与录屏权限实时自检。

---

## 默认全局快捷键（8 组 · 设置页支持自由改键）

所有快捷键均通过 macOS 原生 Carbon 独占热键注册，**无需辅助功能权限**，并在设置页支持点击直接按新组合键修改与冲突检测：

| 默认快捷键 | 功能 |
| :--- | :--- |
| `Option + Shift + C` | 随时呼出 / 收起控台面板（智能锚定右上角，防刘海屏飘窗） |
| `Option + Shift + 4` | 极速选区截屏（零动画，落盘并自动复制剪贴板） |
| `Option + Shift + 3` | 极速全屏截屏 |
| `Option + Shift + V` | 口播与涂鸦批注截屏（红框 / 箭头 / 马赛克 + 说话出大片字幕） |
| `Option + Shift + O` | 框选秒识字（原生离线 OCR 提取中英文文字并自动复制） |
| `Option + Shift + 5` | 开始全屏录屏 / 录屏中再按直接停止并保存 |
| `Option + Shift + 6` | 选区录屏（拖框即录） / 录屏中再按直接停止并保存 |
| `Option + Shift + X` | 急救复位（清理所有卡死录屏进程） |

---

## 安装与使用

### 方式一：直接下载 Release（推荐）
1. 前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载 `ControlForge-v0.4.0-macos-arm64.zip` 并解压。
2. 将 `控台.app` 拖入 `/Applications` 或 `~/Applications` 后双击打开。
3. 若首次打开提示未签名开发者应用，可执行：
   ```sh
   xattr -cr ~/Applications/控台.app
   ```
4. 首次使用截屏、录屏或口播批注时，按系统弹窗或控台顶栏引导授予「录屏与系统录音」权限即可。

### 方式二：从源码一键编译安装

环境要求：macOS 14+（Apple Silicon）、Xcode Command Line Tools（含 Swift 5+）、Rust 工具链（`cargo` / `rustc`）。

```sh
# 1. 运行 Rust 核心单元测试（零外部依赖，离线秒编）
cargo test

# 2. 编译打包并安装到 ~/Applications/控台.app
# （若本机钥匙串存在自定义代码签名证书，可设 CONTROLFORGE_SIGN_IDENTITY 保持升级不掉权限）
./scripts/install-app.sh
```

---

## 架构概览

```text
ControlForge/
├── .github/workflows/ci.yml   # GitHub Actions macOS 自动测试与构建流水线
├── Cargo.toml                 # 零第三方依赖 Rust 核心静态库 (rlib + staticlib)
├── include/
│   └── controlforge_core.h    # C ABI 桥接头文件
├── src/
│   ├── lib.rs                 # FFI 导出与全局运行时
│   ├── recorder.rs            # 防卡死录屏状态机、看门狗巡检与急救强杀
│   ├── screenshot.rs          # 零动画极速截屏引擎
│   ├── system.rs              # 防休眠托管、Wi-Fi、深色模式、外部残留进程巡检
│   ├── config.rs              # 原子持久化配置与最近 20 条记录
│   ├── json.rs                # 零依赖安全 JSON 编解码
│   └── tests.rs               # 单元测试（状态机、崩溃恢复、僵尸进程强杀等）
├── app/
│   ├── ControlForgeApp.swift  # 菜单栏常驻、智能右上角独立面板与生命周期管理
│   ├── ControlPanelView.swift # 原生毛玻璃控制中心界面、素材篮与设置页
│   ├── FloatingSupport.swift  # 8 组多热键中心、自由改键器、录屏悬浮条与浮窗提示
│   ├── OcrAndPin.swift        # Vision 离线秒识字（OCR）与滚轮缩放悬浮贴图置顶
│   ├── VoiceAnnotator.swift   # 按需离线口播识别、红框/箭头/马赛克涂鸦与高清成图
│   ├── SystemAudioRecorder.swift # ScreenCaptureKit + AVAssetWriter 免虚拟声卡系统内录
│   ├── VideoBasket.swift      # AI Agent 素材篮打包器与通用多模态上下文指令生成
│   ├── ShowcaseRenderer.swift # README 展示图离屏渲染器
│   ├── RegionSelector.swift   # 选区录屏框选蒙版与纯穿透红虚线框
│   ├── RustBridge.swift       # Swift <-> Rust 状态桥接与独立并发队列
│   └── SystemHardware.swift   # CoreAudio / DisplayServices / IOBluetooth / SMAppService 直连
└── scripts/
    ├── make-icon.swift        # 矢量绘制应用图标脚本
    ├── build-app.sh           # 编译链接、固定证书自动识别与打包脚本
    └── install-app.sh         # 构建并安装到 ~/Applications/控台.app
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
