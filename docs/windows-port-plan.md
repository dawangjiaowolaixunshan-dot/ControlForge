# 「控台（ControlForge）」Windows 原生版（路线 A）第一期详细设计方案

> 基线分支：`main` ｜ 基线提交：`5fb528b` ｜ 核心版本：`controlforge_core 0.4.0`
> 技术路线：**路线 A — C# + WPF（Windows 原生桌面层） + 共享 Rust 规则与状态核心（`controlforge_core.dll`）**

---

## 1. 定位、设计红线与目标平台

### 1.1 产品定位与工程原则

「控台（ControlForge）」Windows 原生版延续 macOS 版“极轻常驻、不卡死、离线隐私优先、直接服务 AI 工作流”的设计哲学，面向日常高频截屏、无死锁录屏（含系统内录）、离线识字与智能归档场景，提供原生级桌面体验。

### 1.2 目标平台与架构支持

| 维度 | 第一期（核心可用版）目标 | 后续兼容与演进 |
| --- | --- | --- |
| 操作系统 | **Windows 10 2004+（内部版本 Build 19041 及以上）**、**Windows 11** | 选择 19041 作为基线，因为 `Windows.Graphics.Capture`（Windows 图形捕获）的区域/显示器句柄捕获及无边框排除捕获接口 `WDA_EXCLUDEFROMCAPTURE` 在此版本起趋于成熟 |
| CPU 架构 | **x64（`x86_64-pc-windows-msvc` / `win-x64`）为主发行目标** | **arm64（`aarch64-pc-windows-msvc` / `win-arm64`）**：Rust 核心与 `.NET 8` WPF 均官方原生支持 Windows ARM64，第一期代码严禁硬编码 x64 内联汇编或非托管指针位宽假设，第二期可直接放开 CI（持续集成）交叉编译产出 `win-arm64` 包 |
| 运行时前提 | **.NET 8 Desktop Runtime**（Windows 桌面运行时）或独立打包模式二选一 | Windows 10/11 均自带 `Windows.Media.Ocr`（离线光学字符识别）与 `Media Foundation`（媒体基础框架），无需安装第三方编解码器包或虚拟声卡 |

### 1.3 四条不可逾越的设计红线

1. **纯离线零大模型**：不内嵌任何本地 LLM（大语言模型）/ VLM（视觉语言模型）权重文件，不向任何云端大模型或第三方 OCR（光学字符识别）接口发送屏幕图像与文字；内容分类、日期提取、标题打分与命名全部基于确定性规则引擎与系统原生离线识字完成。
2. **零浏览器内核**：严禁引入 Electron、WebView2、CEF 等任何 Chromium 浏览器内核；控制面板、悬浮停录胶囊、框选蒙版、消息浮窗与批量整理窗口全部由原生 **WPF（Windows Presentation Foundation，Windows 桌面展示框架）** 与 **Win32（Windows 32 位/64 位系统底层接口）** 绘制。
3. **空闲 CPU 0%**：空载驻留系统托盘时，绝不后台开启麦克风流，绝不轮询外部命令行子进程；状态变化依托系统消息（`WM_HOTKEY` 全局热键消息、窗口失焦事件、托盘点击）与极低频纯内存状态核对（仅在录屏进行中刷新秒表与 2.5 秒窗口上下文采样），空闲 CPU 占用趋近于 `0%`。
4. **macOS 现有构建零破坏原则**：当前仓库 `Cargo.toml`（14 行）、`include/controlforge_core.h`（63 行）、`.github/workflows/ci.yml`（32 行）、`scripts/build-app.sh`（108 行）及 `app/*.swift`（13 个文件）在任何跨平台改造中均必须保持向后兼容；macOS 端继续通过 `cargo test` 与 `./scripts/build-app.sh` 稳定编出 `target/控台.app` 并通过 `codesign --verify --strict` 严格签名校验。

### 1.4 体积与内存预算对比（`.NET 8` 框架依赖 vs 独立自包含）

由于 WPF 在 `.NET 8` 下尚不支持完全裁剪（Trimming）与 NativeAOT（原生提前编译），第一期围绕两种标准发布形态制定如下预算：

| 对比维度 | 形态 A：框架依赖小包（Framework-Dependent，推荐默认） | 形态 B：独立自包含版（Self-Contained） |
| --- | --- | --- |
| 压缩包体积（含 `controlforge_core.dll`） | **约 15 MB ～ 25 MB**（其中 Rust 动态库约 1.5 ～ 3 MB） | **约 65 MB ～ 85 MB**（含完整 `.NET 8` CLR 运行时与 WPF 原生库） |
| 解压后磁盘占用 | **约 35 MB ～ 50 MB** | **约 150 MB ～ 180 MB**（单文件模式运行时首次需解包或映射，仍占约同等体量） |
| 用户端前提 | 需本机已装 `.NET 8 Desktop Runtime`（未安装时系统弹窗或引导一键安装） | 零前置依赖，解压即点即用 |
| 空闲托盘常驻内存（Working Set） | **35 MB ～ 55 MB** | **40 MB ～ 60 MB** |
| 录屏 / 批量整理峰值内存 | **90 MB ～ 160 MB**（单帧图像与采样缓冲及时释放） | **95 MB ～ 170 MB** |
| 杀毒软件与 SmartScreen 风险 | 较小文件面，误报率相对更低 | 单文件自解压壳易引发部分杀软启发式扫描，建议以常规目录 Zip 发布 |

---

## 2. 整体架构与双端共享边界

### 2.1 双端共享与分层架构图

```mermaid
flowchart TD
    subgraph SharedRust["共享 Rust 核心层 (controlforge_core)"]
        CFG["配置与历史持久层 (src/config.rs: AppConfig / CaptureRecord / StateStore)"]
        JSON["零依赖 JSON 编解码 (src/json.rs)"]
        ANALYZER["跨平台规则分析引擎 (由 CaptureAnalyzer.swift 纯规则下沉)"]
        SM["录屏状态机与路径工具 (src/recorder.rs 状态枚举与 unique_file_path)"]
    end

    subgraph MacPlatform["macOS 原生层 (零破坏保留)"]
        MAC_SYS["macOS 系统接口层 (src/screenshot.rs / src/system.rs / 子进程录屏)"]
        MAC_UI["SwiftUI + AppKit 控制面板与硬件/Media 管线 (app/*.swift)"]
        MAC_SYS --> CFG
        MAC_UI -->|"C ABI 静态链接 (libcontrolforge_core.a)"| MAC_SYS
        MAC_UI -.->|"一期保持现行 Swift 分析器，后续渐进切换"| ANALYZER
    end

    subgraph WinPlatform["Windows 原生层 (C# + WPF, 第一期目标)"]
        WIN_BRIDGE["P/Invoke 互操作层 (RustBridge.cs / SafeUtf8Ptr)"]
        WIN_UI["WPF 托盘常驻 + 毛玻璃控制面板 + 浮窗 + 批量整理窗"]
        WIN_HOTKEY["Win32 RegisterHotKey 全局热键 (8组映射)"]
        WIN_CAP["DXGI/WGC 截屏 + 异DPI自绘选区蒙版"]
        WIN_REC["WGC + Media Foundation H.264 + WASAPI 系统内录/录麦"]
        WIN_OCR["Windows.Media.Ocr + Win32 窗口上下文 + MF 抽帧去重"]
        WIN_BASKET["AI Agent 素材篮导出 (manifest.json / 素材清单.md)"]

        WIN_UI --> WIN_BRIDGE
        WIN_HOTKEY --> WIN_UI
        WIN_CAP --> WIN_BRIDGE
        WIN_REC --> WIN_BRIDGE
        WIN_OCR --> WIN_BRIDGE
        WIN_BASKET --> WIN_UI
    end

    WIN_BRIDGE -->|"C ABI 动态库 (controlforge_core.dll)"| CFG
    WIN_BRIDGE -->|"cf_analyze_text_layout_json"| ANALYZER
    WIN_BRIDGE --> JSON
    WIN_BRIDGE --> SM
```

### 2.2 仓库现有文件逐项核查与四层归属对照表

基于基线提交 `5fb528b` 真实代码核查，当前仓库共含 Rust 源码 `7` 个文件（`2,489` 行）、Swift 源码 `13` 个文件（`9,045` 行）及构建契约文件（`235` 行），总计 `11,769` 行。四层归属划分如下：

#### 第一层：直接共享的 Rust 公共层（`src/` 已有代码经条件编译整理后双端复用）

