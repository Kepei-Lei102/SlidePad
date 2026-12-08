# SlidePad (Swift 原生 iPadOS App)

专为 CS & 数学教学打造的 iPadOS 原生演示手写板（SwiftUI + `PencilKit` + `WKWebView` + `PDFKit` + `Network.framework`）。

## 安装到你的 iPad（3 步）

1. 双击打开 [`SlidePadApp.xcodeproj`](./SlidePadApp.xcodeproj)。
2. 左侧选中 `SlidePadApp` → Target `SlidePad` → **Signing & Capabilities**：
   - 勾选 **Automatically manage signing**，选择你的 Apple Developer **Team**；
   - 如提示 Bundle Identifier 被占用，把 `com.slidepad.presenter` 改成你自己的前缀（如 `com.kepei.slidepad`）。
3. 顶部设备栏选择你的 iPad（如 `Kepei’s iPad`），按 **⌘R** 安装即可（付费开发者账号有效期 1 年，无需 7 天重签）。

## 两种上课模式

### 模式 A：Mac 接 HDMI / 腾讯会议共享屏幕 + iPad 当无线手写板（主力模式）
1. 在 Mac 上双击 `../slidepad/Start-SlidePad.command`，打开「投屏大屏端 (Stage)」拖到外接 HDMI 或共享窗口。
2. 打开 iPad 上的 **SlidePad App**：左侧「自动发现的 Mac 投屏端」会通过 **Bonjour** 自动出现你的 Mac（无需扫码、无需输 IP），点一下 **连接** 即可。
3. 点选任意 HTML 课件（`_Both` 支持一键 `IG 路线` / `AL 路线`），iPad 用原生 **120Hz Apple PencilKit** 写板书、双击笔杆切橡皮、手指滑动翻页/点按钮，Mac 大屏原生 4K 矢量同步显示。

### 模式 B：iPad 直接 AirPlay / HDMI 讲考题（超越 GoodNotes 的教学功能）
1. 在首页左侧打开任意本地 / iCloud 课件目录，或直接打开任意考题 PDF（若同目录有 `*_ANSWERS.pdf`，会自动配对）。
2. **私密教师答案抽屉（「偷看答案」）**：在 iPad 右侧拉出参考答案/评分标准对照讲题，**外接 HDMI / AirPlay 大屏 100% 隐藏**，学生完全看不到。
3. **CS & 数学矢量作图套件（「作图套件」）**：
   - **数学 & 几何**：直角坐标系（带网格/箭头/Oxy）、圆/椭圆、直角三角形（带直角符号）、带 0°/45°/90° 角度吸附的直线箭头与虚线辅助线、方框。
   - **CS 专属图示**：8-bit 二进制权重格（`128..1`）、带下标数组条（`0..7`）、真值表/Trace Table、树/图圆节点、链表双格节点（`Data | Next`）。
   - 单点放置默认尺寸，或直接拖动自由缩放，且同步到 Mac 4K 大屏同样是超清矢量。
4. **答案揭示遮帘（「遮帘」）**：一键盖住下半部分题目或解析，拖动金色把手逐行揭晓。
5. **原生 4K 外接屏双屏输出**：插 HDMI 或开启 AirPlay 扩展显示时，外接屏自动切换为无工具栏纯净 4K 画面，实时共享原生 `PencilKit` 笔迹。
