# 04. Monorepo 工程结构、构建链路与实施路线图 (Roadmap & Build Plan)

本文档定义 QuickScreen 的 Monorepo 目录规范、各平台交叉编译与签名分发流水线、分阶段实施里程碑（Phase 1 优先 Android TV + macOS，Phase 2 交付 Windows）以及核心性能验收指标。

---

## 1. 目标 Monorepo 目录结构

```text
quickscreen/
├── req.md                              # 原始产品需求输入
├── README.md                           # 仓库开源主页与快速上手
├── LICENSE-MIT                         # core / macos / windows 宽松协议
├── LICENSE-APACHE                      # core / macos / windows 宽松协议
├── docs/                               # 全套软件设计规范文档
│   ├── README.md
│   ├── 01-product-and-ux-spec.md
│   ├── 02-system-architecture.md
│   ├── 03-protocol-and-api-spec.md
│   └── 04-roadmap-and-build-plan.md
├── prototype/                          # 交互式高保真多端设计原型工作台
│   ├── index.html
│   ├── styles.css
│   └── app.js
├── core/                               # Rust 跨平台协议共享核心 (MIT OR Apache-2.0)
│   ├── Cargo.toml
│   ├── uniffi-bindgen/                 # 自动生成 Swift / Kotlin FFI 绑定工具
│   └── crates/
│       └── quickscreen-core/
│           ├── src/discovery.rs        # mDNS (_quickscreen._tcp) & 6位快连码编解码
│           ├── src/control.rs          # TLS 1.3 控制通道、PIN HMAC、15s RESUME
│           ├── src/media_tx.rs         # 16B UDP 分片封包、256 包重传缓存、TCP 回退
│           ├── src/media_rx.rs         # 抖动缓冲、帧重组、NACK/FORCE_IDR
│           └── src/ffi.rs              # UniFFI 导出接口与回调 Trait
├── android-tv/                         # Android TV / 电视盒子端 (GPL-3.0-or-later)
│   ├── LICENSE-GPL3
│   ├── build.gradle.kts
│   ├── web-admin/                      # 手机扫码 H5 配置前端源码（构建产物输出至 assets）
│   └── app/
│       ├── src/main/cpp/               # CMake + UxPlay JNI 桥接层 (arm64-v8a & armeabi-v7a)
│       └── src/main/java/com/quickscreen/tv/
│           ├── coordinator/            # CastSessionCoordinator 双引擎状态机与抢占仲裁
│           ├── airplay/                # UxPlay JNI 封装 + Media3 ExoPlayer HLS 播放
│           ├── media/                  # LowLatencySurfaceDecoder (MediaCodec) & AudioSink
│           ├── web/                    # Ktor CIO 嵌入式 HTTP/WebSocket 服务与备份克隆
│           ├── config/                 # QuickScreenConfig 持久化与媒体存储管理
│           └── ui/                     # Jetpack Compose 3套布局、实时缩放、遥控器抽屉
├── macos/                              # macOS 原生客户端 (MIT OR Apache-2.0)
│   ├── QuickScreen.xcodeproj
│   └── Sources/
│       ├── App/                        # SwiftUI 主窗口 + MenuBarExtra + NSApplication 驻留
│       ├── Display/                    # CGVirtualDisplay ObjC 桥接 + HiDPI + 15s 保活器
│       ├── Capture/                    # ScreenCaptureKit (NV12 60fps) + VideoToolbox 硬编
│       ├── Audio/                      # macOS 14.2+ CATapDescription 零驱动截获与静音
│       └── CoreBridge/                 # UniFFI 生成的 QuickScreenCore.swift
├── windows/                            # Windows 客户端 (Phase 2 · MIT OR Apache-2.0)
│   ├── src-tauri/                      # Tauri v2 + 直接链接 quickscreen-core
│   │   ├── src/capture.rs              # Windows.Graphics.Capture + Media Foundation MFT
│   │   ├── src/audio.rs                # WASAPI Loopback + IAudioEndpointVolume 静音守护
│   │   └── src/vdd.rs                  # 开源已签名 IddCx 虚拟显示器控制与免驱降级检测
│   ├── installer/                      # MSI/NSIS 打包脚本（内置已签名 IddCx VDD 组件）
│   └── ui/                             # 轻量 WebView2 主窗口与系统托盘 Popover
└── scripts/                            # 统一构建、交叉编译与发布自动化脚本
    ├── build-core-android.sh           # cargo-ndk 构建 arm64-v8a + armeabi-v7a
    ├── build-core-macos.sh             # 构建 arm64 + x86_64 XCFramework
    └── release-macos.sh                # Developer ID 签名 + Apple 公证 DMG
```