| 现有文件 | 真实行数 | 现状与可复用核心符号 | Windows 改造要点 |
| --- | --- | --- | --- |
| `src/json.rs` | 309 行 | `JsonValue`、`parse_json`、`json_str`、`json_opt_str`、`json_opt_u64`、`json_opt_u32` | **100% 直接复用**，纯内存 UTF-8 解析与转义，零平台依赖；为新分析接口补齐 `f64` 浮点解析/输出辅助函数即可 |
| `src/config.rs` | 326 行 | `AppConfig`（9 字段）、`CaptureRecord`（12 字段）、`StateStore`、`is_valid_naming_style`、`expand_tilde` | **核心直接复用**；仅将 `StateStore::load_default()` 中的路径与 `user_home_dir()` 按 `#[cfg(target_os = "windows")]` 指向 `%LOCALAPPDATA%\ControlForge\state.json` 与 `USERPROFILE`，并将默认媒体目录设为 `Pictures\ControlForge` 与 `Videos\ControlForge` |
| `src/recorder.rs` | 585 行 | `RecorderPhase`、`CaptureRect`、`RecorderStateSnapshot`、`RecordingFinishOutcome`、`unique_file_path` | **状态数据结构与路径去重直接复用**；将 `/usr/sbin/screencapture` 子进程启动与 POSIX `kill(SIGINT/SIGTERM/SIGKILL)` 收尾抽离至 macOS 条件编译模块 |
| `src/lib.rs` | 502 行 | `Runtime`、`into_c_string`、`cf_init`、`cf_shutdown`、`cf_string_free`、`cf_get_light_snapshot`、`cf_register_capture_record`、`cf_update_config`、`cf_clear_history`、`cf_update_capture_metadata` | **FFI（外部函数接口）骨架直接复用**；非通用系统控制函数（Wi-Fi/深色模式/防休眠等）在 Windows 端由 C# 直接调原生 Win32/WinRT，Rust 侧对 `cf_get_snapshot` 等做条件编译适配 |
| `src/tests.rs` | 325 行 | `json_roundtrip_handles_chinese_and_escapes`、`state_store_persists_config_and_history_atomically` 及状态机测试 | 保留全部现有单测，并为 Windows 路径与新增规则分析引擎补充跨平台 `cargo test` 用例 |

#### 第二层：建议从 `CaptureAnalyzer.swift` 下沉到 Rust 的纯文本/规则分析引擎

`app/CaptureAnalyzer.swift` 共 `2,068` 行，其中与苹果系统框架无关、纯算法逻辑占比约 **60%（约 1,250 行）**。建议在 Rust 中新增 `src/analyzer.rs` 承载以下确定性规则引擎，由 Windows 端第一期直接调用：

1. **行聚类与版面过滤**：对应 `isSystemChromeBlock`（过滤顶部 4% 状态栏与底部 3% 导航杂字）、`buildLogicalRows`（基于归一化坐标 `midY` 与 `minX` 合并同行文本块）、`isNoiseLine` 与 `noiseWordBlacklist`（过滤 64 个常见中英文按钮词、纯数字/电量/独立时钟、无语义符号行）。
2. **双轨内容日期提取**：对应 `extractContentDate`、`maskNonDateNumbers`（屏蔽版本号、分辨率 `1920x1080`、IP 地址、9 位以上长数字串）、`parseDateFromFilename`（4 套文件名时间戳正则）及加权/降权词表（如“开票日期 +85”、“付款时间 +80”、“copyright/成立时间/ICP -120”）。
3. **10 类中文场景分类与标题打分**：对应 `classifyAndExtractTitle` 与子提取器——发票（`extractInvoiceTitle` + `shortenCompanyName`）、付款/账单（`extractPaymentTitle`）、订单（`extractOrderTitle`）、报错（`detectErrorHeadline`）、聊天（`extractChatPeer`）、代码/终端（`extractCodeFilename`）、二维码、表格/报表、演示/文档/网页、`bestScoredTitle`（字高比、上半区加权、3~24 字黄金长度、多标点惩罚）。
4. **跨帧投票聚合与命名格式化**：对应 `analyzeVideoFile` 中的加权投票聚合算法（`categoryScores` / `titleScores` / `dateScores`）、`CaptureNameFormatter`（`sanitizeTitle`、`date_first` / `kind_first` / `content_date_first` 三种风格生成），以及 `renameConfidenceThreshold = 0.35` 阈值判定。

> **双端演进诚实说明**：macOS 端 `app/CaptureAnalyzer.swift` 目前高度稳定且深度耦合 Apple `Vision` 与 `NSDataDetector`，因此 **第一期不强迫重写或替换 macOS 端的 Swift 分析器**。先在 Rust 实现等价规则库供 Windows 端复用并通过跨平台单测校验规则一致性；待 Windows 端落地验证后，macOS 端可在后续版本中逐步切向同一份 Rust 规则库，最终实现“一处改规则、双端同步生效”。

#### 第三层：macOS 专属层（保持原样，仅做条件编译隔离）

| 现有文件 | 真实行数 | 专属职责与处理方式 |
| --- | --- | --- |
| `src/screenshot.rs` | 106 行 | 调用 `/usr/sbin/screencapture` 执行 macOS 截屏；加上 `#[cfg(target_os = "macos")]` 隔离 |
| `src/system.rs` | 336 行 | `localtime_r`、`caffeinate`、`networksetup`、`defaults`/`osascript`、`pgrep`/`kill`；拆分为 macOS 专属实现，时间工具提供 Windows `SystemTime` / Win32 跨平台实现 |
| `app/SystemAudioRecorder.swift` | 344 行 | `ScreenCaptureKit` + `AVAssetWriter` 免虚拟声卡系统内录 |
| `app/SystemHardware.swift` | 435 行 | `CoreAudio`、`DisplayServices`/IOKit 亮度、蓝牙、开机自启、`NSPasteboard` |
| `app/RegionSelector.swift` | 259 行 | `AppKit` 透明全屏选区框选蒙版 |
| `app/OcrAndPin.swift` | 321 行 | `Vision` 离线 OCR 与 `PinnedImageManager` 悬浮贴图 |
| `app/VoiceAnnotator.swift` | 879 行 | `SFSpeechRecognizer` 口播字幕与红框/箭头/马赛克涂鸦批注（Windows 端划入第二期） |
| `app/ControlForgeApp.swift` | 361 行 | `NSApplication`、`NSStatusItem` 菜单栏与全局事件监听 |
| `app/ControlPanelView.swift` | 1,323 行 | `SwiftUI` 控制面板与设置页 |
| `app/RustBridge.swift` | 1,571 行 | Swift 状态存储 `ControlCenterStore`、轮询调度与 C ABI 桥接 |
| `app/BatchOrganizerWindow.swift` | 484 行 | `SwiftUI` + `NSOpenPanel` 批量整理预览窗口 |
| `app/FloatingSupport.swift` | 629 行 | `Carbon` 8 组全局快捷键中心、`RecordingHUDController`、`FeedbackHUDController` |
| `app/VideoBasket.swift` | 164 行 | AI Agent 素材篮打包导出器（`manifest.json` 与 `素材清单.md`） |
| `app/ShowcaseRenderer.swift` | 207 行 | `--render-showcase` README 预览图无头渲染器 |

#### 第四层：Windows `C# + WPF` 专属层（第一期新建）

包括托盘与毛玻璃控台界面、`RegisterHotKey` 全局热键中心、`PerMonitorV2` 多屏框选与 `DXGI`/`WGC` 极速截屏、`WGC + Media Foundation + WASAPI Loopback` 录屏与内录引擎、`Windows.Media.Ocr` 识字与 `Win32` 窗口上下文采集、`Media Foundation` 视频抽帧与 `8×8` MAD 去重、批量整理预览窗口、AI Agent 素材篮导出器，以及 `P/Invoke` 薄桥接层。

---

## 3. 目录结构规划（同仓渐进改造）

### 3.1 仓库与工程组织模式选型对比

#### 选型一：同仓库（Monorepo） vs 独立新仓库

| 维度 | 同仓库（主仓下设 `windows/` 目录）— **推荐** | 独立新仓库 |
| --- | --- | --- |
| Rust 核心共享成本 | 直接引用根目录 `Cargo.toml` 源码编译，零 Git 子模块或私有 Crate 同步麻烦 | 需维护 Git Submodule 或双仓发版，规则修改易滞后 |
| 数据契约一致性 | `state.json`、`manifest.json`、C ABI 契约在同一提交中原子变更与评审 | 容易出现双端字段漂移 |
| CI 联动构建 | 单次 Push 即可触发 macOS + Windows 双平台矩阵测试与 Release 归档 | 需跨仓触发打包与对齐版本号 |
| macOS 开发干扰 | 通过目录隔离与条件编译，macOS 开发者仅需关注 `app/` 与 macOS CI | 零干扰，但后期共享维护成本翻倍 |

#### 选型二：单仓 `#[cfg(target_os)]` vs Cargo Workspace（多包工作区）

- **第一期推荐：同仓单 `Cargo.toml` + `#[cfg(target_os)]` 渐进拆分**。原因：保持根目录 `Cargo.toml` 包名 `controlforge_core` 与产物路径 `target/release/libcontrolforge_core.a` 完全不变，现有 `scripts/build-app.sh` 与 `.github/workflows/ci.yml` **一行不用改**即可继续运行；仅在施工时将 `crate-type` 扩展为 `["rlib", "staticlib", "cdylib"]`（macOS 忽略或仅链接 `staticlib`，Windows 使用 `controlforge_core.dll`），并将平台相关系统调用分别放入 `src/platform/macos.rs` 与 `src/platform/windows.rs`。
- **中长期演进**：当双端均切向 Rust 规则核心且需要为 CLI 或测试工具单独引用分析器时，再平滑重构为 Cargo Workspace（拆出 `crates/cf_analyzer` 纯规则库 + `crates/cf_core` FFI 壳）。

### 3.2 推荐目录树与文件职责

