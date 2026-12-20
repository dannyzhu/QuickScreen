# QuickScreen 软件完整设计文档

QuickScreen 是一款面向 **Android 电视 / 电视盒子、macOS、Windows 与 iOS（原生 AirPlay）** 的开源跨平台投屏与无线扩展副屏软件套件，采用**纯局域网单机自治架构**（无强制云端依赖），同时覆盖**企业会议室 / 酒店商显 / 展厅大屏**与**家庭客厅无线副屏**两大核心场景。

---

## 文档导航

| 文档 | 内容说明 |
| :--- | :--- |
| [电视发现恢复与视频直投](./tv-discovery-and-video.md) | 组播健康检查、外部验收、4K 选轨和调试栏说明 |
| **[PRD.md](./PRD.md)** | **正式中文产品需求文档（PRD v1.2）**：整合全部产品背景、北极星 SLA、用户旅程、四端架构、全量编号功能需求（`FR-TV/WEB/MAC/WIN/IOS`）与验收标准、12 类异常边界矩阵、非功能性需求与 Phase 1/2 交付状态 |
| [01-product-and-ux-spec.md](./01-product-and-ux-spec.md) | 全端产品功能规范、Android TV 三套待机布局与品牌定制（含 Logo 与公司名尺寸实时缩放）、手机扫码 Web 配置页、macOS/Windows 主窗口与菜单栏交互、iOS AirPlay 使用流程 |
| [02-system-architecture.md](./02-system-architecture.md) | 三端分层系统架构、Rust `quickscreen-core` 跨平台核心与 UniFFI 边界、Android TV 双引擎共享硬解渲染管线、macOS 零驱动虚拟副屏与音频截获、Windows `WGC + IddCx + WASAPI` 架构 |
| [03-protocol-and-api-spec.md](./03-protocol-and-api-spec.md) | mDNS 服务发现字典、6 位房间快连码可逆位打包算法、`QuickScreen Direct` 控制信令与 16 字节低延迟 UDP 媒体封包协议、TV 嵌入式 Web/WebSocket API 与 `QuickScreenConfig` JSON Schema |
| [04-roadmap-and-build-plan.md](./04-roadmap-and-build-plan.md) | Monorepo 目录树、Rust/NDK/Swift/Tauri 跨平台交叉编译与签名公证链路、6 阶段工程里程碑与端到端性能验收测试矩阵 |
| [05-v1-pre-device-review.md](./05-v1-pre-device-review.md) | 1.0 首版真机测试前评审，含方案、各端 UI 与交互、工程质量、发布风险、[实测记录与回归补丁](./review-v1/README.md)及[真机验收表](./review-v1/device-checklist.md) |
| [06-v1-fix-review.md](./06-v1-fix-review.md) | 1.0 整改复审，含首轮逐项对照、剩余风险、验收条件、[模拟器截图与实测](./review-v2/README.md)及 [7 项新增回归补丁](./review-v2/regression.patch) |
| [../prototype/index.html](../prototype/index.html) | 离线可运行的交互式高保真多端原型工作台（实时联动体验 TV 三套布局、Logo/公司名字号滑块、手机扫码配置、macOS 菜单栏与主窗口、iOS AirPlay 流转） |

---

## 平台矩阵与最低系统基线