---

## 2. 跨平台工具链与构建签名流水线

### 2.1 Rust 共享核心交叉编译
- **Android 目标（同时兼容 64 位与老旧 32 位智能电视/盒子）**：
  - 安装目标：`rustup target add aarch64-linux-android armv7-linux-androideabi`
  - 构建输出：通过 `cargo-ndk -t arm64-v8a -t armeabi-v7a -o android-tv/app/src/main/jniLibs build --release` 生成双架构 `libquickscreen_core.so`，并运行 `uniffi-bindgen generate --language kotlin` 输出 Kotlin 绑定。
- **macOS Universal 目标**：
  - 安装目标：`rustup target add aarch64-apple-darwin x86_64-apple-darwin`
  - 使用 `lipo` 合并静态库并打包为 `QuickScreenCore.xcframework`，运行 `uniffi-bindgen generate --language swift` 输出 Swift 6 绑定。
- **Windows 目标（Phase 2）**：
  - `x86_64-pc-windows-msvc` 与 `aarch64-pc-windows-msvc` 原生 Cargo Workspace 编译，零 FFI 额外工具链。

### 2.2 Android TV 原生 NDK 与双架构 APK 构建
- NDK CMake 交叉编译 `UxPlay` 协议核心 + 精简 OpenSSL/BoringSSL，设置 `abiFilters("arm64-v8a", "armeabi-v7a")`；
- 先构建 `android-tv/web-admin` 生成极简静态资源拷贝至 `app/src/main/assets/web-admin/`；
- Gradle 输出 `QuickScreen-TV-v<ver>-universal.apk`（同时支持按 ABI 拆分瘦身包，方便低配盒子局域网秒传升级）。

### 2.3 macOS 签名、权限与 Apple 公证分发
- **Entitlements**：关闭 App Sandbox（因使用 `CGVirtualDisplay` 与 `CATapDescription`），开启 Hardened Runtime（`com.apple.security.cs.allow-jit` 不需要，仅需网络客户端与音频捕获权限描述）。
- **Info.plist 必填描述键**：
  - `NSScreenCaptureUsageDescription`（屏幕镜像与虚拟副屏画面采集）
  - `NSAudioCaptureUsageDescription`（系统声音转发至电视并静音本机扬声器）
  - `NSLocalNetworkUsageDescription` + `NSBonjourServices`（含 `_quickscreen._tcp`）
- **发布命令链**：`xcodebuild archive` → `codesign --options runtime --timestamp --sign "Developer ID Application: ..."` → 制作 DMG → `xcrun notarytool submit --wait` → `xcrun stapler staple`。

### 2.4 Windows 安装包与便携版（Phase 2）
- **标准版（`.msi` / `.exe`）**：NSIS/WiX 安装时请求一次 UAC 管理员权限，静默安装开源已签名 `IddCx` 虚拟显示驱动组件；卸载时干净移除虚拟显示器实例。
- **免安装绿色便携版（`.zip`）**：不触发 UAC，默认解锁「镜像屏幕 + 声音转发」，在用户首次点击「扩展副屏」时引导一键下载/提权安装虚拟显示驱动。

---

## 3. 分阶段实施里程碑

### Phase 1：Android TV + macOS 全链路闭环（核心优先交付）