```text
重写所有控制/
├── Cargo.toml                          # 保持单包名 controlforge_core；施工时新增 cdylib 产物类型
├── include/
│   └── controlforge_core.h             # 保留 macOS 既有 18 个 C ABI，后续追加跨平台分析与状态机声明
├── src/
│   ├── lib.rs                          # 统一 C ABI 导出入口与运行时调度
│   ├── config.rs                       # AppConfig / CaptureRecord / StateStore（跨平台路径适配）
│   ├── json.rs                         # 零依赖 JSON 解析与序列化（补充浮点支持）
│   ├── analyzer.rs                     # [新增] 下沉自 CaptureAnalyzer.swift 的纯规则分析与命名引擎
│   ├── recorder.rs                     # 录屏状态机、CaptureRect、unique_file_path
│   ├── platform/
│   │   ├── mod.rs                      # [新增] 平台抽象边界
│   │   ├── macos.rs                    # [迁移自 screenshot.rs / system.rs] macOS 专属实现
│   │   └── windows.rs                  # [新增] Windows 本地时间、路径与轻量化辅助
│   └── tests.rs                        # 跨平台单元测试（配置/JSON/状态机/规则分析器）
├── app/                                # macOS 专属 Swift 源码（第一期零改动）
├── scripts/                            # macOS 构建与安装脚本（零改动）
├── docs/
│   └── windows-port-plan.md            # 本设计方案文档
└── windows/                            # [新增] Windows 原生版工程根目录
    ├── ControlForge.sln                # Visual Studio / dotnet 解决方案文件
    ├── Directory.Build.props           # 统一 .NET 8 目标框架、Win10 SDK 版本与警告级别
    ├── ControlForge.App/
    │   ├── ControlForge.App.csproj     # net8.0-windows10.0.19041.0，启用 WPF + WinRT API
    │   ├── app.manifest                # 声明 PerMonitorV2 DPI 感知与 Windows 10/11 兼容性 GUID
    │   ├── App.xaml / App.xaml.cs      # 应用生命周期、单实例互斥锁、全局异常兜底、托盘初始化
    │   ├── Bridge/
    │   │   ├── NativeMethods.cs        # controlforge_core.dll P/Invoke 声明与安全 UTF-8 封送封装
    │   │   ├── Win32Interop.cs         # DwmSetWindowAttribute / RegisterHotKey / EnumWindows 等 Win32 声明
    │   │   └── CoreModels.cs           # 与 Rust state.json 及分析结果 1:1 对应的 C# 数据模型
    │   ├── State/
    │   │   └── ControlCenterStore.cs   # 全局 Observable 状态仓储、队列隔离调度与轻量巡检
    │   ├── Services/
    │   │   ├── TrayService.cs          # 系统托盘图标、左键呼出面板、右键菜单
    │   │   ├── HotKeyService.cs        # RegisterHotKey 8 组热键管理、冲突检测与自由改键
    │   │   ├── WindowContextService.cs # Win32 前台/选区最大重叠窗口标题采集与 2.5s 采样器
    │   │   ├── ScreenshotService.cs    # DXGI/WGC + GDI 兜底截屏、窗口外框剔除、PNG 落盘与剪贴板写入
    │   │   ├── RecordingService.cs     # WGC 视频捕获 + Media Foundation H.264 + WASAPI 双音轨 + 看门狗
    │   │   ├── OcrAnalysisService.cs   # Windows.Media.Ocr 语言包检测、MF 抽帧、MAD 去重与异步改名
    │   │   ├── BatchOrganizerService.cs# 旧文件单层扫描、流式分析、防重名改名与一键撤销引擎
    │   │   └── VideoBasketExporter.cs  # AI Agent 素材篮导出（manifest.json 与 素材清单.md）
    │   └── Views/
    │       ├── ControlPanelWindow.xaml(.cs)   # 右下角毛玻璃主控面板与设置页
    │       ├── RegionOverlayWindow.xaml(.cs)  # 跨多屏异 DPI 自绘透明框选蒙版（截屏/录屏/OCR 共用）
    │       ├── RecordingHudWindow.xaml(.cs)   # 悬浮停录红胶囊与红框边界提示窗
    │       ├── FeedbackHudWindow.xaml(.cs)    # 右上/右下角轻量状态提示浮窗
    │       └── BatchOrganizerWindow.xaml(.cs) # 旧文件批量整理预览与撤销独立窗口
    └── ControlForge.Core.Tests/
        ├── ControlForge.Core.Tests.csproj     # xUnit / MSTest 单元测试项目
        ├── NativeBridgeTests.cs               # P/Invoke 内存释放、JSON 往返、规则分析联调测试
        └── BasketAndNamingTests.cs            # 素材篮格式校验、批量改名与撤销安全性测试
```

---

## 4. Rust ↔ C# 跨语言桥接（`P/Invoke`）与数据契约

### 4.1 动态库导出与内存安全约定

1. **导出产物与调用约定**：Windows 构建产出 `controlforge_core.dll`（`cdylib` 动态链接库），置于 `ControlForge.App.exe` 同级目录。所有导出函数使用 `#[no_mangle] pub extern "C"`，在 `win-x64`（及 `win-arm64`）上对应标准 C 调用约定（C# `[DllImport("controlforge_core", CallingConvention = CallingConvention.Cdecl)]`）。
2. **UTF-8 字符串双向封送**：
   - **C# → Rust**：参数声明为 `[MarshalAs(UnmanagedType.LPUTF8Str)] string?`，传入以 `\0` 结尾的 UTF-8 字节流；可选字符串传 `null` 时 Rust 侧按 `ptr.is_null()` 处理。
   - **Rust → C#**：Rust 通过 `CString::into_raw()` 分配堆内存并返回 `IntPtr`（`*mut c_char`）。C# 侧统一封装安全读取器 `CallRustJson(...)`，通过 `Marshal.PtrToStringUTF8(ptr)` 拷贝为托管 `string` 后，**在 `finally` 块中无条件调用 `cf_string_free(ptr)` 交还给 Rust 分配器释放**。严禁 C# 侧调用 `Marshal.FreeHGlobal` 或 `CoTaskMemFree`，彻底杜绝跨堆释放崩溃。

### 4.2 第一期 C ABI 导出函数清单

#### A. 复用既有接口（来自 `include/controlforge_core.h`，保持签名兼容）

| C 函数名 | Windows 端定位 | 说明 |
| --- | --- | --- |
| `cf_init()` / `cf_shutdown()` | 生命周期初始化与退出清理 | 加载 `%LOCALAPPDATA%\ControlForge\state.json`，退出时收尾状态 |
| `cf_string_free(char *ptr)` | 内存安全释放 | 释放所有 Rust 返回的 UTF-8 JSON 字符串 |
| `cf_get_snapshot()` | 完整状态快照 | Windows 端返回 `config`、`history` 及托管录屏状态（不触发 macOS 子进程） |
| `cf_get_light_snapshot()` | 轻量状态快照 | 零外部子进程纯内存读取配置与最近历史 |
| `cf_register_capture_record(kind, mode, path, duration_secs)` | 登记捕获产物 | 截屏落盘或 WGC 停录完成后立即登记到 `history` 并落盘 `state.json` |
| `cf_update_config(config_json)` | 局部/整包更新配置 | 解析 JSON 补丁、校验 `naming_style` 并原子写入 `state.json` |
| `cf_clear_history()` | 清空最近记录 | 清空 `history` 数组并保存 |
| `cf_update_capture_metadata(...)` | 更新分析元数据与新路径 | 异步 OCR/分析改名或批量整理/撤销后同步更新 `path`、`size_bytes` 及 5 项分析字段 |

> 注：macOS 专属的 `cf_take_screenshot`、`cf_start_recording_*`、`cf_stop_recording`、`cf_set_wifi_enabled`、`cf_set_dark_mode`、`cf_set_keep_awake` 在 `#[cfg(target_os = "windows")]` 下可保留桩函数（返回统一提示 JSON 表示该能力由 Windows 原生服务执行）或按编译目标区分头文件声明，确保链接期与 ABI 干净清晰。

#### B. 第一期新增核心接口（服务离线分析与跨帧聚合）

| 新增 C 函数名 | 输入 / 输出 | 职责说明 |
| --- | --- | --- |
| `cf_analyze_text_layout_json(const char *input_json)` | 输入单帧/单图 OCR 版面 JSON；返回分析结果 JSON | 执行系统杂边过滤、行聚类、噪声剔除、双轨日期提取、10 类中文场景识别、标题打分与建议文件名生成 |
| `cf_analyze_video_frames_json(const char *input_json)` | 输入多帧（经 MF 抽帧与 MAD 去重后的）OCR 版面及权重列表 JSON；返回跨帧投票聚合结果 JSON | 聚合 `categoryScores`、`titleScores`、`dateScores`，结合 `RecordingContextTracker` 上下文兜底并生成最终建议文件名 |
| `cf_format_capture_filename_json(const char *input_json)` | 输入已有的 `CaptureAnalysisResult` + 原文件名 + 目标 `naming_style`；返回建议文件名 JSON | 供批量整理窗口实时切换 3 种命名格式时瞬时重算建议文件名，避免重复做 OCR |

### 4.3 `cf_analyze_text_layout_json` 数据契约与 JSON 示例

