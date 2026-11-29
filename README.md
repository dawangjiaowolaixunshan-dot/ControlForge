<p align="center">
  <img src="docs/app-icon.png" width="128" height="128" alt="控台 ControlForge 图标" />
</p>

<h1 align="center">控台（ControlForge）</h1>

<p align="center">
  基于 <strong>Rust 零依赖静态核心 + macOS 原生 SwiftUI / AppKit</strong> 的独立菜单栏控制中心。<br/>
  专治 macOS 原生控制中心录屏按钮假死、状态不明与截屏动画延迟落盘，同时集成<strong>按需口播批注截图、离线秒识字、悬浮贴图与 AI 视频素材篮</strong>。
</p>

<p align="center">
  <img alt="Version" src="https://img.shields.io/badge/Version-v0.3.0-blueviolet" />
  <img alt="Platform" src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon)-blue" />
  <img alt="Core" src="https://img.shields.io/badge/Core-Rust%20(Zero%20Deps)-orange" />
  <img alt="Idle CPU" src="https://img.shields.io/badge/Idle%20CPU-0.0%25-brightgreen" />
  <img alt="License" src="https://img.shields.io/badge/License-MIT-green" />
</p>

---

## 设计原则：轻巧克制，零后台常驻负担

- **极小体积**：主程序仅约 `2 MB`（压缩安装包约 `1.5 MB`），无浏览器内核、无第三方重型运行时。
- **零空闲开销**：后台巡检纯内存无外部子进程，空闲 CPU 占用 **`0.0%`**。
- **按需唤醒、用完即释放**：口播语音识别、离线文字识别（OCR）、悬浮贴图均仅在用户主动触发时临时工作，停说或关窗立即释放麦克风与内存，绝不后台偷听。

---

## 核心特性

### 1. 防卡死受控录屏（Rust 状态机 + 进程看门狗）
- **实时存活巡检**：Rust 后台线程每 250ms 真实核查录屏子进程状态，任何意外崩溃或权限拦截立刻同步状态，彻底杜绝按钮假死。
- **刘海屏友好指示**：录制中顶部菜单栏变为醒目红点秒表，同时在屏幕右上角浮出可拖动的迷你红胶囊 **`● 00:15 ｜ 停止`**，菜单栏挤满也一眼看清、一点即停。
- **原生框选选区录屏**：自研半透明框选蒙版，彻底绕开易卡死的系统录屏工具条；选区录制期间附带不挡点击的淡红虚线范围框。
- **优雅封装 + 超时强杀兜底**：停止时先发 `SIGINT` 完整封存 `.mov` 视频，超时自动升级强杀。
- **一键急救复位**：内置「急救复位」按钮与快捷键，可一键强杀自身及苹果系统残留卡死的 `screencapture` / `screencaptureui` 进程。
- 支持同步收录麦克风与显示鼠标点击圆圈。

### 2. 零动画极速截屏 + 口播批注 + 离线秒识字（`v0.3.0` 升级）
- **零动画极速截屏**：选区 / 全屏 / 窗口三模式，彻底绕开系统右下角浮动缩略图等待动画，松手瞬间落盘并自动写入剪贴板。
- **按键口播批注截图（`⌥⇧V`）**：框选截图后弹出独立口播浮窗，点击「开始口播说话」调用 macOS 原生离线语音识别（`Speech`），自动把你的口播内容实时转为中文并合成为高清 **「字幕批注条」** 或 **「大片渐变卡」**，一键保存复制、钉屏或送入 AI 视频素材篮；停说/关窗瞬间彻底释放麦克风。
- **框选秒识字（离线 OCR，`⌥⇧O`）**：直接调用苹果原生 `Vision` 离线文字识别框架（简中 / 繁中 / 英文高精度），框选屏幕任意不可复制的图片或弹窗，松手文字毫秒级进剪贴板，不污染保存目录。
- **悬浮贴图置顶（Pin）**：最近文件里的任意截图或口播成品图可一键「钉」在屏幕最前，支持拖拽移动、鼠标滚轮丝滑缩放（`35% ~ 300%`）、右键调节透明度与双击关闭，关窗即释放内存。

