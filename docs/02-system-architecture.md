# 02. 三端系统架构与核心技术实现方案 (System Architecture)

本文档定义 QuickScreen 的总体分层架构、跨平台 Rust 共享协议核心 (`quickscreen-core`) 以及 **Android TV、macOS、Windows** 三端的核心底层实现机制。

---

## 1. 系统总体分层架构

QuickScreen 采用 **「Rust 跨平台协议核心 + 各端原生系统能力与 UI」** 的混合架构：
- **协议一致性**：三端共用同一份 Rust 源码实现局域网发现、6 位快连码解析、TLS 控制信令、低延迟 UDP 音视频流封包与丢包重传，彻底避免三端协议漂移。
- **平台极致体验**：虚拟副屏、低延迟硬件编解码、无驱音频截获、电视遥控器焦点等强平台耦合能力全部采用原生 API 实现。

```mermaid
flowchart TB
    subgraph Senders["发送端 (Clients)"]
        ios["iOS / iPadOS / 访客 Mac (原生 AirPlay)"]
        mac["macOS 客户端 (Swift 6 + SwiftUI/AppKit)"]
        win["Windows 客户端 (Rust + Tauri v2)"]
    end

    subgraph Core["跨平台共享核心 (quickscreen-core · Rust · MIT/Apache-2.0)"]
        mdns["mDNS Discovery & Quick-Connect Code"]
        ctrl["TLS 1.3 Control & PIN Auth"]
        rtp["Low-Latency UDP Media / NACK / TCP Fallback"]
        uniffi["UniFFI Bindings (Swift / Kotlin / Native Rust)"]
    end

    subgraph TV["Android TV / 电视盒子 (Kotlin + Compose · GPL-3.0)"]
        coord["CastSessionCoordinator (仲裁与抢占状态机)"]
        uxplay["Engine A: UxPlay C Core (JNI)"]
        qsd["Engine B: QuickScreen Direct (UniFFI/JNI)"]
        decoder["共享低延迟硬解渲染 (MediaCodec + SurfaceView + AudioTrack)"]
        exo["AirPlay 视频直投播放器 (Media3 ExoPlayer)"]
        web["嵌入式 Ktor CIO Web/WS Server + 本地存储"]
    end

    mobile["手机浏览器 (扫码配置 H5 SPA)"]

    mac --> uniffi
    win --> uniffi
    uniffi --> mdns
    uniffi --> ctrl
    uniffi --> rtp

    ios -- "AirPlay Mirror / HLS / RAOP" --> uxplay
    rtp -- "UDP 7891 / TCP 7890" --> qsd
    ctrl -- "Control / Keep-Alive" --> qsd

    uxplay --> coord
    qsd --> coord
    coord --> decoder
    uxplay -- "/play HLS/MP4 URL" --> exo
    mobile -- "LAN HTTP / WebSocket :9980" --> web
    web -- "实时热更新配置与广播名" --> coord
```

---

## 2. 跨平台共享协议核心 (`quickscreen-core`, Rust)

`quickscreen-core` 是独立 Cargo Workspace Crate（`MIT OR Apache-2.0`），对外通过 **`UniFFI`** 自动生成线程安全的 **Swift (`async/await`)** 与 **Kotlin (`coroutines`)** 绑定，Windows 端作为普通 Rust 依赖直接调用。

### 2.1 内部模块划分