Windows `Windows.Media.Ocr` 输出每个单词/行的像素包围盒（左上角为原点），C# 桥接层需按图像宽高归一化为 `0.0 ~ 1.0`；为与已有 `CaptureAnalyzer.swift` 坐标系（`y` 自底向上）及算法阈值（顶部状态栏 `minY > 0.955`）无缝对齐，约定由 C# 在序列化前将归一化坐标统一转换为 **左下角为原点**（`normY_bottom = 1.0 - (pixelBottom / imageHeight)`），并在文档与结构体注释中明确标注。

**输入 JSON 示例（C# → Rust）：**

```json
{
  "source_kind": "screenshot",
  "original_filename": "截屏_20261207_143012.png",
  "captured_epoch": 1796653812,
  "naming_style": "date_first",
  "context": {
    "app_name": "Chrome",
    "window_title": "电子发票报销单 - 企业财务平台"
  },
  "spoken_note": null,
  "image_stats": {
    "width": 1920,
    "height": 1080,
    "grayscale_stddev": 42.6
  },
  "blocks": [
    {
      "text": "浙江增值税电子普通发票",
      "x": 0.31,
      "y": 0.84,
      "w": 0.38,
      "h": 0.045,
      "confidence": 0.96
    },
    {
      "text": "开票日期：2026年11月28日",
      "x": 0.62,
      "y": 0.77,
      "w": 0.25,
      "h": 0.025,
      "confidence": 0.94
    },
    {
      "text": "名称：阿里云计算有限公司",
      "x": 0.14,
      "y": 0.34,
      "w": 0.30,
      "h": 0.024,
      "confidence": 0.92
    },
    {
      "text": "价税合计（小写）¥398.00",
      "x": 0.64,
      "y": 0.39,
      "w": 0.22,
      "h": 0.026,
      "confidence": 0.95
    }
  ]
}
```

**输出 JSON 示例（Rust → C#）：**

```json
{
  "ok": true,
  "category": "发票",
  "display_title": "阿里云_398元",
  "content_date": "2026-11-28",
  "app_name": "Chrome",
  "window_title": "电子发票报销单 - 企业财务平台",
  "summary": "浙江增值税电子普通发票 | 开票日期：2026年11月28日",
  "confidence": 0.90,
  "should_rename": true,
  "suggested_filename": "2026-12-07_1430_发票_阿里云_398元.png"
}
```

### 4.4 跨端配置与历史文件一致性契约

| 项目 | macOS 现状（`src/config.rs`） | Windows 第一期约定 | 兼容性说明 |
| --- | --- | --- | --- |
| 状态文件路径 | `~/Library/Application Support/ControlForge/state.json` | `%LOCALAPPDATA%\ControlForge\state.json` | 同一份 JSON Schema，支持跨设备迁移配置与历史字段 |
| 默认截屏目录 | `~/Pictures/ControlForge` | `%USERPROFILE%\Pictures\ControlForge` | 使用 Windows `KnownFolders`（图片库）标准路径 |
| 默认录屏目录 | `~/Movies/ControlForge` | `%USERPROFILE%\Videos\ControlForge` | 对齐 Windows 标准视频库目录名 `Videos` |
| `AppConfig` 字段 | `screenshot_dir`, `recording_dir`, `auto_copy_screenshot`, `record_microphone`, `record_system_audio`, `show_clicks_in_recording`, `auto_analyze_capture`, `rename_analyzed_files`, `naming_style` | **完全一致（9 个字段）** | 可选值 `naming_style` 同为 `date_first` / `kind_first` / `content_date_first` |
| `CaptureRecord` 字段 | `id`, `kind`, `mode`, `path`, `created_at_epoch`, `size_bytes`, `duration_secs`, `display_title`, `content_date`, `category`, `app_name`, `summary` | **完全一致（12 个字段）** | 保持原子落盘（先写 `.json.tmp` 再替换 `state.json`；Windows 下 `std::fs::rename` 已支持同卷覆盖或先删除/ReplaceFileW 兜底） |
| 快捷键持久化 | macOS `UserDefaults`（`ControlForge.HotKeyBindings.v1`） | 独立文件 `%LOCALAPPDATA%\ControlForge\hotkeys.json` | 因 Win32 虚拟键码（`VK_*`）与 macOS Carbon 键码（`kVK_*`）天然异构，独立保存以免混淆 |

---

## 5. 第一期（核心可用版）功能逐项技术设计

### 5.1 托盘常驻 + 右下角毛玻璃控制面板

1. **系统托盘服务（`TrayService`）**：
   - 使用轻量化托盘封装（基于 `Shell_NotifyIconW` 或轻量 WPF 托盘组件，不引入臃肿第三方套件），常驻通知区域。
   - **状态图标动态反馈**：空闲时显示控台主图标；录屏中切换为红色录制圆点图标并在悬停提示（Tooltip）实时显示已录时长；刚截屏/复制完成时短暂更新提示气泡文本。
   - **交互方式**：左键单击直接呼出或收起右下角控制面板；右键弹出精简原生菜单（打开控台、选区截屏、全屏/选区录屏、急救复位录屏、批量整理旧文件、退出）。
2. **右下角贴边定位与显隐逻辑**：
   - 获取主屏幕或鼠标所在屏幕的工作区边界 `SystemParameters.WorkArea`（自动扣除底部/侧边任务栏高度与 DPI 缩放系数），面板紧贴右下角对齐（留 `12px` 逻辑边距）。
   - 保留顶栏“图钉固定（`isPinned`）”按钮：未固定时点击面板外部区域（`Window.Deactivated`）或按下 `Esc` 自动隐藏；固定后持续停留在右下角方便连续操作。
3. **毛玻璃背景与系统版本降级**：
   - 面板设置为无边框透明工具窗（`WindowStyle="None"`, `ResizeMode="NoResize"`, `ShowInTaskbar="False"`, `Topmost="True"`）。
   - **Windows 11（Build 22621+）**：通过 `DwmSetWindowAttribute` 启用 `DWMWA_WINDOW_CORNER_PREFERENCE = DWMWCP_ROUND`（系统圆角）及 `DWMWA_SYSTEMBACKDROP_TYPE = DWMSBT_TRANSIENTWINDOW`（亚克力 Acrylic 浮层材质，或 `DWMSBT_MAINWINDOW` 云母 Mica），并同步读取系统深色/浅色主题设置。
   - **Windows 10（2004 ~ 21H2）降级策略**：调用 `SetWindowCompositionAttribute`（`ACCENT_ENABLE_ACRYLICBLURBEHIND`）提供半透明亚克力模糊；若处于远程桌面、无 DWM 合成或低性能模式导致调用失败，自动降级为高质感半透明纯色圆角卡片（`#EA1B1F2A`），确保任何环境下 UI 均清晰可读且绝不抛异常崩溃。

### 5.2 全局快捷键（`RegisterHotKey` 与 8 组映射）

1. **底层注册与消息分发**：
   - 在隐藏工具窗口上挂接 `HwndSource.AddHook`，使用 Win32 `RegisterHotKey(hwnd, id, modifiers | MOD_NOREPEAT, vk)` 注册全局独占热键，`MOD_NOREPEAT` 可防止长按按键重复触发多次截屏/录屏。
   - 退出程序或重新录键前统一 `UnregisterHotKey` 释放系统资源。
2. **冲突检测与自由改键**：
   - **内部冲突校验**：用户在设置页点击改键时，暂挂现有热键并拦截下一组组合键（要求至少包含 `Alt` / `Ctrl` / `Win` 之一，按 `Esc` 取消），优先比对控台内部其余 7 项动作是否已占用。
   - **系统级占用捕获**：调用 `RegisterHotKey` 返回失败且 `Marshal.GetLastWin32Error() == 1409`（`ERROR_HOTKEY_ALREADY_REGISTERED`）时，自动回退旧热键，并在面板及浮窗明确提示“该组合键已被 Windows 系统或其他软件占用”。
3. **与 macOS 8 组默认快捷键的一一映射表**（对照 `app/FloatingSupport.swift` 第 5–64 行 `HotKeyAction`）：

| 动作枚举（`HotKeyAction`） | 编号 | macOS 默认键 | Windows 第一期默认键 | 设计考量与冲突规避 |
| --- | --- | --- | --- | --- |
| `togglePanel`（呼出/收起控台） | 1 | `⌥⇧C` | `Alt + Shift + C` | 对称映射，常规办公软件极少占用 |
| `screenshotRegion`（极速选区截屏） | 2 | `⌥⇧4` | `Alt + Shift + 4` | 刻意避开 Windows 10/11 系统保留的 `Win + Shift + S` |
| `screenshotFullscreen`（极速全屏截屏） | 3 | `⌥⇧3` | `Alt + Shift + 3` | 避开 `PrintScreen` 与游戏覆盖层热键 |
| `toggleRecordFullscreen`（全屏录屏/停录） | 4 | `⌥⇧5` | `Alt + Shift + 5` | 避开 Xbox Game Bar 系统保留键 `Win + Alt + R` |
| `toggleRecordRegion`（选区录屏/停录） | 5 | `⌥⇧6` | `Alt + Shift + 6` | 与全屏录屏键位相邻，易记忆 |
| `emergencyReset`（急救复位录屏） | 6 | `⌥⇧X` | `Alt + Shift + X` | 对称映射 |
| `ocrRegion`（框选秒识字离线 OCR） | 7 | `⌥⇧O` | `Alt + Shift + O` | 对称映射 |
| `voiceAnnotateRegion`（口播批注截屏） | 8 | `⌥⇧V` | `Alt + Shift + V`（预留） | 第一期预留键位（触发时轻提示“口播批注将在第二期提供”），避免第二期上线时变更默认键 |

