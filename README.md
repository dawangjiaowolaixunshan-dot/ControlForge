<p align="center">
  <img src="docs/app-icon.png" width="128" height="128" alt="控台 ControlForge 图标" />
</p>

<h1 align="center">控台（ControlForge）</h1>

<p align="center">
  基于 <strong>Rust 零依赖跨平台核心 + macOS 原生 SwiftUI / AppKit + Windows 原生 C# / WPF</strong> 的极轻桌面控制中心。<br/>
  专治系统录屏假死、状态不明与截屏动画延迟，集成<strong>免虚拟声卡系统内录、纯离线内容分析自动命名与批量整理、离线秒识字、口播涂鸦批注与 AI Agent 素材篮</strong>。
</p>

<p align="center">
  <a href="https://github.com/dawangjiaowolaixunshan-dot/ControlForge/actions/workflows/ci.yml">
    <img alt="CI" src="https://github.com/dawangjiaowolaixunshan-dot/ControlForge/actions/workflows/ci.yml/badge.svg" />
  </a>
  <img alt="Version" src="https://img.shields.io/badge/Version-v0.6.0-blueviolet" />
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon)-blue" />
  <img alt="Windows" src="https://img.shields.io/badge/Windows-10%202004%2B%20%2F%2011%20(x64)-0078D6" />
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

### 0. v0.6.0 架构与体验大跃迁（零后台唤醒 · 精准隐私护盾 · AI 神经桥 · 录屏大一统）
- **真 0 次后台空转唤醒 & 真多屏统一坐标**：Rust 看门狗改为 `Condvar` 条件变量挂起、Swift 定时器仅在面板展开或录屏中运行，空闲状态实现真正 0 Wakeups；全端引入统一多屏坐标映射，彻底根治外接副屏框选与内录偏移。
- **手术刀级「智能隐私护盾」（纯规则零大模型）**：Rust 分析器启用文字块宽度 `w` 自动拆分左右分栏，新增 9 类高危敏感项（手机号、身份证、银行卡 Luhn 校验、税号、API 密钥 `sk-`/`ghp_`/`AKIA`/`Bearer`、`.env` 密文值、内网 IP、邮箱、订单号）**子串级精准水平插值打码**，保留字段名不糊整行；3 秒浮条实时弹出「脱敏(N)」与「扫码」，批注窗支持马赛克 / 高斯模糊 / 密文黑条矢量可调图层。
- **AI Agent 零常驻神经桥（`--mcp` / `--cli` + 故事板拼图 + 硬链接秒导）**：双端可执行文件直接内置纯 Rust Stdio JSON-RPC 2.0 MCP Server（`--mcp`）与 CLI（`--cli`），平时零后台常驻；支持 Claude Code / Cursor / Codex / Antigravity 一键配置直连；素材篮持久化、APFS `clonefile`/硬链接 0ms 零空间秒导、脱敏安全交接模式、录屏自动生成带时间戳的**关键帧故事板拼图（Contact Sheet）**，以及一键合成 `Bug复现单.md`。
- **5,000 条离线屏幕记忆库 + 财务报销真一键出包**：突破 30 条上限，追加式 `history_index.jsonl` 实现全文 OCR 毫秒级检索；筛选发票/付款自动去重并统计总金额，一键导出 UTF-8 BOM `报销明细表.csv` 与按日期归档凭证包。
- **macOS 录屏大一统、视频轻浮条与原生极速视频工坊**：全模式收敛至 `ScreenCaptureKit` + `.mp4` 直出，单路 48kHz 立体声软限幅实时混音（彻底解决双音轨在微信/网页丢麦克风人声，macOS 14 同步以 `AVAudioEngine` 补麦），新增**无缝暂停/继续**、**点击波纹与快捷键回显**、可选**20 秒回放时光机（Replay Buffer）**；录屏结束右下角立即浮出带真实封面与时长的**视频轻浮条**（支持直接拖进微信/飞书、一键复制视频文件、转 GIF、无损去头尾），点击「编辑」即可打开零第三方依赖的**原生极速视频工坊**（胶片轴可视化裁剪、离线识别原声生成可编辑时间轴字幕、常驻解说条/片头标题卡、5 套大片圆角渐变背景包装、倍速、静音/音量增益、拖拽区域马赛克/黑条打码及高清 GIF 导出）；默认选区升级为多屏瞬时冻结万能框选（窗口自动吸附、9×9 放大镜与 `C` 键秒取色、八向微调、贴边分流工具栏与零临时文件直传 OCR）。
- **Windows 纯 WPF 交互闭环拉齐**：有状态流式重采样器（`ArrayPool` 零高频 GC 消除跨包咔哒声），零第三方依赖补齐 3 秒快捷浮条（缩略图拖出 + 智能脱敏）、置顶悬浮贴图、原生涂鸦/序号/马赛克批注窗、千条记忆库与财务报销汇总。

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