| 模块 | 职责与核心依赖 | 关键设计要点 |
| :--- | :--- | :--- |
| `discovery` | 基于纯 Rust `mdns-sd` 实现 `_quickscreen._tcp.local.` 广播与监听，集成 6 位房间快连码编解码器 | 自动处理网络接口热插拔（Wi-Fi ↔ 有线切换），去重同一设备多网卡 IP（优先有线 IPv4） |
| `control` | 基于 `tokio` + `rustls`（TLS 1.3 TOFU 自签证书）建立控制信令通道 | 支持 4 位 PIN 的 HMAC-SHA256 质询防重放、会话令牌签发与 **15 秒断网宽限期无缝恢复 (`RESUME_SESSION`)** |
| `media_tx` | 发送端低延迟分片封包器、Opus 音频打包、滑动窗口重传队列 | 单包载荷 `<= 1200 bytes`（规避局域网 IP 分片）；保留最近 256 个媒体包用于接收端 NACK 快速补发；支持网络拥塞回调动态降码率 |
| `media_rx` | 接收端低延迟抖动缓冲（Jitter Buffer）、帧重组器、丢包 NACK / 强制 IDR 请求 | 目标局域网缓冲 `< 12ms`；当检测到不可恢复丢包时立即发送 `FORCE_IDR`，避免花屏扩散 |
| `transport_fallback` | UDP 连通性探测与 TCP 交错通道回退 | 握手时向 UDP 7891 发探测包；若企业防火墙禁用 UDP，500ms 内无缝回退到 TCP 7890 交错传输媒体流 |
| `ffi` | `UniFFI` 接口定义层 | 采用零拷贝 `Vec<u8>` / DirectByteBuffer 回调将完整的 Annex-B H.264/HEVC 帧与 PCM/Opus 音频帧交给宿主平台硬解 |

### 2.2 UniFFI 核心抽象接口（概念签名）

```rust
// 发送端核心 Trait 回调（由 macOS Swift / Windows Rust 实现）
pub trait SenderEventHandler: Send + Sync {
    fn on_device_discovered(&self, device: DiscoveredTv);
    fn on_device_lost(&self, device_id: String);
    fn on_state_changed(&self, state: SessionState);
    fn on_force_keyframe_requested(&self);
    fn on_bitrate_hint(&self, target_kbps: u32);
    fn on_preempted(&self, new_caster_name: String);
}

// 接收端核心 Trait 回调（由 Android TV Kotlin 实现）
pub trait ReceiverMediaSink: Send + Sync {
    fn on_session_request(&self, req: IncomingSession) -> AdmissionResult;
    fn on_video_frame(&self, frame: EncodedVideoFrame);
    fn on_audio_packet(&self, packet: EncodedAudioPacket);
    fn on_mode_switched(&self, mode: CastMode, width: u32, height: u32, fps: u32);
    fn on_reconnect_grace_started(&self, remaining_sec: u32);
    fn on_session_ended(&self, reason: EndReason);
}
```

---

## 3. Android TV 端架构 (`android-tv/`, Kotlin + NDK)

### 3.1 会话仲裁与抢占状态机 (`CastSessionCoordinator`)

Android TV 同时承载 `UxPlay`（AirPlay）和 `QuickScreen Direct` 两个入口，必须由单一状态机协调硬件解码器（`MediaCodec`）与 `SurfaceView` 的所有权，确保任何时刻只有一路全屏解码管线活跃，杜绝低配电视盒子多实例硬解崩溃。

```mermaid
stateDiagram-v2
    [*] --> IDLE : "启动展示待机布局"
    IDLE --> PIN_CHALLENGE : "收到新连接 (已开启 PIN)"
    IDLE --> CASTING_QSD : "QuickScreen Direct 免密通过"
    IDLE --> CASTING_AP_MIRROR : "AirPlay 镜像连接"
    IDLE --> CASTING_AP_VIDEO : "AirPlay /play HLS URL"
    IDLE --> CASTING_AP_AUDIO : "AirPlay RAOP 纯音频"

    PIN_CHALLENGE --> CASTING_QSD : "PIN 校验成功"
    PIN_CHALLENGE --> IDLE : "PIN 失败或超时"

    CASTING_QSD --> RECONNECT_GRACE : "Wi-Fi 瞬时丢包/断链"
    RECONNECT_GRACE --> CASTING_QSD : "15s 内 RESUME_SESSION 成功"
    RECONNECT_GRACE --> IDLE : "15s 超时或主动取消"

    CASTING_QSD --> CASTING_AP_MIRROR : "LAST_WINS 抢占 (通知旧发送端)"
    CASTING_AP_MIRROR --> CASTING_QSD : "LAST_WINS 抢占 (断开 UxPlay)"
    CASTING_AP_VIDEO --> CASTING_QSD : "LAST_WINS 抢占 (释放 ExoPlayer)"

    CASTING_QSD --> IDLE : "用户断开 / 电脑休眠"
    CASTING_AP_MIRROR --> IDLE : "iOS 停止镜像"
    CASTING_AP_VIDEO --> IDLE : "播放结束 / 遥控器返回"
    CASTING_AP_AUDIO --> IDLE : "停止音频投送"
```

