<p align="center">
  <img src="docs/app-icon.png" width="144" height="144" alt="PrismCap 棱影 图标" />
</p>

<h1 align="center">PrismCap（棱影）</h1>

<p align="center">
  <strong>AI 时代的极轻原生截屏、录屏、离线隐私护盾与本地屏幕视觉神经桥</strong><br/>
  基于 <strong>Rust 零第三方依赖核心 + macOS 原生 SwiftUI/AppKit + Windows 原生 C#/WPF</strong>，空闲 CPU <strong>0.0%</strong>，纯离线零外传。
</p>

<p align="center">
  <a href="https://github.com/dawangjiaowolaixunshan-dot/ControlForge/actions/workflows/ci.yml">
    <img alt="CI" src="https://github.com/dawangjiaowolaixunshan-dot/ControlForge/actions/workflows/ci.yml/badge.svg" />
  </a>
  <img alt="Version" src="https://img.shields.io/badge/Version-v0.6.1-blue" />
  <img alt="macOS" src="https://img.shields.io/badge/macOS-14%2B%20(Apple%20Silicon)-111827" />
  <img alt="Windows" src="https://img.shields.io/badge/Windows-10%202004%2B%20%2F%2011%20(x64)-0078D6" />
  <img alt="Core" src="https://img.shields.io/badge/Core-Rust%20Zero%20Deps-EA580C" />
  <img alt="Idle CPU" src="https://img.shields.io/badge/Idle%20CPU-0.0%25-16A34A" />
  <img alt="License" src="https://img.shields.io/badge/License-MIT-22C55E" />
</p>

---

## 为什么做 PrismCap（棱影）？

传统截录软件要么臃肿耗电（动辄上百 MB 的 Electron 外壳 + 后台常驻轮询），要么收费高昂且只管“把图存进文件夹”，完全不懂 **AI Agent 时代** 的日常工作流：截图要手动打码才能发给大模型、多张报错图和录屏要手动整理、报销发票散落在桌面难以去重统计。

**棱影（PrismCap）** 用一只安安静静窝在菜单栏里的歪头小黑猫，把这些高频痛点一次性做成极轻原生闭环：

| 对比维度 | 传统重型截录软件 | **PrismCap（棱影）** |
| :--- | :--- | :--- |
| **原生体量与空闲占用** | 往往 80～300 MB，后台持续唤醒 | **极轻原生二进制（macOS 主程序 ~6 MB / 零 Electron）**，空闲 CPU **`0.0%`**，零空转唤醒 |
| **隐私安全与离线能力** | 多依赖云端 OCR 或需手动涂抹 | **100% 本地离线**，9 类敏感信息自动词/字符级精准打码，绝不上传任何画面 |
| **AI Agent 工作流直连** | 手动找文件再逐张拖入对话框 | 原生内置零常驻 **`--mcp` / `--cli`**、APFS/硬链接秒导素材篮、关键帧故事板与 `Bug复现单.md` |
| **截屏 + 录屏 + 剪辑闭环** | 往往需要多款软件拼凑 | 冻结万能框选 + 免虚拟声卡系统内录 + **原生极速视频工坊** + 5,000 条本地屏幕记忆库与报销一键出包 |
| **获取方式** | 动辄 $29～$89/年 订阅或闭源 | **100% MIT 开源可免费自编**，同时提供官方签名公证省心一键包支持独立开发 |

---

## 界面与实拍效果

<table>
  <tr>
    <td align="center" width="44%">
      <img src="docs/showcase-panel.png" width="320" alt="棱影原生毛玻璃主面板" /><br/>
      <sub><b>右上角原生毛玻璃面板</b>（防卡死内录、极速截屏、5,000 条记忆库与 AI 素材篮）</sub>
    </td>
    <td align="center" width="56%">
      <img src="docs/showcase-voice-annotate.png" width="460" alt="口播批注 + 红框箭头马赛克一键成图效果" /><br/>
      <sub><b>口播批注 + 红框 / 箭头 / 精准马赛克一键成图</b></sub>
    </td>
  </tr>
</table>

---

## 核心特性（v0.6.1 工程封版级打磨）

### 1. 瞬时冻结万能框选与零延迟截屏
- **GPU 分层瞬时冻结框选（`⌥⇧4` / `Alt+Shift+4`）**：底层静态纹理承载全屏冻结帧，4K/5K 外接屏拖动流畅跟手；智能过滤系统全屏占位窗，精准吸附真实应用窗口，内置 **9×9 像素放大镜、`C` 键秒取 HEX 色值、八向微调与贴边分流工具栏**（复制 / 脱敏 / 识字 / 涂鸦 / 钉屏 / 入篮）。
- **多屏精准全屏截屏（`⌥⇧3` / `Alt+Shift+3`）**：自动识别鼠标当前所在显示器原生抓取物理全屏，不再偏回主屏。
- **零临时文件秒识字（`⌥⇧O`）与口播涂鸦（`⌥⇧V`）**：统一复用冻结框选直达，框完松手即走原生离线 OCR（macOS `Vision` / Windows `Windows.Media.Ocr`）或进入红框/箭头/马赛克+离线语音口播批注窗口。