| 平台 | 角色 | 技术栈 | 最低系统基线 | 架构与分发 | 落地阶段 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Shared Core** | 发现、控制信令、低延迟流媒体协议核心 | Rust (`tokio`, `mdns-sd`, `rustls`, `uniffi`) | 随宿主平台 | 静态库 / 动态库 (Swift / Kotlin / Rust 原生) | Phase 1 |
| **Android TV / 盒子** | 投屏接收端 + 待机展示端 + 嵌入式 Web 配置端 | Kotlin + Jetpack Compose for TV + JNI (`UxPlay` + `quickscreen-core`) + `MediaCodec` + `Media3 ExoPlayer` + Ktor CIO | **Android 8.0+ (API 26)** | **`arm64-v8a` + `armeabi-v7a` 双架构 APK** | Phase 1 |
| **macOS 客户端** | 桌面镜像、无线副屏 & 单应用窗口共享发送端 | 原生 Swift 6 + SwiftUI / AppKit + `ScreenCaptureKit` (`SCContentFilter(desktopIndependentWindow:)`) + `CGVirtualDisplay` + `VideoToolbox` + `CATapDescription`（全系统 / 单进程隐私音频） | **macOS 14.2+ (Sonoma)** | Universal Binary (`arm64` + `x86_64`)，Developer ID 签名与 Apple 公证 DMG | Phase 1 |
| **iOS / iPadOS** | 免安装原生投屏端 | 苹果系统原生 AirPlay（无需安装 App） | iOS 14+ / iPadOS 14+ | 系统控制中心屏幕镜像 / 视频直投 / 音频输出 | Phase 1 |
| **Windows 客户端** | 桌面镜像 & 无线副屏发送端 | Rust + Tauri v2 + `Windows.Graphics.Capture` + Media Foundation HW MFT + `WASAPI` + 开源已签名 `IddCx` VDD | **Windows 10 2004+ / Windows 11** | `x64` / `ARM64`（MSI 安装包内置驱动 + 免驱动镜像绿色版） | Phase 2 |

---

## 开源双层许可证边界

由于 Android TV 端通过 JNI 链接成熟的开源 AirPlay 接收引擎 `UxPlay`（`GPL-3.0` 协议），仓库采用清晰的分层开源授权，既完全合规，又让核心协议库与桌面端保持宽松授权：

| 模块目录 | 许可证 | 原因说明 |
| :--- | :--- | :--- |
| `core/` (`quickscreen-core`) | `MIT OR Apache-2.0` | 自研 Rust 协议核心，与 GPLv3 向上兼容，也可被任意桌面/第三方项目复用 |
| `macos/` | `MIT OR Apache-2.0` | 仅链接系统框架与 `quickscreen-core`，不含 GPL 代码 |
| `windows/` | `MIT OR Apache-2.0` | 仅链接系统框架、`quickscreen-core` 及外部独立安装驱动，不含 GPL 代码 |
| `android-tv/` | `GPL-3.0-or-later` | 通过 JNI 集成 `UxPlay` C 核心实现高兼容性 AirPlay 2 镜像/音频/HLS 接收 |

---

## 核心架构决策汇总（ADR 索引）

以下 21 项决策经过三轮设计推演全部确认，构成各子文档的唯一约束基准：