### 3.2 双引擎与共享低延迟渲染管线

1. **Engine A — AirPlay Receiver (`UxPlay` JNI 封装)**：
   - 通过 Android NDK CMake 编译 `UxPlay` C 核心（同时生成 `arm64-v8a` 与 `armeabi-v7a` `.so`），移除桌面端 GStreamer 依赖，改由 JNI 直接回调 Kotlin/NDK 层。
   - **mDNS 同步**：使用 Android `NsdManager` 或内嵌轻量 DNS-SD 广播 `_airplay._tcp` 与 `_raop._tcp`，当用户在手机网页修改「当前房间名称」时自动注销并重新发布服务名。
   - **视频镜像解码**：`UxPlay` 解密 FairPlay 镜像帧（非 DRM 常规屏幕流）输出 H.264/HEVC NAL 单元 → 交给共享 `LowLatencySurfaceDecoder`。
   - **视频 URL 直投**：`UxPlay` 解析苹果 `/play` plist 请求中的 HLS/MP4 URL 及起始进度，回调交给 **AndroidX Media3 `ExoPlayer`**（启用本地反向事件上报播放进度、暂停、快进状态回 iOS 锁屏控制中心）。
   - **纯音频 RAOP**：解码 ALAC/AAC → 写入共享低延迟 `AudioTrack`，同时解析 DAAP 曲目元数据与封面图，在待机界面展示当前播放卡片。
2. **Engine B — `QuickScreen Direct` 接收器**：
   - 通过 `UniFFI` 启动 Rust `QuickScreenReceiver`，输出重组后的 H.264/HEVC Annex-B 帧与 Opus 解码后的 48kHz Stereo PCM。
3. **共享硬解与音频输出组件**：
   - **`LowLatencySurfaceDecoder`**：封装 `MediaCodec`，在 Android 11+ 配置 `MediaFormat.KEY_LOW_LATENCY = 1` 与厂商低延迟扩展键（高通/晶晨/瑞芯微常见低延迟解码参数），直接绑定到 `SurfaceView.holder.surface` 实现零纹理拷贝硬件合成。
   - **`LowLatencyAudioSink`**：采用 `AudioTrack.Builder().setPerformanceMode(PERFORMANCE_MODE_LOW_LATENCY)`（48kHz / 16-bit PCM / Stereo），根据视频帧 PTS 做轻量唇音同步（偏差 `> 40ms` 时平滑丢帧/补静音）。

### 3.3 嵌入式本地 Web 配置服务与持久化
- **Ktor CIO Server** 运行在独立前台服务（`ForegroundService`）中，监听 `0.0.0.0:9980`（端口冲突时自动递增探测并同步更新二维码 URL）。
- **静态前端**：轻量无框架或极简构建的响应式 H5 单页，打包在 `app/src/main/assets/web-admin/`。
- **实时联动**：手机端滑动「Logo 大小」或「公司名称字号」时，通过 `/ws/v1/events` WebSocket 发送节流预览指令，Compose UI 直接驱动 `StateFlow<QuickScreenUiState>` 实现零卡顿大屏缩放。
- **本地存储与克隆**：配置以原子写（先写 `.tmp` 再 `rename`）保存在 `filesDir/config.json`，媒体文件位于 `filesDir/media/`；导出 `.qsbackup.zip` 时打包 `config.json + media/`，导入时校验 JSON Schema 版本并支持勾选「保留本机房间名」。

### 3.4 Android TV 系统级常驻与国内盒子适配
- **32/64 位双架构**：全量编译 `armeabi-v7a` + `arm64-v8a`（解决大量 64 位芯片但刷写 32 位 Android TV OS 的国产电视与投影仪无法安装问题）。
- **开机自启**：监听 `BOOT_COMPLETED` 广播；针对 Android 10+ 后台启动 Activity 限制，在首次启用开机自启时引导授予「显示在其他应用上层 (`SYSTEM_ALERT_WINDOW`)」权限。
- **防休眠与防烧屏**：Activity 保持 `FLAG_KEEP_SCREEN_ON`；开启 OLED 保护后，待机根容器每 60 秒按李萨如微轨迹平滑平移 `±3dp`。