### 2. 原生词/字符级「智能隐私护盾」（纯本地规则，零大模型）
- 自动识别 **9 类高危敏感信息**：手机号、身份证号、银行卡（Luhn 校验）、税号、API 密钥（`sk-` / `ghp_` / `AKIA` / `Bearer`）、`.env` 密文值、内网 IP、邮箱与订单号。
- **真实物理包围盒精准遮盖**：结合 macOS `VNRecognizedText.boundingBox(for:)` 与 Windows `OcrWord.BoundingRect` 直接定位命中子串真实像素框，只打码敏感值、保留字段名；支持马赛克 / 高斯模糊 / 密文黑条三种样式，原图留档与脱敏副本隔离管理，删记录或清空历史时自动联动清理衍生缓存零残留。

### 3. AI Agent 零常驻神经桥（`--mcp` / `--cli` + 素材篮）
- 双端主程序直接内置纯 Rust Stdio JSON-RPC 2.0 MCP Server（`--mcp`）与命令行工具（`--cli`，冷启动实测 ~13ms），平时**零常驻进程**，且具备磁盘元数据增量追踪——菜单栏新截的图、新加进素材篮的素材，长驻 MCP 连接毫秒级实时可见、绝无裂脑。
- 支持一键导出 **AI 素材包**（APFS `clonefile` / 硬链接 0ms 零空间秒导 + `manifest.json` + `素材清单.md` + 录屏时间戳故事板拼图 + 脱敏优先开关）以及一键生成 **`Bug复现单.md`**。

```json
{
  "mcpServers": {
    "prismcap": {
      "command": "/Users/<你的用户名>/Applications/棱影.app/Contents/MacOS/ControlForge",
      "args": ["--mcp"]
    }
  }
}
```

### 4. 免虚拟声卡系统内录 + 原生极速视频工坊（macOS）
- 全模式收敛至原生 `ScreenCaptureKit` + `.mp4` 硬件加速直出，免装虚拟声卡直接内录电脑声音并单路 48kHz 立体声软限幅混音麦克风，支持**无缝暂停/继续**、**点击波纹与按键回显**及可选 **20 秒滚动回放缓冲**（关闭时 0 占用，系统休眠/锁屏自动安全停流）。
- 录屏结束右下角立刻浮出带真实封面与时长的**视频轻浮条**（可直接拖入微信/飞书、一键复制、转 GIF、无损首尾快剪）；点「编辑」直开零第三方依赖的**原生极速视频工坊**（胶片轴裁剪、离线语音时间轴字幕、5 套渐变圆角大片包装、倍速、音量增益与拖拽区域打码）。

### 5. 5,000 条本地屏幕记忆库 + 财务报销真一键出包
- 离线 OCR 自动识别发票、付款、账单、报错、聊天、代码等 10 类中文场景、金额与发票号（完整兼容 `No.` / `NO:` 前缀），支持 5,000 条本地索引毫秒级全文搜索与展开浏览。
- 筛选发票/付款自动按「发票号优先 + 日期/标题摘要/金额」精准去重（不误杀同日同额不同消费），点击「导出报销包」全量拉取当前筛选结果，一键导出带 UTF-8 BOM 的 `报销明细表.csv` 与按日期整理好的凭证目录。

### 6. Windows 10 / 11 原生版（零 Electron）
- 原生 C# + WPF + 共享 `controlforge_core.dll`，右下角亚克力毛玻璃托盘面板，支持多屏异 DPI 框选、Media Foundation H.264 + WASAPI Loopback 免虚拟声卡内录、3 秒快捷浮条、置顶贴图、原生涂鸦打码批注、千条记忆库报销出包，以及命令行直跑 `ControlForge.exe --cli latest` 自动附着控制台输出。

---

## 获取方式：100% 开源 + 省心公证版支持

PrismCap（棱影）坚持 **核心与双端源码 100% MIT 开源**，你可以放心审计每一行代码，也可以按需选择最适合你的获取方式：