| 编号 | 决策主题 | 最终结论 |
| :--- | :--- | :--- |
| **ADR-01** | 部署模式 | 商业办公（会议室/酒店/展厅）与家庭通用，采用**纯局域网单机自治架构**，无强制云端服务 |
| **ADR-02** | 开源与协议栈 | 开源项目；Android TV 集成成熟开源 `UxPlay` (JNI) + `Media3 ExoPlayer` 加速 AirPlay 兼容落地 |
| **ADR-03** | 分阶段交付 | 设计一次覆盖三端；研发 Phase 1 先闭环 `core + android-tv + macOS`，Phase 2 交付 `windows` |
| **ADR-04** | 双协议接收架构 | TV 端同时运行 **AirPlay Receiver**（服务 iOS/访客 Mac）与 **`QuickScreen Direct`**（服务 Mac/Win 客户端），共享硬解渲染管线 |
| **ADR-05** | AirPlay 能力边界 | 全模式支持：屏幕镜像 + HLS/MP4 视频 URL 直投（ExoPlayer）+ 纯音频 RAOP（FairPlay 硬件 DRM 除外） |
| **ADR-06** | 手机配置服务端 | 电视端内置本地嵌入式 HTTP/WebSocket 服务器（Ktor CIO），扫码局域网直连，无外网也能配 |
| **ADR-07** | 命名语义与广播 | 「名称」= 公司/品牌/欢迎主标题；「当前房间名称」= 空间名且默认作为 AirPlay/桌面端发现名（支持高级覆盖） |
| **ADR-08** | 技术栈组合 | Rust `quickscreen-core` (UniFFI) + Android Kotlin/Compose + macOS Swift 原生 + Windows Rust/Tauri v2 |
| **ADR-09** | 扫码配置安全 | 默认免密开箱即用；支持可选设置**管理员密码**及**隐藏左下角二维码**（遥控器可重新呼出） |
| **ADR-10** | 投屏防误投与抢占 | 可选 4 位动态/固定投屏 PIN 码；默认**后投抢占**（可切先到先得锁）；V1 专注单路全屏超低延迟 |
| **ADR-11** | TV 待机多布局 | 内置 3 套布局（经典左右分栏 / 全屏沉浸壁纸 / 会议室投屏指引），支持多图轮播与深/浅/自动毛玻璃主题 |
| **ADR-12** | 品牌、排版与二维码定制 | **公司名称可配置且字号可调（`18–64sp`）**；**支持上传/热替换公司 Logo 置于名称正上方且尺寸可调（`24–160dp`）**；**当前时间（`32–96sp`）、日期星期（`12–32sp`）、当前房间/会议室名称（`16–48sp`）均支持实时调整字号**；**右侧信息区支持居左/居中对齐，以及宽度（`24–58%`）、上下左右独立边距（`0–96dp`）与卡片背景不透明度（`0–100%`）实时定制**；**左下角二维码支持 `24–180dp` 尺寸调节及「二维码 + 文字说明 / 仅显示二维码」切换** |
| **ADR-13** | 信息栏扩展与传图 | 核心四项固定 + 可选日期星期/Wi-Fi 提示/快连码/欢迎语开关；浏览器端自动压缩大图后上传，WebSocket 秒级热更新 |
| **ADR-14** | 遥控器与系统常驻 | 支持开机自启、WakeLock 防休眠与可选 OLED 像素微移；待机零焦点框，按 `OK/Menu` 呼出隐藏运维抽屉 |
| **ADR-15** | 桌面端画面规格与投屏模式 | 支持 3 种桌面投屏模式：**镜像屏幕 (`mirror`)**、**作为扩展副屏 (`extend`)** 与 **共享应用窗口 (`app_window`)**；默认 `1080p@60fps`，可选 `4K@60fps` 与 macOS `4K HiDPI` 副屏；**镜像模式仅保留「保持原屏比例」与「适配电视 16:9」（`1920×1080 @ 2x` Retina HiDPI 虚拟主屏原生硬件镜像）两种 1:1 无拉伸比例（移除拉伸模式），断开或切回自动恢复原生分辨率**；单应用窗口模式基于 `SCContentFilter(desktopIndependentWindow:)` 仅共享指定窗口，隔离其他桌面窗口与系统弹窗通知 |
| **ADR-16** | 桌面端音频策略与隐私隔离 | 开启「声音通过电视播放」时默认**自动静音电脑本机扬声器**（macOS 14.2+ 零驱动 `CATapDescription`），断开瞬时恢复；在 **共享应用窗口 (`app_window`)** 模式下自动切换为单应用进程隐私音频路由（`CATapDescription(stereoMixdownOfProcesses:)`），仅转发目标应用声音、屏蔽微信/邮件等其他应用提示音；支持高级双出声开关 |
| **ADR-17** | 桌面端窗口形态 | 主窗口 + 菜单栏/托盘 Popover 双形态同步驻留；关闭主窗口最小化到菜单栏，支持纯菜单栏隐藏 Dock 模式 |
| **ADR-18** | 跨网段连接兜底 | mDNS 自动发现为主，提供 **6 位房间快连码** 与手动 IP 直连及常用电视收藏，绕过企业跨 VLAN 组播隔离 |
| **ADR-19** | 投屏纯净度与保活 | 仅切态弹出 2.5s 轻提示，投屏全程零水印；Wi-Fi 闪断时保持电脑虚拟副屏 **15 秒不销毁**并在后台自动重连 |
| **ADR-20** | Windows 虚拟屏策略 | 安装包集成成熟开源已签名 `IddCx` 驱动；免安装绿色版免驱动优雅降级为镜像模式，点击副屏时引导一键装驱动 |
| **ADR-21** | 兼容、克隆与升级 | TV 输出 32/64 位双架构 APK；支持 `.qsbackup.zip` 配置与图片一键导出/导入克隆；支持 GitHub Releases 检查与局域网上传 APK 更新 |