| 里程碑 | 核心交付内容 | 完成判定标准 (DoD) |
| :--- | :--- | :--- |
| **M1: `quickscreen-core` 协议闭环** | mDNS 发现、6 位快连码算法、TLS 控制信令、16B UDP 媒体分片与 NACK/TCP 回退、UniFFI Swift/Kotlin 绑定 | 本地环回压测 1080p60/4K60 模拟流，核心协议开销 `< 5ms`；快连码单测 100% 覆盖三类私网段与 CRC4 容错 |
| **M2: Android TV 待机大屏与扫码 Web 配置** | 3 套待机布局、Logo 上传与 `24–160dp` 实时滑块、公司名与 `18–64sp` 实时滑块、浏览器大图自动压缩、Ktor Web/WS 服务、遥控器隐藏抽屉 | 手机扫码修改任意品牌/布局/字号参数，电视端 `< 100ms` 无刷新生效；修改房间名同步刷新 mDNS 广播 |
| **M3: Android TV AirPlay 双模式兼容** | `UxPlay` JNI 移植（32/64 位）、共享 `MediaCodec` 硬解镜像、`Media3 ExoPlayer` HLS/MP4 直投 + 遥控器 OSD、RAOP 纯音频 | 实测 iPhone / iPad / Mac 原生屏幕镜像、Safari/B站视频直投、Apple Music 音频播放稳定无闪退 |
| **M4: macOS 原生客户端闭环** | 主窗口 + `MenuBarExtra` 同步 Popover、`ScreenCaptureKit` 镜像选屏、`CGVirtualDisplay` 1080p60/4K60/4K HiDPI 副屏与排列记忆、`CATapDescription` 音频转发与自动静音、15s 断网保活 | 无线副屏端到端玻璃到玻璃延迟 P95 `< 35ms`；开关电视声音本机无回声且断开秒恢复；拔网线/关 Wi-Fi 10s 内恢复时副屏窗口不弹回主屏 |
| **M5: 安全、抢占、克隆与运维打磨** | 管理员密码、隐藏二维码、4 位投屏 PIN、后投抢占 / 先到先得锁、`.qsbackup.zip` 导入导出、局域网上传 APK 更新、开机自启与 OLED 像素微移 | 在 1GB RAM / 32 位 Android 9 电视盒子连续待机 24 小时内存 `< 120MB`、无 OOM；跨房间配置克隆 `< 5 秒` |

### Phase 2：Windows 客户端交付

| 里程碑 | 核心交付内容 | 完成判定标准 (DoD) |
| :--- | :--- | :--- |
| **M6: Windows 客户端与 `IddCx` 副屏** | Tauri v2 主窗口 + 托盘 Popover、`WGC` + Media Foundation 硬件编码、`WASAPI Loopback` 音频与静音守护、`IddCx` 虚拟屏热插拔与免驱降级提示 | Windows 10/11（NVIDIA / AMD / Intel 核显）实现 1080p60/4K60 镜像与扩展副屏；未装驱动绿色版镜像模式 100% 可用 |

---

## 4. 关键性能预算与验收测试矩阵

| 验收维度 | 目标指标 | 验证方式 |
| :--- | :--- | :--- |
| **局域网 5GHz Wi-Fi / 有线端到端延迟** | P50 `<= 25ms`，P95 `<= 35ms`（1080p@60fps） | 高速相机同框拍摄 Mac 主屏与 TV 副屏毫秒计时器 |
| **4K HiDPI 无线副屏稳定性** | 连续运行 2 小时零花屏、零音画明显漂移（`< 40ms`） | IDE 编码 + 4K 视频播放混合负载压力测试 |
| **低配电视盒子待机内存占用** | 待机轮播多张海报时常驻 RSS `<= 120MB` | `adb shell dumpsys meminfo` 连续采样 24 小时 |
| **本机音频静音安全恢复** | 正常断开、被抢占、强制 `kill -9` 客户端后 Mac/Win 本机声音 100% 恢复 | 强杀进程恢复回归测试 |
| **跨 VLAN 屏蔽组播场景** | 屏蔽 UDP 5353 后，输入 6 位快连码或 IP 可在 `< 2s` 内建链投屏 | 跨子网路由隔离环境实测 |
