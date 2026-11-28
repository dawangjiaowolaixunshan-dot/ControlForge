<p align="center">
  <img src="docs/app-icon.png" width="128" height="128" alt="控台 ControlForge 图标" />
</p>

<h1 align="center">控台（ControlForge）</h1>

<p align="center">
  基于 <strong>Rust 零依赖静态核心 + macOS 原生 SwiftUI / AppKit</strong> 的独立菜单栏控制中心。<br/>
  专治 macOS 原生控制中心录屏按钮假死、状态不明，以及截屏浮动缩略图延迟落盘。
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon)-blue" />
  <img alt="Core" src="https://img.shields.io/badge/Core-Rust%20(Zero%20Deps)-orange" />
  <img alt="UI" src="https://img.shields.io/badge/UI-Native%20SwiftUI%20%2F%20AppKit-0A84FF" />
  <img alt="License" src="https://img.shields.io/badge/License-MIT-green" />
</p>

---

## 为什么做这个工具？

macOS 原生右上角控制中心和系统截屏/录屏服务（`screencaptureui`）绑定在一起，日常使用中常遇到两个令人抓狂的问题：

1. **录屏状态脱节与按钮假死**：录制意外中断或退出后，菜单栏按钮变灰点不动，分不清到底还在不在录、也停不掉。
2. **截屏动画拖慢落盘**：默认右下角浮动缩略图会悬停数秒，动画消失前文件迟迟不落盘，想立刻粘贴发送总得干等。

**控台（ControlForge）** 用 Rust 重写底层状态机与进程看门狗，配合零浏览器内核的原生 SwiftUI / AppKit 界面，把高频系统控制、防卡死录屏与零动画极速截屏收进一个仅约 `2 MB` 的轻量独立应用中。

---

## 核心特性

### 1. 防卡死受控录屏（Rust 状态机 + 进程看门狗）
- **实时存活巡检**：Rust 后台线程每 250ms 真实核查录屏子进程状态，任何意外崩溃或权限拦截立刻同步状态，杜绝按钮假死。
- **刘海屏友好状态指示**：录制中顶部菜单栏变为醒目红点秒表，同时在屏幕右上角浮出可拖动的迷你红胶囊 **`● 00:15 ｜ 停止`**，菜单栏挤满也一眼看清、一点即停。
- **原生框选选区录屏**：自研半透明框选蒙版，彻底绕开易卡死的系统录屏工具条；选区录制期间附带不挡点击的淡红虚线范围框。
- **优雅封装 + 超时强杀兜底**：停止时先发 `SIGINT` 完整封存 `.mov` 文件，超时自动升级强杀。
- **一键急救复位**：内置「急救复位」按钮与快捷键，可一键强杀自身及苹果系统残留卡死的 `screencapture` / `screencaptureui` 进程。
- 支持同步收录麦克风与显示鼠标点击圆圈。

### 2. 零动画极速截屏（秒存 + 秒进剪贴板）
- 支持**选区截屏**、**全屏截屏**、**窗口截屏**三种模式。
- 彻底跳过系统右下角浮动缩略图等待动画，松手瞬间直接落盘并自动写入系统剪贴板，随手 `Command + V` 即可粘贴发送。

### 3. 原生硬件控制与高频开关
- **声音控制**：CoreAudio 直连，支持输出设备（耳机/扬声器）秒切、音量滑块、一键静音、全局系统麦克风一键闭麦。
- **屏幕与外观**：主屏亮度调节（不支持软调的外接屏优雅提示）、深色 / 浅色模式一键切换。
- **系统开关**：无线网络（Wi-Fi）开关与当前热点头衔、蓝牙状态与一键开关、防息屏休眠（`caffeinate` 托管，退出自动释放）。
- **权限自检与浮窗反馈**：内置 `CGPreflightScreenCaptureAccess` 权限实时状态检查，面板关闭时按下快捷键也在屏幕右上角给出轻量即时提示。
- **零空闲开销**：后台巡检纯内存零外部子进程，空闲 CPU 占用接近 `0.0%`，支持原生开机登录后自动启动。

---

## 默认全局快捷键（设置页支持自由改键）

所有快捷键均通过 macOS 原生 Carbon 独占热键注册，**无需辅助功能权限**，并在设置页支持点击直接按新组合键修改与冲突检测：

| 默认快捷键 | 功能 |
| :--- | :--- |
| `Option + Shift + C` | 随时呼出 / 收起控台面板（智能锚定右上角，防刘海屏飘窗） |
| `Option + Shift + 4` | 极速选区截屏（零动画，落盘并自动复制剪贴板） |
| `Option + Shift + 3` | 极速全屏截屏 |
| `Option + Shift + 5` | 开始全屏录屏 / 录屏中再按直接停止并保存 |
| `Option + Shift + 6` | 选区录屏（拖框即录） / 录屏中再按直接停止并保存 |
| `Option + Shift + X` | 急救复位（清理所有卡死录屏进程） |

---

## 安装与使用

### 方式一：直接下载 Release（推荐）
1. 前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载 `ControlForge-v0.2.0-macos-arm64.zip` 并解压。
2. 将 `控台.app` 拖入 `/Applications` 或 `~/Applications` 后双击打开。
3. 若首次打开提示未签名开发者应用，可在「系统设置 → 隐私与安全性」底部点击「仍要打开」，或执行：
   ```sh
   xattr -cr ~/Applications/控台.app
   ```
4. 首次使用截屏或录屏时，在「系统设置 → 隐私与安全性 → 录屏与系统录音」中勾选允许 **控台** 即可。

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
│   ├── ControlPanelView.swift # 原生毛玻璃控制中心界面与设置页
│   ├── FloatingSupport.swift  # 多热键中心、自定义改键器、录屏悬浮条与全局浮窗提示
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