### 4. 纯离线内容分析命名 + 旧文件批量整理（`v0.5.0` 双端新增）
- **纯离线零大模型、零外传**：macOS 走原生 `Vision`、Windows 走原生 `Windows.Media.Ocr` 与共享 Rust 规则引擎（`src/analyzer.rs`），结合窗口上下文与带坐标字号打分，自动识别发票、付款/账单、订单、报错、聊天、代码/终端、表格、演示/文档等场景与画面内容日期，截屏/录屏秒存后在后台异步防重名改名（纯白/低置信画面保守保留原时间戳）。
- **旧文件批量整理与一键撤销**：支持对历史截图/录屏文件夹做安全单层流式扫描，实时切换 3 种命名风格（`日期在前` / `类型在前` / `优先内容日期`），批量改名后支持**一键逆序撤销**。

### 5. Windows 10/11 原生版首发（`v0.5.0` 新增）
- **零浏览器内核、零第三方重型包**：原生 C# + WPF + 共享 `controlforge_core.dll` 动态库，右下角圆角亚克力毛玻璃托盘控台（Win11 亚克力/圆角 + Win10 自动降级），支持图钉固定与失焦自动隐藏，空闲 CPU 占用保持 `0%`。
- **多屏异 DPI 极速截屏与窗口去阴影**：清单启用 `PerMonitorV2`，按虚拟桌面物理像素精准铺满透明蒙版，解决 `150% + 100%` 异缩放错位；窗口模式自动用 `DWMWA_EXTENDED_FRAME_BOUNDS` 剔除透明投影边框，无损 PNG 落盘并同步写入双格式剪贴板（微信/浏览器/Word 直接粘贴）。
- **防卡死录屏 + WASAPI 免虚拟声卡系统内录**：原生 Media Foundation H.264（硬编优先 + 微软软编自动兜底）封装 `.mp4`，WASAPI Loopback 直接内录系统声音并支持与麦克风实时单路立体声软限幅混音；内置 `4.5 秒` 停录收尾硬超时强杀与一键急救复位，选区穿透红框与悬浮停录红胶囊均启用 `WDA_EXCLUDEFROMCAPTURE` 防入镜。
- **离线 OCR、批量整理与双端同构素材篮**：内置 `Alt+Shift+O` 框选秒识字（缺失简体中文 OCR 语言包时一键跳转系统语言设置页引导安装）、Media Foundation 低频抽帧与 `8×8` MAD 静止帧去重，AI Agent 素材篮导出结构与 macOS 版 100% 兼容。

### 6. 录屏辅助开关（macOS）
- **防息屏休眠（`caffeinate` 托管）**：长录会议或演示时一键保持屏幕常亮，避免自动锁屏中断录制。
- **全局一键闭麦**：CoreAudio 直连系统输入麦克风，录屏前后随时一键静音/恢复。
- **原生登录自启与权限自检**：支持 macOS 登录自动启动与录屏权限状态实时提示。

---

## 默认全局快捷键（8 组 · 双端对照，设置页支持自由改键）

macOS 通过 Carbon、Windows 通过 Win32 `RegisterHotKey`（`MOD_NOREPEAT`）原生注册，均支持在设置页点击改键、内部冲突拦截与系统占用自动回退：

| 功能 | macOS 默认快捷键 | Windows 默认快捷键 | 说明 |
| :--- | :--- | :--- | :--- |
| 呼出 / 收起控台面板 | `Option + Shift + C` | `Alt + Shift + C` | macOS 右上角防刘海屏 / Windows 右下角贴任务栏 |
| 极速选区截屏 | `Option + Shift + 4` | `Alt + Shift + 4` | 零动画落盘并自动复制剪贴板（避开系统 `Win+Shift+S`） |
| 极速全屏截屏 | `Option + Shift + 3` | `Alt + Shift + 3` | 捕获鼠标所在显示器物理全屏 |
| 全屏录屏 / 停录 | `Option + Shift + 5` | `Alt + Shift + 5` | 开始全屏录屏 / 录屏中再按直接停止并保存 |
| 选区录屏 / 停录 | `Option + Shift + 6` | `Alt + Shift + 6` | 拖框即录，附带防入镜红框与悬浮停录胶囊 |
| 急救复位录屏 | `Option + Shift + X` | `Alt + Shift + X` | 强行终止卡死录屏并立即复位为空闲 |
| 框选秒识字（离线 OCR） | `Option + Shift + O` | `Alt + Shift + O` | 框选屏幕文字纯离线提取并直接进剪贴板 |
| 口播与涂鸦批注截屏 | `Option + Shift + V` | `Alt + Shift + V`（预留） | macOS 已支持红框/箭头/马赛克+口播；Windows 划入二期 |