### 5.3 极速无动画截屏（选区 / 全屏 / 窗口）

1. **多屏异 DPI 感知（`PerMonitorV2`）**：
   - 在 `app.manifest` 中声明 `<dpiAwareness>PerMonitorV2</dpiAwareness>`。
   - 严格区分两套坐标系：**WPF 设备无关逻辑坐标（96 DPI 基准，用于 UI 窗口摆位与交互绘图）**与 **Win32 物理像素坐标（`GetSystemMetrics(SM_XVIRTUALSCREEN ... SM_CYVIRTUALSCREEN)` 与显示器原生分辨率，用于截屏位图裁剪与视频编码）**。框选结束后通过 `PresentationSource.CompositionTarget.TransformToDevice` 或 `GetDpiForMonitor` 精确转换，彻底解决主屏 150%、副屏 100% 混合缩放下选区偏移或黑边问题。
2. **抓屏 API 选型与窗口外框剔除**：
   - **屏幕快照底座**：启动选区/窗口截屏瞬间，优先通过 **DXGI Desktop Duplication（桌面复制接口，硬件零拷贝抓屏）** 或 **Windows.Graphics.Capture 单帧捕获** 抓取全虚拟屏幕静止画面作为蒙版底图，使画面瞬间冻结（便于精准框选动态菜单、悬停气泡）；若在虚拟机、无硬件加速或远程桌面会话中 DXGI 初始化失败，自动回退 `GDI BitBlt`（`SRCCOPY | CAPTUREBLT`）抓屏，保证 100% 可用。
   - **选区模式（`mode = 0`）**：全虚拟屏铺开无边框透明顶层窗（`RegionOverlayWindow`），绘制深色半透明遮罩与高对比高亮选区框、实时物理像素宽高徽章及十字准星；支持 `Esc` 或右键取消。
   - **全屏模式（`mode = 1`）**：直接捕获当前鼠标/焦点所在显示器（或主显示器）物理全屏并瞬间落盘，零动画、零提示音延迟。
   - **窗口模式（`mode = 2`）**：枚举可见顶层窗口（`EnumWindows` 过滤不可见、最小化、`WS_EX_TOOLWINDOW` 工具窗及自身进程窗口），使用 `DwmGetWindowAttribute(..., DWMWA_EXTENDED_FRAME_BOUNDS, ...)` 获取**去除 Win10/11 不可见透明投影边框后的真实窗口矩形**；鼠标移动时实时高亮悬停窗口，左键点击即刻截取。
3. **落盘与剪贴板写入**：
   - 先跳过任何通知中心或延迟动画，立即将位图以无损 PNG 编码写入 `config.screenshot_dir`（初始时间戳名 `截屏_yyyyMMdd_HHmmss.png`，重名自动追加 `_1`），同时调用 `cf_register_capture_record` 写入历史。
   - 若 `config.auto_copy_screenshot == true`，同步写入 Windows 剪贴板（同时注入 `BitmapSource` 标准位图与 `PNG` 字节流格式，确保在微信、Edge、Word、飞书等软件中直接 `Ctrl+V` 清晰粘贴），并弹出右上角轻提示浮窗。

### 5.4 防卡死录屏 + 免虚拟声卡系统内录

1. **视频捕获（`Windows.Graphics.Capture`）**：
   - 使用 WinRT `GraphicsCaptureItem`（通过 `IGraphicsCaptureItemInterop::CreateForMonitor` 绑定目标显示器；多屏环境下选区归属哪块显示器即绑定该显示器）。
   - `Direct3D11CaptureFramePool.CreateFreeThreaded` 在独立工作线程接收 GPU 纹理帧；选区模式在 Direct3D 纹理侧使用 `ID3D11DeviceContext::CopySubresourceRegion` 裁剪为精确物理矩形（宽高自动向下对齐偶数以满足 H.264 编码器约束，且不低于 `16×16` 像素）。
   - 支持配置项 `show_clicks_in_recording` / 鼠标显示（`session.IsCursorCaptureEnabled`）；在 Windows 11 22H2+ 检测并设置 `session.IsBorderRequired = false`（仅在支持且有权限时关闭系统黄色录制边框提示；在 Windows 10 2004 上该边框为系统强制隐私提示，无法静默移除）。
2. **编码与硬件/软件编码自动兜底（`Media Foundation`）**：
   - 使用 `MFCreateSinkWriterFromURL` 封装输出为 **`.mp4`**（H.264 视频 + AAC 音频），兼顾系统原生播放、浏览器预览与剪辑软件兼容性。
   - 默认优先开启硬件加速编码器 MFT（`MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS`，自动匹配 Intel QSV / NVIDIA NVENC / AMD VCE）；若初始化或首帧写入返回硬件不支持错误（常见于老旧集显、远程桌面或虚拟机），**立即自动重建为微软内置软件 H.264 编码器（`CLSID_CMSH264EncoderMFT`）**，确保不因显卡驱动问题导致录屏失败。
3. **免虚拟声卡系统内录与麦克风采集（`WASAPI`）**：
   - **系统声音内录（`record_system_audio`）**：以 `IAudioClient` 初始化默认音频渲染设备（`eRender`）并传入 `AUDCLNT_STREAMFLAGS_LOOPBACK` 标志，**无需安装 VB-Cable 或任何虚拟声卡驱动**直接抓取电脑内部播放声音；在静默无声期间（WASAPI Loopback 在无任何音频流播放时可能停止产生数据包）由音频时钟补填静音帧，避免音画时间轴断层。
   - **麦克风同步采集（`record_microphone`）**：并行打开默认通信/音频输入设备（`eCapture`）抓取麦克风 PCM 流。
   - **采样率统一与音画同步**：由于不同声卡常见 `44.1 kHz` / `48 kHz` / `96 kHz` 及不同声道布局差异，通过 Media Foundation `MFResampler`（音频重采样转换器）统一转换为 `48 kHz, 立体声, 16-bit PCM`，再以全系统统一的 **QPC 高精度单调时钟（`QueryPerformanceCounter`）** 为视频帧与音频包打上相对首帧的 `100ns` 时间戳（`IMFSample::SetSampleTime`），杜绝长时间录屏音画漂移。
   - **音频轨封装策略（一期推荐）**：默认当同时开启系统内录与麦克风时，在编码前做软限幅实时混音输出为 **单路立体声 AAC（192 kbps）**（100% 兼容系统“媒体播放器”、微信、网页与浏览器播放），同时在架构上保留第二期扩展“双独立 AAC 音轨”选项的能力。
4. **防卡死状态机、看门狗、红胶囊与急救复位**：
   - **状态机与看门狗**：维护 `idle` / `recording` / `stopping` / `error` 四态状态机，后台独立看门狗线程每 `250ms` 检测编码管线心跳与异常退出；停止录屏时在独立线程执行 `SinkWriter.Finalize()` 并设定 **`4.5 秒` 硬超时**，超时未完成则强行中断管线、释放 COM 句柄与 D3D 设备并强制复位为 `idle`，彻底消灭“停录转圈卡死”。
   - **选区红框与悬浮停录红胶囊**：选区录屏时绘制紧贴选区外缘的红色边框窗（鼠标穿透 `WS_EX_TRANSPARENT`）及悬浮停录红胶囊（优先停靠选区正下方，空间不足自动翻转到正上方，全屏录屏停靠右上角）；两窗口均调用 `SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)`，在 Windows 10 2004+ 上使自身不出现在录屏成片中。
   - **急救复位**：面板与快捷键 `Alt+Shift+X` 提供一键急救复位，立即强行中止当前录屏会话、关闭悬浮框、清理未完成临时状态并复位到 `idle`。

### 5.5 离线识字与内容自动分析命名

1. **离线识字（`Windows.Media.Ocr`）与语言包检测**：
   - 调用 WinRT `OcrEngine.TryCreateFromLanguage(new Language("zh-Hans-CN"))`（优先简体中文，亦可结合 `en-US` 英文识别补充纯英文界面）；传入 `SoftwareBitmap` 执行纯离线识字，获得带像素矩形框的 `OcrResult.Lines`。
   - **语言包缺失检测与引导**：应用启动或触发识字时，检查 `OcrEngine.IsLanguageSupported(new Language("zh-Hans-CN"))`；若未安装简体中文 OCR 语言包，绝不静默返回空结果，而是在界面横幅与提示浮窗中明确提示“当前系统缺少简体中文离线识别语言包”，提供一键打开 `ms-settings:regionlanguage` 引导安装，并同时以英文 OCR + 窗口上下文维持基本识别可用。
2. **Win32 窗口上下文采集与录屏 2.5 秒纯内存采样**：
   - 对应 `CaptureContextCollector`：通过 `EnumWindows`（按 Z-order 从顶层向下遍历）、`IsWindowVisible`、`DwmGetWindowAttribute(DWMWA_CLOAKED)`（过滤隐藏的 UWP 虚拟桌面挂起窗口）、`GetWindowThreadProcessId` + `QueryFullProcessImageNameW`（提取进程名如 `chrome.exe` / `Code.exe` / `WeChat.exe`）与 `GetWindowTextW`（提取窗口标题），构建候选窗口列表；截屏选区模式优先选取与选区重叠面积最大的窗口，全屏模式优先选取 `GetForegroundWindow()` 前台窗口。
   - 对应 `RecordingContextTracker`：录屏期间每 `2.5 秒` 纯内存采样一次当前活跃/重叠窗口上下文，停录时按频次投票选出最能代表整段录屏主题的应用与窗口标题（与 macOS `RustBridge.swift` 第 336 行 `recordingSampleTick % 5 == 0` × `0.5s` = `2.5s` 节拍完全一致）。