---

## 4. macOS 原生客户端架构 (`macos/`, Swift 6 + SwiftUI/AppKit)

最低基线 **macOS 14.2 (Sonoma)**，单 `.app` 拖入 `/Applications` 即用，**全程零内核扩展、零虚拟声卡驱动、零管理员密码安装**。

```mermaid
flowchart LR
    subgraph DisplayMode["画面来源选择 (3 种桌面模式)"]
        phys["物理显示器 (mirror · 镜像模式)"]
        vdisp["CGVirtualDisplay (extend · 扩展副屏 · HiDPI)"]
        appwin["SCContentFilter(desktopIndependentWindow:) (app_window · 共享应用窗口)"]
    end

    sck["ScreenCaptureKit (SCStream · 60fps NV12)"]
    vt["VideoToolbox (VTCompressionSession · HEVC/H.264 · Zero B-Frame)"]
    tap["CoreAudio CATapDescription (全局 / stereoMixdownOfProcesses 单应用隐私音频 · .muted)"]
    opus["Opus 编码器 (48kHz Stereo · 10ms 帧)"]
    core["quickscreen-core (Rust via UniFFI · UDP/TCP + 15s 重连保活)"]

    phys --> sck
    vdisp --> sck
    appwin --> sck
    sck --> vt
    vt --> core
    tap --> opus
    opus --> core
```

### 4.1 关键系统模块实现

1. **零驱动虚拟扩展副屏 (`CGVirtualDisplay` Objective-C Bridge)**：
   - 封装 CoreGraphics 私有类 `CGVirtualDisplayDescriptor`、`CGVirtualDisplay`、`CGVirtualDisplaySettings`、`CGVirtualDisplayMode`（因采用 Developer ID + Apple 公证 DMG 直发，非 Mac App Store 上架，完全合法可用）。
   - **排列位置记忆**：将目标电视的 `device_id` 哈希为稳定的 `uint32_t serialNum` 与固定 `vendorID/productID`，使 macOS `WindowServer` 自动记住用户上次把该电视拖在 MacBook 左/右/上方的位置。
   - **HiDPI 清晰文字模式**：设置 `settings.hiDPI = 1`，同时注册 `3840×2160@60Hz` 逻辑/物理模式与 `1920×1080@60Hz` 逻辑模式（底层以 4K 帧缓冲渲染 2x Retina 字体），办公看代码/PPT 极其锐利。
   - **15 秒网络闪断保活**：网络异常时不释放 `CGVirtualDisplay` 引用，仅暂停编码器推流并启动 Rust 层指数退避重连（`200ms → 500ms → 1s`，最多 15s）；仅在用户主动断开、收到 `NSWorkspace.willSleepNotification` / 锁屏事件或 15 秒超时时销毁虚拟显示器。
2. **超低延迟采集与硬编 (`ScreenCaptureKit` + `VideoToolbox`)**：
   - 使用 `SCStream` 支持三种桌面捕获模式：
     - `mirror`：捕获选定的物理 `SCDisplay`；
     - `extend`：捕获刚创建的虚拟 `CGVirtualDisplay` 对应 `SCDisplay`；
     - `app_window`：通过 `SCContentFilter(desktopIndependentWindow: targetWindow)` 仅捕获单个应用窗口（按窗口实际像素尺寸自适应流分辨率，彻底屏蔽其他窗口、桌面壁纸及系统通知弹窗）。
   - 统一配置 `minimumFrameInterval = 1/60s`、`pixelFormat = NV12`、`showsCursor = true`、`queueDepth = 3`。
   - 直接把 `CMSampleBuffer` 的 `CVPixelBuffer` 零拷贝送入 `VTCompressionSession`：
     - 优先协商 **HEVC (`kCMVideoCodecType_HEVC`)**，若电视不支持则自动回退 **H.264 High Profile**；
     - 强制关闭重排帧：`kVTCompressionPropertyKey_RealTime = true`、`kVTCompressionPropertyKey_AllowFrameReordering = false`（Zero B-Frames，消除编码端重排延迟）；
     - 收到 Rust 层 `on_force_keyframe_requested` 回调时，下一帧附带 `kVTEncodeFrameOptionKey_ForceKeyFrame = true`。
