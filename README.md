# SlidePad

> Mac + iPad Pro 原生教学演示与 Apple Pencil 批注系统（支持 HTML / Reveal.js 课件、PDF 讲义、4K 投屏、腾讯会议单窗口共享、校园网 AWDL 点对点直连与 AI MCP 联动）。
>
> Native macOS + iPadOS presentation & Apple Pencil annotation suite for Reveal.js / HTML decks and PDFs — with 4K stage output, campus Wi-Fi AWDL P2P direct link, vector PDF export, and a zero-dependency MCP server for AI agents.

---

## 核心特性 · Highlights

- **零侵入课件库（Zero-Invasive Virtual Library）**：支持任意自定义分类与 Finder 拖拽入库（HTML / Reveal.js 课件 & PDF 讲义），绝不修改或移动原始课件文件；墨迹默认纯内存 Session-Only，下课按需一键导出矢量 PDF。
- **Mac 原生 4K 大屏窗口（`SlidePadMac`）**：
  - 支持外接显示器无边框 4K 全屏、以及腾讯会议/Zoom 单窗口干净共享；
  - 顶部安全隐形拖动区 + `⌘`/`⌥` 任意处拖动 + 系统级排除录屏（`sharingType = .none`）的悬停提示；
  - 同步黑屏/白屏暂停（`B`/`W`）与课堂倒计时角标。
- **iPad 原生 Apple Pencil 讲台（`SlidePadApp`）**：
  - 120Hz 原生 PencilKit 书写 + **可选「实时笔迹流」模式**（默认关闭省电，开启后落笔即按 ~33fps 实时同步大屏）；
  - **双模式双指缩放**：默认「仅本机放大写字 · 大屏保持 100% 全页」，随时一键切换「大屏同步中」1:1 放大；
  - **Apple Pencil Pro 挤压悬停环形色盘 + 滚转荧光笔宽**；
  - **数学与学科矢量作图套件**：居中四象限固定比例尺直角坐标系、一维数轴、极坐标、几何图形与表格/数据结构；
  - **教师私密参考答案抽屉 + 答案遮幕**（严格仅 iPad 教师端可见，绝不泄露到大屏或 HDMI）。
- **校园网离线直连（AWDL P2P + Offline Assets）**：绕开校园网 AP 隔离，自动通过 Apple AWDL 建立点对点隧道；内置离线 Reveal.js / KaTeX，无外网也能正常渲染公式。
- **AI-Native CLI & MCP Server（`slidepad`）**：
  - 纯 Python 3 标准库 CLI 与 `slidepad mcp`（14 个 MCP Tools + 2 个 Resources）；
  - `slidepad inject` 实时向当前页推送离线 KaTeX 公式 / Markdown 步骤 / 沙箱化 SVG 卡片，支持 `--preview` 教师预览确认后再上大屏。

---

## 目录结构 · Repository Layout

```text
SlidePad/
├── slidepad/          # Python HTTP/WS 同步引擎、大屏前端、CLI、MCP Server 与原生 PDF 工具源码
├── SlidePadMac/       # macOS 原生控制台与 4K 大屏应用 (Xcode / SwiftUI + AppKit)
├── SlidePadApp/       # iPadOS 原生讲台应用 (Xcode / SwiftUI + PencilKit + PDFKit)
├── LICENSE            # MIT License
└── THIRD_PARTY_NOTICES.md
```

---

## 快速上手 · Quick Start

### 1. 环境准备（macOS）

- macOS 14+ / Xcode 16+（编译 Mac 与 iPad 应用）
- Python 3.10+ 并安装 `aiohttp`：
  ```bash
  pip3 install aiohttp
  ```
- 如需重新编译内置 PDF 渲染/导出通用工具（仓库已附带源码 `slidepad/tools/*.swift` 与通用二进制）：
  ```bash
  # 可选：按需在 macOS 上重新编译 arm64 + x86_64 通用二进制
  swiftc -O -target arm64-apple-macos13.0 slidepad/tools/pdf_render.swift -o /tmp/pdf_render_arm64
  swiftc -O -target x86_64-apple-macos13.0 slidepad/tools/pdf_render.swift -o /tmp/pdf_render_x86_64
  lipo -create /tmp/pdf_render_arm64 /tmp/pdf_render_x86_64 -output slidepad/bin/slidepad-pdf-render
  ```

### 2. 编译安装 Mac 端（`SlidePadMac`）

1. 用 Xcode 打开 `SlidePadMac/SlidePadMac.xcodeproj`。
2. 在 **Signing & Capabilities** 中选择你自己的 Apple 开发者账号（免费个人 Apple ID 即可），并将 Bundle Identifier 改为你自己的前缀（例如 `com.yourname.slidepad.mac`）。
3. 选择 **Product → Build / Archive**（或直接 Run），将生成的 `SlidePad Mac.app` 拖入 `/Applications`。

### 3. 编译安装 iPad 端（`SlidePadApp`）

1. 用 Xcode 打开 `SlidePadApp/SlidePadApp.xcodeproj`。
2. 在 **Signing & Capabilities** 中选择你的 Apple 开发者账号并修改 Bundle Identifier（例如 `com.yourname.slidepad`）。
3. 连接你的 iPad（支持 Apple Pencil / Apple Pencil Pro），点击 Run 安装到设备。

### 4. 配置 CLI 与 AI MCP（可选）

```bash
chmod +x slidepad/cli.py
ln -sf "$(pwd)/slidepad/cli.py" /usr/local/bin/slidepad
slidepad status
```

在支持 MCP 的 AI 客户端（Antigravity / Claude / Codex 等）中加入：

```json
{
  "mcpServers": {
    "slidepad": {
      "command": "/usr/local/bin/slidepad",
      "args": ["mcp"]
    }
  }
}
```

更多 CLI 与 MCP 用法详见 [slidepad/CLI.md](slidepad/CLI.md)。

---

## 开源协议 · License

本项目采用 [MIT License](LICENSE) 开源，欢迎自由使用、修改与分享。