3. **视频低频抽帧、`8×8` 灰度 MAD 去重与跨帧投票**：
   - 对照 `CaptureAnalyzer.swift` 第 521–615 行：通过 `Media Foundation` `IMFSourceReader` 读取视频总时长并按同一自适应比例抽帧（`<1s`: `[0.50]`；`1~10s`: `[0.15, 0.50, 0.85]`；`10~120s`: `[0.10, 0.30, 0.50, 0.70, 0.90]`；`>120s`: `[0.08, 0.22, 0.36, 0.50, 0.64, 0.78, 0.92]`），最大解码尺寸限为 `1280×720`。
   - 每帧由 C# 缩放到 `8×8` 灰度字节数组（`64` 字节），与上一保留帧计算 `MAD`（平均绝对差值）；若 `MAD < 4.0` 则判定为静止画面，**直接跳过重复 OCR 并把上一保留帧权重 `+1`**。
   - 将去重后的各帧 OCR 版面块与对应权重打包送入 Rust `cf_analyze_video_frames_json`，由 Rust 统一完成跨帧投票聚合（分类加权、标题加权、内容日期加权、上下文兜底）。
4. **先秒存后异步防重名改名**：
   - 截屏或停录瞬间先以时间戳文件名落盘（同时写入剪贴板与 `state.json`），零等待阻断用户继续工作。
   - 后台低优先级队列（`Task` / 单线程 `Channel` 串行队列，避免多张截图同时跑 OCR 抢占 CPU）异步执行识字与 Rust 分析；若开启 `auto_analyze_capture` 与 `rename_analyzed_files` 且 `should_rename == true`，则执行原子防重名改名（目标路径已存在时自动追加 `_1`, `_2`…，并确保文件大小 `> 0` 且未被占用），随后调用 `cf_update_capture_metadata` 原地刷新历史记录与素材篮中的路径。
5. **与 macOS 差异项的明确处理策略**：
   - **无 Spotlight 注释的处理**：macOS 端通过 `setxattr("com.apple.metadata:kMDItemFinderComment")` 写入访达注释；Windows NTFS 文件系统无通用且可随文件复制保留的同等桌面检索注释机制（NTFS 备用数据流 ADS 在网盘、压缩包及跨文件系统传输中极易丢失，且资源管理器默认不展示），因此第一期**不强行写私有 NTFS 流或篡改图片 EXIF 导致二次有损压缩**，所有分析元数据（`category`、`display_title`、`content_date`、`app_name`、`summary`）完整持久化在 `%LOCALAPPDATA%\ControlForge\state.json` 及导出的素材包 `manifest.json` / `素材清单.md` 中。
   - **无内置图像分类器的保守回退**：Windows 缺乏类似 macOS `VNClassifyImageRequest` 的零依赖系统内置通用图像分类模型。遵循“纯离线零大模型”红线，当画面几乎无有效文字（过滤后有效字符 `< 4`）时：
     1. 若 `8×8` 灰度标准差 `< 5.5`，判定为纯色/空白低信息图，直接保守保留原始时间戳文件名（`should_rename = false`）；
     2. 若非纯色图且存在明确的高可信窗口上下文（如某应用/文档窗口标题），允许结合上下文生成标题并降低置信度权重；若上下文也为空，则一律**保守回退保留原名**，绝不强行编造名称或引入大模型包。

### 5.6 旧文件批量整理预览窗口

完全对齐 `app/BatchOrganizerWindow.swift`（484 行）与 `app/CaptureAnalyzer.swift` 中 `BatchOrganizerEngine` 规范：

1. **安全单层扫描**：用户通过系统文件夹选择框选定目录后，仅扫描**当前层**非隐藏、非系统属性、非重解析点（符号链接/联接点）且大小 `> 0` 的常见图片（`png` / `jpg` / `jpeg` / `webp` / `bmp` / `tiff` / `tif` / `gif`）与视频（`mp4` / `mov` / `m4v`）。注：`heic` 在 Windows 上受限于系统是否安装微软商店 HEIF 图像扩展，扫描时若解码失败则安全标为跳过原因而不阻塞批量流程。
2. **流式进度与取消防串台**：每次发起扫描生成新 `CancellationTokenSource`，旧任务立即中止；逐条完成分析后向 `ObservableCollection` 流式追加条目并更新进度条。
3. **交互预览与实时换格式**：每行展示复选框（低置信度或名称已规范项自动禁用勾选并标明原因）、原文件名 → 建议文件名、分类标签、拍摄时间、内容日期、置信度或跳过原因；支持“全选有效项 / 取消全选”及右上角切换 3 种命名格式（`日期在前` / `类型在前` / `优先内容日期`），切换时直接调用 Rust `cf_format_capture_filename_json` 毫秒级重算全表建议名（不重新跑 OCR）。
4. **防重名执行与一键撤销**：执行改名时严格检查目标路径冲突并追加 `_1`, `_2` 防覆盖，记录真实 `BatchRenamePair(OldPath, NewPath)` 列表并同步刷新 `state.json` 与素材篮路径；支持底部“撤销本次批量改名（N）”按钮，逆序将 `NewPath` 恢复为 `OldPath`，若原路径已被其他文件占用则安全跳过并计数反馈。

### 5.7 最近文件与 AI Agent 素材篮

1. **最近记录区**：展示最新 20 条记录（从 `state.json` 读取），支持缩略图预览、分类徽章、内容日期标签、一键重新复制截图到剪贴板、一键打开文件所在文件夹（`explorer.exe /select,"<path>"`）、一键“加入/移出 AI Agent 素材篮”。
2. **AI Agent 素材篮（跨平台格式 100% 兼容）**：
   - 支持勾选顺序调整（上移/下移）、逐项添加说明备注、一键清空与一键打包导出。
   - **导出结构完全对齐 `app/VideoBasket.swift`（164 行）**：在目标目录下创建 `Agent素材包_yyyyMMdd_HHmmss`，按序拷贝素材为 `01_截屏_<原名>.<ext>` / `01_录屏_<原名>.<ext>`，生成 UTF-8 编码的 **`manifest.json`**（包含 `generator: "ControlForge"`、`version: "0.4.0"`、`created_at` ISO8601、`bundle_dir`、`items` 数组，内含 `order`, `kind`, `label`, `file_name`, `path`, `note`, `duration_secs`, `display_title`, `category`, `content_date`, `captured_at`, `app_name`, `summary`）及 **`素材清单.md`**，并将包含目录路径、清单路径与有序条目说明的通用提示词文本写入 Windows 剪贴板，用户可直接在终端或桌面 AI 客户端中 `Ctrl+V` 粘贴交付任务。

---

## 6. 第二期（完整体验扩展）范围与取舍

第一期集中打通核心生产力闭环；以下交互增强、硬件控制与重型语音模块划入第二期，避免首期周期拉长或引入高风险硬件兼容性阻塞：

| 二期模块 | 对标 macOS 实现 | Windows 技术方案与工程取舍 |
| --- | --- | --- |
| **涂鸦批注四件套** | `VoiceAnnotator.swift`（红框 / 箭头 / 马赛克 / 文字字幕条，归一化坐标渲染） | 基于 WPF `Canvas` + `WriteableBitmap` / SkiaSharp（或纯 WIC/Direct2D）实现无损批注渲染与像素马赛克块打码，生成独立批注成图并登记历史 |
| **悬浮贴图置顶** | `OcrAndPin.swift` 中 `PinnedImageManager` | WPF 无边框置顶窗口（`Topmost="True"`），支持拖拽、鼠标滚轮缩放、透明度微调、右键复制，双击关闭时立即释放 `BitmapSource` 内存，平时 0 后台开销 |
| **硬件快捷开关** | `SystemHardware.swift` + `src/system.rs` | 1. **音量/闭麦/默认输出设备切换**：`NAudio` 或直调 `IMMDeviceEnumerator` + `IAudioEndpointVolume` 与 COM `IPolicyConfig` 切换默认设备；<br>2. **屏幕亮度**：笔记本内置屏走 `WMI`（`WmiMonitorBrightnessMethods`），外接显示器尝试 `DDC/CI`（`SetVCPFeature`），对不支持 DDC/CI 的显示器置灰提示；<br>3. **深色模式**：修改注册表 `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize` 并广播 `WM_SETTINGCHANGE`；<br>4. **防息屏**：直调 `SetThreadExecutionState(ES_CONTINUOUS \| ES_DISPLAY_REQUIRED \| ES_SYSTEM_REQUIRED)`（零子进程）；<br>5. **Wi-Fi / 蓝牙 / 开机自启**：WinRT `Radio.SetStateAsync`（需确认桌面非打包应用权限边界）及 `HKCU\...\Run` |
| **离线中文口播语音** | `VoiceAnnotator.swift` 中 `SFSpeechRecognizer(zh-CN)` | **系统自带短板取舍**：Windows 自带 `System.Speech` 偏老旧且中文连续听写准确率不足，`Windows.Media.SpeechRecognition` 默认绑定系统在线语音策略且在精简/国产系统环境下离线中文包安装成功率低。因此第二期采用**“基础包不内嵌 + 可选按需下载本地开源轻量中文语音模型包”**（如 `sherpa-onnx` 流式中文模型或轻量量化模型，约 60～120 MB，仅用户首次主动开启口播批注时下载并按需加载、关窗即释放内存），既守住第一期小包体底线，又保证纯离线高准确率 |