### 3. AI 视频素材篮（零后台交接桥，`v0.3.0` 新增）
- 在控台「最近文件」里一键将任意截图、口播批注图与录屏加入 **AI 视频素材篮**，支持调整镜头顺序与补充镜头说明（口播批注自动带入字幕说明）。
- 点击 **「打包并复制给反重力 / Gemini 做视频」**，控台自动按序归档完整素材文件夹（含 `manifest.json` 与 `制片素材单.md`），并把可直接粘贴给 **Antigravity（反重力） / Gemini / 视频剪辑工作流** 的标准制片提示词写入剪贴板，既打通从屏幕采集到 AI 成片的流水线，又让控台本身继续保持 `2 MB` 极简轻巧。

### 4. 原生硬件控制与常用开关
- **声音控制**：CoreAudio 直连，支持输出设备（耳机/扬声器）秒切、音量滑块、一键静音、全局系统麦克风一键闭麦。
- **屏幕与外观**：主屏亮度调节（不支持软调的外接屏优雅提示）、深色 / 浅色模式一键切换。
- **系统开关**：无线网络（Wi-Fi）开关与当前热点头衔、蓝牙状态与一键开关、防息屏休眠（`caffeinate` 托管，退出自动释放）、原生登录开机自启。
- **权限自检与浮窗反馈**：内置 `CGPreflightScreenCaptureAccess` 实时自检，面板关闭时按下快捷键也在屏幕右上角给出轻量即时反馈。

---

## 默认全局快捷键（8 组 · 设置页支持自由改键）

所有快捷键均通过 macOS 原生 Carbon 独占热键注册，**无需辅助功能权限**，并在设置页支持点击直接按新组合键修改与冲突检测：

| 默认快捷键 | 功能 |
| :--- | :--- |
| `Option + Shift + C` | 随时呼出 / 收起控台面板（智能锚定右上角，防刘海屏飘窗） |
| `Option + Shift + 4` | 极速选区截屏（零动画，落盘并自动复制剪贴板） |
| `Option + Shift + 3` | 极速全屏截屏 |
| `Option + Shift + V` | 口播批注截屏（框选后按键说话，自动合成字幕批注图 / 大片卡） |
| `Option + Shift + O` | 框选秒识字（原生离线 OCR 提取中英文文字并自动复制） |
| `Option + Shift + 5` | 开始全屏录屏 / 录屏中再按直接停止并保存 |
| `Option + Shift + 6` | 选区录屏（拖框即录） / 录屏中再按直接停止并保存 |
| `Option + Shift + X` | 急救复位（清理所有卡死录屏进程） |

---

## 安装与使用

### 方式一：直接下载 Release（推荐）
1. 前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载 `ControlForge-v0.3.0-macos-arm64.zip` 并解压。
2. 将 `控台.app` 拖入 `/Applications` 或 `~/Applications` 后双击打开。
3. 若首次打开提示未签名开发者应用，可执行：
   ```sh
   xattr -cr ~/Applications/控台.app
   ```
4. 首次使用截屏、录屏或口播批注时，按系统弹窗或控台顶栏引导授予「录屏与系统录音」权限（口播批注按需申请麦克风与语音识别权限）即可。

### 方式二：从源码一键编译安装

环境要求：macOS 14+（Apple Silicon）、Xcode Command Line Tools（含 Swift 5+）、Rust 工具链（`cargo` / `rustc`）。

```sh
# 1. 运行 Rust 核心单元测试（零外部依赖，离线秒编）
cargo test

# 2. 编译打包并安装到 ~/Applications/控台.app
./scripts/install-app.sh
```

---

## 架构概览

```text
ControlForge/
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
│   ├── VoiceAnnotator.swift   # 按需离线口播语音识别与字幕条/大片渐变卡合成引擎
│   ├── VideoBasket.swift      # AI 视频素材篮打包器与反重力/Gemini 制片指令生成
│   ├── RegionSelector.swift   # 选区录屏框选蒙版与纯穿透红虚线框
│   ├── RustBridge.swift       # Swift <-> Rust 状态桥接与独立并发队列
│   └── SystemHardware.swift   # CoreAudio / DisplayServices / IOBluetooth / SMAppService 直连
└── scripts/
    ├── make-icon.swift        # 矢量绘制应用图标脚本
    ├── build-app.sh           # 编译链接打包脚本
    └── install-app.sh         # 构建并安装到 ~/Applications/控台.app
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