3. **零驱动系统音频截获、单应用隐私音频与本机静音 (`CATapDescription`)**：
   - **镜像 / 扩展副屏模式 (`mirror` / `extend`)**：使用 macOS 14.2+ 新增的 `CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcessObject])` 配合 `AudioHardwareCreateProcessTap`，挂入私有 CoreAudio Aggregate Device 读取全系统混音 PCM 流。
   - **共享应用窗口隐私音频模式 (`app_window`)**：将目标 `SCWindow` 所属应用的 PID 解析为 CoreAudio `AudioObjectID`（`kAudioHardwarePropertyTranslatePIDToProcessObject`），改用 `CATapDescription(stereoMixdownOfProcesses: [targetAppProcessObject])` 仅截获该应用的立体声混音，**其他后台应用（如 IM 聊天、邮件提醒、系统提示音）既不会泄露到会议室电视，也不会被静音干扰本机**。
   - 当用户开启「声音通过 QuickScreen 播放」且未勾选「本机同时发声」时，设置 `tapDescription.muteBehavior = .muted`——macOS 原生把对应音频独占路由到 Tap 流并静音物理扬声器，**无需篡改系统音量滑块**；断开投屏、切换目标窗口或 App 退出时 CoreAudio 自动重建/销毁进程 Tap，**绝不会出现崩溃后 Mac 永久没声音的隐患**。
4. **混合窗口与菜单栏生命周期 (`NSApplication`)**：
   - `MenuBarExtra` 常驻顶部菜单栏，共享同一个 Swift `@Observable CastController` 单例状态。
   - 主窗口关闭时拦截窗口销毁，仅隐藏窗口并保留后台发现与投屏；用户若在偏好设置启用「纯菜单栏模式」，动态调用 `NSApp.setActivationPolicy(.accessory)` 隐藏 Dock 图标。

---

## 5. Windows 客户端架构 (`windows/`, Phase 2 · Rust + Tauri v2)

最低基线 **Windows 10 2004+ / Windows 11**，直接将 `quickscreen-core` 作为原生 Rust crate 链接，无 FFI 序列化损耗。

1. **界面层（Tauri v2）**：轻量 WebView2 主窗口 + 原生系统托盘（System Tray Popover），关闭主窗口最小化至托盘。
2. **屏幕采集与 GPU 硬编**：
   - 使用 `Windows.Graphics.Capture`（WGC，支持多显示器与虚拟显示器，兼容性优于旧 DXGI）捕获 `ID3D11Texture2D`；
   - 通过 **Media Foundation Hardware MFT**（自动调度 NVIDIA NVENC / AMD AMF / Intel QuickSync）在 GPU 显存内完成零拷贝低延迟 H.264/HEVC 编码（`CODECAPI_AVLowLatencyMode = true`、`B-Frame = 0`）。
3. **音频采集与静音守护**：
   - 使用 `WASAPI Loopback` 采集系统默认渲染终端音频，经 Opus 编码推流；
   - 开启电视播放声音时通过 `IAudioEndpointVolume` 记录原静音态并静音物理输出（使用局部进程退出守护句柄 + Watchdog 确保异常退出时立即恢复本机声音）。
4. **虚拟扩展副屏 (`IddCx` 开源已签名驱动集成与优雅降级)**：
   - **标准安装包（MSI/NSIS）**：集成成熟开源已签名 `IddCx` 虚拟显示驱动（如 `Virtual-Display-Driver` 生态方案），安装期请求一次 UAC 管理员权限完成驱动注册；客户端通过命名管道/IOCTL 按需热插拔 1080p60 / 4K60 虚拟显示器。
   - **免驱动绿色降级**：启动时检测驱动状态；未安装驱动时完全解锁「镜像屏幕 + 声音转发」，仅在点击「作为扩展副屏」时引导一键提权安装虚拟屏驱动组件。