---

## 7. 云端自动构建与发布方案（`GitHub Actions`）

> 说明：本章节提供的 YAML 为后续施工阶段拟追加至 `.github/workflows/ci.yml` 的草案配置，当前文档阶段**不修改**仓库中已有的 `.github/workflows/ci.yml`。

### 7.1 `windows-latest` 自动化构建与双产物打包草案

```yaml
  build-and-test-windows:
    name: Build & Test (Windows x64)
    runs-on: windows-latest

    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      - name: Setup Rust toolchain (Windows MSVC)
        uses: dtolnay/rust-toolchain@stable
        with:
          targets: x86_64-pc-windows-msvc

      - name: Setup .NET 8 SDK
        uses: actions/setup-dotnet@v4
        with:
          dotnet-version: '8.0.x'

      - name: Run Rust core unit tests
        run: cargo test --verbose

      - name: Build Rust shared DLL
        run: cargo build --release --target x86_64-pc-windows-msvc

      - name: Run C# & P/Invoke unit tests
        run: |
          copy target\x86_64-pc-windows-msvc\release\controlforge_core.dll windows\ControlForge.Core.Tests\bin\Release\net8.0-windows10.0.19041.0\ 2>nul || exit /b 0
          dotnet test windows\ControlForge.sln -c Release --verbosity normal

      - name: Publish Portable (Framework-Dependent) & Standalone (Self-Contained) packages
        shell: pwsh
        run: |
          $dll = "target/x86_64-pc-windows-msvc/release/controlforge_core.dll"
          $portableDir = "dist/ControlForge-win-x64-portable"
          $standaloneDir = "dist/ControlForge-win-x64-standalone"

          dotnet publish windows/ControlForge.App/ControlForge.App.csproj -c Release -r win-x64 --self-contained false -o $portableDir
          Copy-Item $dll $portableDir -Force

          dotnet publish windows/ControlForge.App/ControlForge.App.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=false -o $standaloneDir
          Copy-Item $dll $standaloneDir -Force

          Compress-Archive -Path "$portableDir/*" -DestinationPath "dist/ControlForge-win-x64-portable.zip" -Force
          Compress-Archive -Path "$standaloneDir/*" -DestinationPath "dist/ControlForge-win-x64-standalone.zip" -Force

      - name: Upload Windows build artifacts
        uses: actions/upload-artifact@v4
        with:
          name: controlforge-windows-x64
          path: dist/*.zip
```

### 7.2 产物命名与未签名 SmartScreen 拦截说明

1. **产物命名规范**：
   - `ControlForge-win-x64-portable.zip`：`.NET 8` 框架依赖轻量包（约 `15–25 MB`，主力推荐分发）。
   - `ControlForge-win-x64-standalone.zip`：独立自包含便携包（约 `65–85 MB`，适合未安装运行时的离线机器）。
   - Release 发布页同时附带两份压缩包的 `SHA256SUMS.txt` 校验文件。
2. **未签名 `.exe` 触发 SmartScreen 拦截说明与应对**：
   - 开源个人软件在未购买商业代码签名证书（OV/EV 或云信任签名服务）时，首次运行从浏览器下载的 `.exe` 必然触发 Windows Defender SmartScreen 蓝色弹窗（“Windows 已保护你的电脑”）。
   - **第一期常规缓解措施**：在 GitHub Release 说明与 README 显眼位置附上指引（点击“更多信息 → 仍要运行”）以及官方 `SHA-256` 校验值供用户核验完整性；避免使用单文件自解压壳（`PublishSingleFile=true`）与压缩加壳工具，降低杀毒软件启发式误报；后续若具备预算再接入 Azure Trusted Signing 或企业代码签名证书消除警告。

---

## 8. 第一期分步施工清单、预估工作量与风险排雷

### 8.1 五个可独立验证的施工里程碑

| 里程碑 | 核心目标 | 精确新增 / 修改文件清单 | 验收命令与方式 | 验证环境 |
| --- | --- | --- | --- | --- |
| **M1：Rust 核心跨平台改造与分析引擎下沉** | 拆分平台代码，保持 macOS 零破坏，新增 `analyzer.rs` 规则核心与 3 个分析 C ABI，补全全套单测 | 修改：`Cargo.toml`、`include/controlforge_core.h`、`src/lib.rs`、`src/config.rs`、`src/json.rs`、`src/recorder.rs`、`src/tests.rs`；迁移/新增：`src/platform/mod.rs`、`src/platform/macos.rs`、`src/platform/windows.rs`、`src/analyzer.rs`（删除原 `src/screenshot.rs` 与 `src/system.rs` 或保留为透传模块） | `cargo test --verbose`；macOS 上 `./scripts/build-app.sh`；CI Windows 上 `cargo build --release --target x86_64-pc-windows-msvc` | **Mac 本机 + GitHub Actions 双端全自动验证** |
| **M2：WPF 工程骨架、P/Invoke 桥接、托盘与毛玻璃控台** | 搭建 `.sln` 与 `.csproj`，打通 `controlforge_core.dll` 双向 UTF-8 调用，实现托盘常驻、右下角毛玻璃面板、设置页与 8 组全局热键 | 新增：`windows/ControlForge.sln`、`Directory.Build.props`、`ControlForge.App/*`（`app.manifest`、`App.xaml*`、`Bridge/*`、`State/ControlCenterStore.cs`、`TrayService.cs`、`HotKeyService.cs`、`ControlPanelWindow.xaml*`、`FeedbackHudWindow.xaml*`）、`ControlForge.Core.Tests/*` | `dotnet test windows/ControlForge.sln -c Release`；Windows 真机启动托盘呼出、收起、热键冲突提示与改键持久化 | **编译与单测可在 CI 自动验证；托盘/热键/毛玻璃效果需 Windows 真机验证** |
| **M3：多屏异 DPI 极速截屏与窗口上下文采集** | 实现 `DXGI/WGC` + `GDI` 兜底快照、全虚拟屏透明框选蒙版、窗口外框精确剔除、极速 PNG 落盘、剪贴板写入及 Win32 窗口上下文采集 | 新增：`windows/ControlForge.App/Services/ScreenshotService.cs`、`WindowContextService.cs`、`Views/RegionOverlayWindow.xaml*` | 编译通过 `dotnet build`；真机验证 100%+150% 双屏框选对齐、窗口高亮剔除阴影、秒存与剪贴板粘贴 | **编译可在 CI 验证；多屏坐标与框选交互必须 Windows 真机验证** |
| **M4：防卡死录屏 + WASAPI 免虚拟声卡系统内录** | 打通 `WGC` + `Media Foundation H.264`（硬编优先 + 软编兜底）+ `WASAPI Loopback` + 麦克风重采样混音封装 `.mp4`，完成看门狗超时保护、红胶囊与急救复位 | 新增：`windows/ControlForge.App/Services/RecordingService.cs`、`Views/RecordingHudWindow.xaml*`；更新：`ControlCenterStore.cs` | 编译通过 `dotnet build`；真机测试全屏/选区录屏、网页视频系统声内录、同步录麦音画同步、`4.5s` 超时收尾与急救复位 | **编译可在 CI 验证；音视频录制与无虚拟声卡内录必须 Windows 真机验证** |
| **M5：离线 OCR、自动命名、批量整理与 AI 素材篮** | 接入 `Windows.Media.Ocr`（含语言包缺失提示）、MF 视频抽帧 + `8×8` MAD 去重、异步防重名改名、批量整理预览/撤销窗口及 `manifest.json` 素材篮导出 | 新增：`windows/ControlForge.App/Services/OcrAnalysisService.cs`、`BatchOrganizerService.cs`、`VideoBasketExporter.cs`、`Views/BatchOrganizerWindow.xaml*`；新增测试 `BasketAndNamingTests.cs`；更新 `.github/workflows/ci.yml` | `dotnet test` 验证规则分析与素材篮结构；真机测试中英文截图识字命名、录屏跨帧投票、批量整理 3 格式切换与一键撤销、素材包导出 | **单测与发布包构建在 CI 验证；OCR 识字、MF 抽帧与 UI 交互需 Windows 真机验证** |

### 8.2 预估工作量（单名全栈开发者口径）

- **M1（Rust 核心拆分与规则下沉 + 单测对齐）**：`2 ～ 3` 人日
- **M2（WPF 骨架、P/Invoke 契约、托盘/毛玻璃与热键中心）**：`2 ～ 2.5` 人日
- **M3（多屏异 DPI 选区蒙版、DXGI/WGC 截屏与窗口上下文采集）**：`2.5 ～ 3.5` 人日
- **M4（WGC + Media Foundation + WASAPI 录屏管线与防卡死调优）**：`4 ～ 5` 人日（技术复杂度最高模块）
- **M5（WinRT OCR、MF 抽帧、批量整理与素材篮 + CI 打包）**：`3 ～ 4` 人日
- **真机联合调试与兼容性打磨**：`2 ～ 3` 人日
- **第一期总计预估**：**`15.5 ～ 21` 人日**（约 3 ～ 4 周可控交付）。