1. **开发者免费自编译 / GitHub Release 体验（永久免费）**
   - 直接克隆本仓库按下方步骤本地编译，或前往 [GitHub Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载社区构建压缩包（含完整功能、无任何水印或功能锁）。
2. **官方签名公证「一键省心安装包」（推荐给不想折腾命令行的小白与支持者 · 计划定价 $5～$9 / ¥29 一次性买断）**
   - 为希望双击即用、免去苹果未签名拦截（`xattr`）与环境配置折腾的朋友准备：提供 Apple Developer 官方签名公证（Notarized）安装包与后续更新通道，同时作为对独立开源作者的直接鼓励。

---

## 默认全局快捷键（8 组 · 设置页支持自由改键）

| 功能 | macOS 默认快捷键 | Windows 默认快捷键 | 说明 |
| :--- | :--- | :--- | :--- |
| 呼出 / 收起棱影面板 | `Option + Shift + C` | `Alt + Shift + C` | macOS 防刘海右上角 / Windows 贴任务栏右下角 |
| 冻结万能框选截屏 | `Option + Shift + 4` | `Alt + Shift + 4` | 窗口吸附、9×9 放大镜、`C` 取色与贴边分流工具栏 |
| 极速全屏截屏 | `Option + Shift + 3` | `Alt + Shift + 3` | 精准捕获鼠标当前所在显示器物理全屏 |
| 全屏录屏 / 停录 | `Option + Shift + 5` | `Alt + Shift + 5` | 开始全屏录屏 / 录屏中再按直接停止并保存 |
| 选区录屏 / 停录 | `Option + Shift + 6` | `Alt + Shift + 6` | 拖框即录，附带防入镜红框与悬浮停录胶囊 |
| 急救复位录屏 | `Option + Shift + X` | `Alt + Shift + X` | 强行终止卡死录屏并立即复位为空闲 |
| 框选秒识字（离线 OCR） | `Option + Shift + O` | `Alt + Shift + O` | 冻结框选纯离线提字直进剪贴板，零临时文件 |
| 口播与涂鸦批注截屏 | `Option + Shift + V` | `Alt + Shift + V` | 冻结框选直入红框 / 箭头 / 马赛克 + 离线语音字幕 |

---

## 安装与从源码编译

### macOS 14+（Apple Silicon）

- **方式一：下载 Release 压缩包**
  1. 前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载 `PrismCap-<tag>-macos-arm64.zip` 并解压。
  2. 将 `棱影.app` 拖入 `/Applications` 或 `~/Applications` 后双击打开。
  3. 社区自签名构建首次打开如遇安全提示，可在终端执行一次：
     ```sh
     xattr -cr ~/Applications/棱影.app
     ```
- **方式二：从源码一键编译并安装**（需 macOS 14+、Xcode Command Line Tools、Rust 工具链）：
  ```sh
  # 1. 运行 Rust 核心单元测试（零第三方依赖，离线秒编）
  cargo test

  # 2. 编译打包并安装到 ~/Applications/棱影.app
  # （若钥匙串存在本地固定签名证书，将自动复用，升级不掉录屏权限）
  ./scripts/install-app.sh
  ```

### Windows 10 2004+ / Windows 11（x64）

- **方式一：下载 Release 便携包**
  - 前往 [Releases](https://github.com/dawangjiaowolaixunshan-dot/ControlForge/releases) 下载 `ControlForge-win-x64-standalone.zip`（零前置依赖，解压双击即用）或 `ControlForge-win-x64-portable.zip`（需 `.NET 8 Desktop Runtime`）。
- **方式二：从源码编译与测试**（需 Rust MSVC 工具链与 `.NET 8 SDK`）：
  ```powershell
  cargo test --target x86_64-pc-windows-msvc
  cargo build --release --target x86_64-pc-windows-msvc
  dotnet build windows/ControlForge.sln -c Release
  dotnet test windows/ControlForge.sln -c Release --no-build
  ```

---

## 仓库结构

```text
PrismCap (ControlForge)/
├── .github/workflows/ci.yml   # 双端自动测试、打包与 Tag 自动发版
├── assets/                    # 奶油歪头小黑猫主图标（1024px PNG / Windows ICO / 菜单栏 SVG&PNG）
├── Cargo.toml                 # 零第三方依赖 Rust 跨平台核心
├── include/
│   └── controlforge_core.h    # C ABI 桥接头文件
├── src/                       # Rust 核心：analyzer / bundle / config / mcp / recorder / platform / tests
├── app/                       # macOS 原生 SwiftUI + AppKit 前端、ScreenCaptureKit 内录与视频工坊
├── windows/                   # Windows 原生 C# + WPF 应用与单元测试
├── docs/                      # 应用主视觉图标、实拍预览与架构文档
└── scripts/
    ├── build-app.sh           # 编译链接、生成 .icns 与代码签名（产出 target/棱影.app）
    └── install-app.sh         # 编译并安装到 ~/Applications/棱影.app
```

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。欢迎提 Issue、PR，或点一颗 Star 支持这只歪头小黑猫。