---

## 安装与使用

### Windows 10 2004+ / Windows 11（x64）

#### 方式一：直接下载 Release（推荐）
前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 按需下载对应压缩包（均附带 `SHA256SUMS.txt` 校验）：
- **`ControlForge-win-x64-portable.zip`**（框架依赖轻量包，推荐已安装 `.NET 8 Desktop Runtime` 的电脑使用）；
- **`ControlForge-win-x64-standalone.zip`**（独立自包含便携包，零前置依赖，解压后直接双击 `ControlForge.exe` 即可运行）。

> **首次运行提示**：由于个人开源版暂未购买商业代码签名证书，首次双击从浏览器下载的 `ControlForge.exe` 时若出现 Windows Defender SmartScreen 蓝框提示，请点击 **「更多信息 → 仍要运行」**，并可先核对 `SHA256SUMS.txt` 校验值。

#### 方式二：从源码编译与测试
环境要求：Windows 10 2004 (Build 19041)+ / Windows 11、Rust MSVC 工具链（`x86_64-pc-windows-msvc`）、`.NET 8 SDK`。

```powershell
# 1. 运行 Rust 跨平台核心单元测试并编译动态库
cargo test --target x86_64-pc-windows-msvc
cargo build --release --target x86_64-pc-windows-msvc

# 2. 编译 WPF 方案并运行全部 C# 联调单元测试（MSBuild 自动拷贝 controlforge_core.dll）
dotnet build windows/ControlForge.sln -c Release
dotnet test windows/ControlForge.sln -c Release --no-build
```

### macOS 14+（Apple Silicon）

#### 方式一：直接下载 Release（推荐）
1. 前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载 `ControlForge-v0.5.0-macos-arm64.zip` 并解压。
2. 将 `控台.app` 拖入 `/Applications` 或 `~/Applications` 后双击打开。
3. 若首次打开提示未签名开发者应用，可执行：
   ```sh
   xattr -cr ~/Applications/控台.app
   ```
4. 首次使用截屏、录屏或口播批注时，按系统弹窗或控台顶栏引导授予「录屏与系统录音」权限即可。

#### 方式二：从源码一键编译安装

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
├── .github/workflows/ci.yml   # GitHub Actions 双端自动测试、双包打包与 Tag 自动发版
├── Cargo.toml                 # 零第三方依赖 Rust 跨平台核心 (rlib + staticlib + cdylib)
├── include/
│   └── controlforge_core.h    # C ABI 桥接头文件（双端共享状态与离线分析契约）
├── src/
│   ├── lib.rs                 # FFI 导出与全局运行时
│   ├── analyzer.rs            # 跨平台纯离线内容分析、10 类中文场景模板与命名引擎
│   ├── config.rs              # 双端原子持久化配置与最近 20 条记录
│   ├── json.rs                # 零依赖安全 JSON 编解码
│   ├── recorder.rs            # 录屏状态机、看门狗巡检与急救强杀
│   ├── platform/              # macOS / Windows / Fallback 条件编译平台隔离层
│   └── tests.rs               # 19 项跨平台 Rust 单元测试
├── app/                       # macOS 原生 SwiftUI + AppKit 界面与媒体/硬件管线
│   ├── CaptureAnalyzer.swift  # macOS Vision 离线分析、视频抽帧与 Spotlight 注释
│   ├── BatchOrganizerWindow.swift # 旧文件批量整理预览与一键撤销窗口
│   └── ...                    # 控台面板、系统内录、口播涂鸦批注、素材篮、热键等
├── windows/                   # Windows 原生 C# + WPF 工程（.NET 8，零第三方重型依赖）
│   ├── ControlForge.sln       # Visual Studio / dotnet 解决方案
│   ├── Directory.Build.props  # 统一目标框架与 controlforge_core.dll 自动探测
│   ├── ControlForge.App/      # WPF 主应用（Bridge / State / Services / Views）
│   └── ControlForge.Core.Tests/ # 20 组 C# 联调与业务无头单元测试
├── docs/
│   └── windows-port-plan.md   # Windows 原生版详细架构设计方案
└── scripts/
    ├── make-icon.swift        # 矢量绘制应用图标脚本
    ├── build-app.sh           # 编译链接、固定证书自动识别与打包脚本
    └── install-app.sh         # 构建并安装到 ~/Applications/控台.app
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