### 8.3 高发技术风险与排雷方案

| 风险点 | 触发场景与症状 | 预防与兜底对策 |
| --- | --- | --- |
| **1. 多屏异 DPI 坐标错位** | 主屏 150%、副屏 100% 时框选蒙版大小不对、截屏或选区录屏裁剪偏移 | 清单强制启用 `PerMonitorV2`；框选窗口按虚拟屏幕物理矩形逐屏或统一转换，蒙版展示逻辑坐标而截屏/录屏裁剪一律走与显示器关联的物理像素坐标，并在不同 DPI 显示器上做交叉回归测试 |
| **2. OCR 中文语言包缺失** | 精简版 Win10/11 或英文系统未安装“简体中文 OCR”功能包导致识字返回空 | 启动及识字前调用 `OcrEngine.IsLanguageSupported` 主动检测；缺失时弹出清晰操作指引直达系统语言设置页，不静默失败，同时用英文 OCR + 窗口上下文兜底 |
| **3. 无硬编显卡或驱动异常** | 老旧核显、云桌面、无头主机下 `MF` 硬件编码初始化报错或录出黑屏 | 探测硬件 MFT 失败时立即自动回退 `CLSID_CMSH264EncoderMFT` 软件编码；同时在 WGC 帧池设置合理帧率上限（默认 `30 fps`）控制 CPU 占用 |
| **4. 音频采样率不一致与音画不同步** | 系统默认输出为 `48 kHz` 而蓝牙/USB 麦为 `44.1 kHz` 或 `16 kHz`，直接混音变调或越录越偏 | 所有音频输入经 `MFResampler` 统一重采样为 `48 kHz / 立体声 / 16-bit`；视频与音频样本统一使用同一 `QPC` 时钟源对齐起始基准；Loopback 无声间隙由静音生成定时器填充时间戳 |
| **5. WGC 边框提示与受保护内容** | Win10 2004 上 WGC 必然显示系统黄色录制框；银行/DRM 视频播放窗口截录变黑 | 文档与界面诚实告知 Win10 系统隐私黄框限制（Win11 22H2+ 自动隐藏）；捕获黑屏时若为受保护内容给予明确提示而非误判软件故障 |
| **6. 未签名 `.exe` 拦截与杀软误报** | 浏览器下载后触发 SmartScreen，或 `RegisterHotKey` 钩子行为被误判 | 不使用加壳混淆器、不采用无意义后台自解压；附带官方 `SHA-256` 校验并标注“更多信息 → 仍要运行”说明 |

### 8.4 Windows 真机手工验收清单（区分 CI 自动验证与真机人眼验收）

#### A. CI（`GitHub Actions`）可全自动验收项

- [ ] macOS `macos-15`：`cargo test --verbose` 全绿、`./scripts/build-app.sh` 与 `codesign --verify --strict` 全绿（**验证零破坏**）。
- [ ] Windows `windows-latest`：`cargo test --verbose` 全绿（涵盖 `analyzer.rs` 发票/付款/订单/报错/聊天/代码/日期提取/噪声过滤/命名格式化全部测试）。
- [ ] Windows `windows-latest`：`dotnet test windows/ControlForge.sln -c Release` 全绿（涵盖 `controlforge_core.dll` P/Invoke UTF-8 往返释放、无内存泄漏测试、素材篮 JSON/Markdown 生成检验）。
- [ ] Windows `windows-latest`：成功发布 `ControlForge-win-x64-portable.zip` 与 `ControlForge-win-x64-standalone.zip` 两个压缩产物。

#### B. 必须 Windows 真机人眼 / 实操验收项

- [ ] **外观与常驻**：托盘图标正常显示，左键呼出右下角圆角毛玻璃面板（分别在 Win11 与 Win10 真机核对亚克力/降级样式），图钉固定与失焦自动收起正常；空闲 5 分钟任务管理器观察 CPU 稳定 `0%`。
- [ ] **全局热键**：8 组默认快捷键均可正常唤醒对应动作；故意设置与系统/微信冲突的按键时准确拦截提示并回退旧键。
- [ ] **多屏截屏**：在双屏异缩放（如 `150% + 100%`）下分别测试选区截屏、`Esc` 取消、全屏截屏、窗口截屏（检查窗口边缘无多余透明阴影或裁剪缺失），确认落盘 PNG 清晰且可直接 `Ctrl+V` 粘贴至微信与浏览器。
- [ ] **录屏与系统内录**：播放网页有声视频并开启“系统内录 + 录麦”，分别录制全屏与选区 `30 秒` 以上，核查：1）选区红框与悬浮红胶囊未被录进成片；2）`MP4` 文件画面流畅、网页声与人声均清晰且口型/画面同步无明显滞后；3）点击停止或按快捷键秒级收尾；4）模拟高压或异常中断点击“急救复位”，状态立即恢复空闲无死锁。
- [ ] **离线 OCR 与自动分析**：分别截取中文电子发票、微信/支付宝付款成功页、代码报错弹窗、纯色空白图，确认后台异步正确识别分类与内容日期并完成防重名改名（纯色空白图保留原时间戳不乱改名）；测试卸载中文 OCR 语言包时的提示引导是否清晰。
- [ ] **批量整理与素材篮**：选择含 20+ 张历史截图与录屏的文件夹，流式扫描无卡顿，切换 3 种命名格式预览准确，执行改名后点击“一键撤销”100% 恢复原文件名；将截图与录屏加入 AI Agent 素材篮并导出，核查 `manifest.json`、`素材清单.md` 及剪贴板指令内容与 macOS 版结构一致。

---

## 9. 开工前待拍板决策项

为保证第一期高效直奔编码交付，请在开工前拍板以下 `5` 项关键决策：

| 序号 | 决策问题 | 可选方案 | 推荐项与理由 |
| --- | --- | --- | --- |
| **1** | **第一期对外分发包形态** | A. 仅发框架依赖小包（~20 MB）<br>B. 仅发独立自包含版（~75 MB）<br>C. **双包齐发**（框架依赖为主推，自包含作备用） | **推荐 C（双包齐发）**：CI 脚本一次构建即可同时产出两个 Zip；装机主力推荐轻巧的框架依赖版，无网环境或极简小白用户可直接用自包含版 |
| **2** | **录屏同时开“系统声 + 麦”时的音轨封装方式** | A. **实时混音为单路立体声 AAC 轨**<br>B. 封装双独立 AAC 音轨（系统轨 + 人声轨） | **推荐 A（单路实时混音）**：Windows 自带媒体播放器、浏览器、微信与常见剪辑工具对单音轨 `.mp4` 兼容性 100%；双独立音轨容易在部分播放器中只播放第一轨导致“听不到人声”，双音轨可作为二期高级设置项 |
| **3** | **Rust 分析核心的双端切换节奏** | A. **第一期仅 Windows 端调用 Rust `analyzer.rs`，macOS 保留 Swift 分析器**<br>B. 第一期同步修改 macOS `CaptureAnalyzer.swift` 切换调用 Rust | **推荐 A（渐进切换）**：严格恪守第一期对 macOS 构建“零破坏”底线，同时集中精力验证 Windows 管线；待 Windows 规则完全对齐后再在独立 PR 中切换 macOS 端 |
| **4** | **第一期面板是否顺带接入极轻量系统开关** | A. **严格聚焦截屏/录屏/分析/整理/素材篮（零硬件开关）**<br>B. 第一期顺带接入“防息屏 + 深色模式”两个纯 Win32 轻量开关 | **推荐 A（或可协商 B）**：按一二期边界先集中打穿核心媒体与归档链路；若希望首版控台更像完整桌面控制台，仅“防息屏（`SetThreadExecutionState`）”和“深色模式”两项代码极轻且无硬件兼容坑，工作量仅增 `0.5` 人日 |
| **5** | **Windows 系统最低版本下限** | A. **Windows 10 2004（Build 19041）+ 及 Windows 11**<br>B. 仅支持 Windows 11 | **推荐 A（Win10 2004+）**：国内大量办公主力机仍为 Windows 10，19041+ 已稳定具备 `WGC` 与 `WDA_EXCLUDEFROMCAPTURE`，只须在文档中明确告知 Win10 录屏时系统自带黄色隐私边框无法隐藏即可 |

### 9.1 拍板确认记录

- **已确认全部采用推荐项**：**1-C（双包齐发） / 2-A（单路立体声实时混音） / 3-A（第一期仅 Windows 端调用 Rust 分析引擎，macOS 保留 Swift 实现） / 4-A（第一期聚焦截屏/录屏/分析/整理/素材篮，暂不接硬件开关） / 5-A（最低支持 Windows 10 2004 Build 19041+）**。
- **工程微调备注**：`controlforge_core.dll` 在 CI 及本地构建后向输出目录拷贝的步骤，将在 M2/M5 施工时写入 `ControlForge.App.csproj` 与 `ControlForge.Core.Tests.csproj` 的 MSBuild 目标，保证 `dotnet build` / `dotnet test` / `dotnet publish` 均可自动就位动态库。
