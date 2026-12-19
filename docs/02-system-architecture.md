# 02. 三端系统架构与核心技术实现方案 (System Architecture)

本文档定义 QuickScreen 已落地的总体分层架构、跨平台 Rust 共享协议核心 (`quickscreen-core`) 以及 **Android TV、macOS、Windows** 三端客户端的核心底层实现机制。

---

## 1. 系统总体分层架构

QuickScreen 采用 **「Rust 跨平台协议核心 + 稳定 C-ABI / 原生绑定 + 各端原生系统能力与 UI」** 的混合架构：
- **协议一致性**：三端共用同一份 Rust 源码实现局域网发现、6 位快连码解析、TLS 1.3 控制信令、低延迟 UDP 音视频分片重组与 TCP 通道交错回退，彻底避免三端协议漂移。
- **跨语言零漂移桥接**：`quickscreen-core` 对外暴露稳定 C-ABI（`core/include/quickscreen_core.h`）配合线程安全 `HandleRegistry` 句柄注册表——macOS `CoreBridge` 通过 Swift C FFI 调用，Android TV 通过 `quickscreen_core_jni.cpp` NDK JNI 调用，Windows 客户端直接链接原生 Rust crate（零 FFI 序列化开销）。
- **平台极致体验**：虚拟显示器、硬件镜像、低延迟硬编/硬解、零驱动进程级音频截获、嵌入式 Ktor Web 控制台与遥控器焦点均采用原生系统 API 实现。

```mermaid
flowchart TB
    subgraph Senders["发送端 (Clients)"]
        ios["iOS / iPadOS / 访客 Mac (原生 AirPlay)"]
        dlnaClient["国内视频 App (爱奇艺 / 腾讯视频 / B站 / 优酷 · 原生 DLNA)"]
        mac["macOS 客户端 (Swift 6 + SwiftUI/AppKit)"]
        win["Windows 客户端 (MyGo 原生 GPU UI + Rust 引擎)"]
    end

    subgraph Core["跨平台共享核心 (quickscreen-core · Rust · MIT/Apache-2.0)"]
        mdns["mDNS Discovery & Quick-Connect Code"]
        ctrl["TLS 1.3 Control & PIN HMAC Auth"]
        rtp["UDP 9871 Low-Latency Media / NACK / TCP 9870 Ch.1 Fallback"]
        cabi["Stable C-ABI (quickscreen_core.h) + HandleRegistry"]
    end

    subgraph TV["Android TV / 电视盒子 (Kotlin + Compose + NDK · GPL-3.0)"]
        coord["CastSessionCoordinator (三引擎跨协议仲裁与抢占状态机)"]
        uxplay["Engine A: Vendored UxPlay + libplist + OpenSSL (JNI)"]
        qsd["Engine B: QuickScreen Direct (quickscreen_core_jni.cpp)"]
        dlna["Engine C: 内置 DLNA MediaRenderer:1 (HTTP :9988 / SSDP :1900)"]
        decoder["共享低延迟硬解渲染 (LowLatencySurfaceDecoder + LowLatencyAudioSink)"]
        exo["视频直投播放器 (Media3 ExoPlayer · AirPlay / DLNA 共享)"]
        web["嵌入式 Ktor CIO Web/WS Server (:9980) + ManagedPairingRegistry"]
    end

    mobile["手机 / 电脑浏览器 (扫码配置 H5 SPA)"]

    mac -- "Swift C FFI (CoreBridge)" --> cabi
    win -- "Native Rust Crate" --> mdns
    win -- "Native Rust Crate" --> ctrl
    win -- "Native Rust Crate" --> rtp
    cabi --> mdns
    cabi --> ctrl
    cabi --> rtp

    ios -- "AirPlay Mirror / HLS / RAOP" --> uxplay
    dlnaClient -- "SSDP 1900 / SOAP HTTP 9988" --> dlna
    rtp -- "UDP 9871 (媒体) / TCP 9870 Ch.1 (回退)" --> qsd
    ctrl -- "TCP 9870 (TLS 1.3 控制 / 15s 保活)" --> qsd

    uxplay --> coord
    qsd --> coord
    dlna --> coord
    coord --> decoder
    uxplay -- "/play HLS/MP4 URL (带协议与 sessionId)" --> exo
    dlna -- "AVTransport URI / 播控 (带协议与 sessionId)" --> exo
    mobile -- "LAN HTTP / WebSocket :9980" --> web
    web -- "热更新配置 / 30Hz 实时预览 / 广播名同步" --> coord
```

### 默认网络端口总览

| 通道 | 协议与默认端口 | 说明 |
| :--- | :--- | :--- |
| 控制与交错媒体回退 | **TCP `9870`**（冲突可顺延 `9870..9880`） | TLS 1.3 TOFU 加密长连接；统一 6 字节帧头复用于控制信令（Channel `0x00`）与 TCP 回退媒体流（Channel `0x01`） |
| 低延迟音视频媒体 | **UDP `9871`**（冲突跟随控制端口顺延） | 16 字节 `0xA1` 大端协议头；承载 H.264/HEVC Annex-B 分片帧、48kHz Stereo PCM 音频、NACK 与会话认证探针 |
| 嵌入式 Web 管理控制台 | **TCP `9980`**（冲突自动递增顺延） | Ktor CIO HTTP + `/ws/v1/events` WebSocket，用于扫码配置品牌/壁纸、30Hz 实时预览、受管配对与备份克隆 |
| AirPlay / RAOP 接收 | **TCP `7000` / `5000`**（UxPlay 默认） | Engine A 监听端口，由 `NsdManager` 发布 `_airplay._tcp` 与 `_raop._tcp` |
| 内置 DLNA HTTP 控制与描述 | **TCP `9988`**（冲突自动顺延 `9988..9997`） | Engine C（`DlnaMediaRendererServer`）监听端口，提供 `/dlna/device.xml`、SCPD、GENA 订阅与 `AVTransport:1` / `RenderingControl:1` / `ConnectionManager:1` SOAP 控制端点 |
| 内置 DLNA SSDP 服务发现 | **UDP `1900`**（组播 `239.255.255.250:1900`） | Engine C 响应局域网 `M-SEARCH` 并周期广播 `NOTIFY ssdp:alive` / `ssdp:byebye`，支持爱奇艺、腾讯视频、B站、优酷等国内视频 App 免装发现 |

---

## 2. 跨平台共享协议核心 (`quickscreen-core`, Rust)

`quickscreen-core` 位于 `core/crates/quickscreen-core/`（`MIT OR Apache-2.0`），基于多核 Tokio 运行时构建，通过 **`core/include/quickscreen_core.h`** 对外提供无异常、跨语言稳定的 C-ABI，并同时编译为 macOS（`aarch64` / `x86_64`）与 Android（`arm64-v8a` / `armeabi-v7a`）动态/静态库。

### 2.1 内部模块划分与实现要点

| 逻辑域 / 源码模块 | 职责与核心依赖 | 关键实现要点 |
| :--- | :--- | :--- |
| **`discovery`** (`discovery.rs`, `quick_code.rs`) | 纯 Rust `mdns-sd` 广播与发现 `_quickscreen._tcp.local.`；6 位快连码与目标地址解析器 | 处理 Wi-Fi ↔ 有线网卡切换并按多网卡去重（优先有线 IPv4）；支持快连码与直连 `IP[:port]` 解析（默认端口 `9870`） |
| **`control`** (`tls.rs`, `auth.rs`, `session.rs`) | 基于 `tokio` + `tokio-rustls`（强制 TLS 1.3）的控制信令与会话状态机 | **TLS 1.3 TOFU 自签证书**：`DeviceTlsIdentity::load_or_generate` 生成 ECDSA P-256 证书并采用 `.tmp` 后缀原子写 + `rename` 落盘，防止异常断电损坏证书；<br>**PIN 防重放鉴权**：随机 `nonce` + 4 位 PIN 的 HMAC-SHA256 常量时间校验；<br>**15s 宽限期恢复**：断链后进入基于单调时钟计时的 15 秒 `ReconnectGrace`（带 `grace_gen` 代际号防并发误杀），发送端凭 `session_id` + `session_token` 发送 `RESUME_SESSION` 无缝续传 |
| **`media_tx` / `media_rx`** (`media.rs`) | 发送端分片封包器 (`MediaPacketizer`)、接收端帧重组器 (`FrameAssembler`)、NACK 与 `FORCE_IDR` | **16 字节 `0xA1` 大端包头**：Byte 0=`0xA1`、Byte 1=`pkt_type`（Video/Audio/Nack/Probe）、Byte 2=`flags`（`IS_KEYFRAME`/`END_OF_FRAME`/`CODEC_CONFIG`）、Byte 3=`frag_hi`（高/低 4-bit 分别拼合 Byte 14/15 构成 **12-bit `frag_idx` 与 `frag_total`**），单包载荷 `<= 1200B`，支持高达 `4095` 片（约 4.9MB）超大帧，完整承载 `>300KB` 4K 关键帧分片重组；<br>**会话绑定 UDP 探针**：`QS_PKT_PROBE` 携带 8 字节 HMAC-SHA256 认证标签（绑定 `session_id`/`session_token`），杜绝局域网伪造探针劫持对端 UDP 媒体目标；<br>**低延迟音频与纠错**：当前直传 **48kHz 16-bit Stereo PCM** 低延迟音频帧（协议保留编解码扩展能力）；2048 包环形重传窗响应 NACK（单包最多 16 序号），超窗或不可恢复丢包即刻触发 `FORCE_IDR` |
| **`transport_fallback`** (`session.rs`) | UDP `9871` 连通性探测与 TCP `9870` 交错媒体无缝回退 | 握手完成后向 `UDP 9871` 发送认证探针；若 **`500ms`**（`udp_probe_timeout`）内未收到回包或显式开启强制回退，自动切换为 `TCP_FALLBACK`，在已建立的 `TCP 9870` TLS 连接内复用统一帧格式 `[0x24][channel:u8][len:u32 BE][payload]`——Channel `0x00` 传输控制 JSON，Channel `0x01` 交错传输完整媒体包 |
| **`ffi`** (`ffi.rs`, `core/include/quickscreen_core.h`) | 稳定 C-ABI 导出层与并发安全句柄生命周期管理 | 采用全局 **`HandleRegistry`**（`RwLock<HashMap<usize, Arc<ReceiverEntry/SenderEntry>>>` + 单调自增 `AtomicUsize` 句柄 ID）与共享 `quickscreen-core-rt` Tokio 运行时；所有 `poll` / `send` 先在注册表内克隆 `Arc` 再执行异步操作，`stop` / `disconnect` 移除注册表项并唤醒阻塞线程，彻底杜绝跨线程并发 use-after-free |

### 2.2 稳定 C-ABI 架构分层与核心符号 (`core/include/quickscreen_core.h`)

Rust 核心不再使用代码生成式 `UniFFI` Trait，而是以极简纯 C 头文件作为唯一二进制契约，三端按需薄封装：

- **macOS (`macos/Sources/CQuickScreenCore` + `CoreBridge`)**：Swift 6 通过 `module.modulemap` 直接导入 `quickscreen_core.h`，由 `QuickScreenCoreFFI` 与 `SwiftCastTransport` 封装异步连接、事件轮询与媒体发送。
- **Android TV (`android-tv/app/src/main/cpp/quickscreen_core_jni.cpp`)**：NDK C++ JNI 层链接 `libquickscreen_core.so`，将不透明句柄指针转为 `jlong` 交由 Kotlin `QuickScreenCoreBridge` 驱动接收与渲染管线。
- **Windows (`windows/crates/quickscreen-win-kit` + `quickscreen-win-sys` + `internal/qsengine`)**：原生 Rust 投屏引擎直接链接 `quickscreen_core::{discovery, session, media, tls}` 并作为 MyGo 原生模块（`Qsengine.dll`，零 cgo `purego` 动态加载）向 MyGo 原生 UI 提供服务，无 WebView2 依赖。

```c
/* core/include/quickscreen_core.h 核心常量与生命周期接口节选 */
#define QS_DEFAULT_CONTROL_PORT   9870
#define QS_DEFAULT_MEDIA_UDP_PORT 9871
#define QS_MEDIA_HEADER_LEN       16
#define QS_MAX_MEDIA_PAYLOAD      1200

/* 接收端（Android TV Engine B）：由 HandleRegistry 托管的并发安全句柄 */
QsReceiverHandle *qs_receiver_start_with_tls(
    const char *bind_ip, uint16_t tcp_port, uint16_t udp_port,
    const char *pin_or_null, uint8_t preemption_policy,
    const char *cert_pem_path_or_null, const char *key_pem_path_or_null,
    uint16_t *out_tcp_port, uint16_t *out_udp_port);
int32_t qs_receiver_poll_event(QsReceiverHandle *handle, uint32_t timeout_ms, char *out_json_buf, size_t buf_len);
int32_t qs_receiver_poll_video_frame(QsReceiverHandle *handle, uint32_t timeout_ms, QsMediaFrame *out_frame);
int32_t qs_receiver_poll_audio_frame(QsReceiverHandle *handle, uint32_t timeout_ms, QsMediaFrame *out_frame);
int32_t qs_receiver_update_policy(QsReceiverHandle *handle, const char *pin_or_null, uint8_t preemption_policy);
int32_t qs_receiver_set_external_busy(QsReceiverHandle *handle, const char *caster_name_or_null);
int32_t qs_receiver_request_keyframe(QsReceiverHandle *handle);
void    qs_receiver_stop(QsReceiverHandle *handle);

/* 发送端（macOS CoreBridge）：支持 TLS TOFU 指纹钉扎、UDP/TCP 回退与 15s 恢复 */
QsSenderHandle *qs_sender_connect_ex(const QsSenderConnectParams *params, QsConnectResult *out_result);
int32_t qs_sender_send_video(QsSenderHandle *handle, uint32_t frame_id, uint32_t pts_ms,
                             uint8_t is_keyframe, uint8_t is_codec_config, const uint8_t *data, size_t data_len);
int32_t qs_sender_send_audio(QsSenderHandle *handle, uint32_t frame_id, uint32_t pts_ms,
                             const uint8_t *data, size_t data_len);
int32_t qs_sender_switch_mode(QsSenderHandle *handle, const char *mode, uint32_t width, uint32_t height, uint32_t fps);
QsSenderHandle *qs_sender_resume_ex(const char *host_ip, uint16_t tcp_port,
                                    const char *session_id, const char *session_token,
                                    uint8_t force_tcp_fallback, const char *expected_cert_sha256_or_null,
                                    uint32_t connect_timeout_ms, QsConnectResult *out_result);
void    qs_sender_disconnect(QsSenderHandle *handle);
```

---

## 3. Android TV 端架构 (`android-tv/`, Kotlin + Compose + NDK)

Android TV 工程采用多模块解耦结构：`tv-core`（配置仓库、仲裁状态机、`ManagedPairingRegistry`、备份与 APK 预检）、`tv-web`（嵌入式 Ktor CIO 服务、`MediaStorageService`、`AuthService`）、`app`（Compose 大屏 UI、前台常驻服务、硬解渲染与 NDK C++/JNI 桥接）。

### 3.1 三引擎会话仲裁与抢占状态机 (`CastSessionCoordinator`)

Android TV 同时承载 **`Engine A (UxPlay)`**、**`Engine B (QuickScreen Direct)`** 与 **`Engine C (内置 DLNA MediaRenderer:1)`** 三个接收入口，由 `CastSessionCoordinator` 单一状态机统一仲裁共享硬件解码器（`MediaCodec`）、`Media3 ExoPlayer`、`SurfaceView` 与音频输出所有权，杜绝低配电视盒子多实例硬解崩溃、异端越权换片或跨协议指令串流：

- **准入优先（先仲裁、后触碰解码器）**：`QuickScreenCoreBridge` 收到 `session_started` 事件后，严格先调用 `coordinator.onExternalQsdStarted(...)` 校验准入；当处于 `first_locked` 独占锁屏策略被拒绝时，立即调用 `forceDisconnect()` 断开新连接，**绝不触碰正在播放的 `LowLatencySurfaceDecoder` 与 `LowLatencyAudioSink`**，防止破坏在播 `Surface` 与 `hasRenderedFirstFrame` 首帧状态。
- **跨引擎切换保活 `Surface`**：`UxPlayBridge` 按 `ownedSessionId` 守卫生命周期，仅当 AirPlay 确实持有当前活跃会话时才调用 `videoDecoder.stopDecodingPreservingSurface(clearCsd = true)`，在跨引擎快速抢占期间保持已挂载的 `SurfaceView.holder.surface` 不丢失。
- **DLNA 默认启用与 PIN 拦截**：内置 DLNA `MediaRenderer:1`（`DlnaMediaRendererServer`）随 `QuickScreenForegroundService` 默认启动；当开启 4 位投屏 PIN（`cast_pin_enabled = true`）时，因标准 UPnP/DLNA 协议不具备 PIN 质询交互机制，服务端自动拒绝 `SetAVTransportURI` 并返回 SOAP Fault `701 Transition not available (PIN required)`。
- **DLNA 控制端身份绑定、看门狗隔离与跨协议命令隔离**：活跃 DLNA 会话严格绑定至发起控制端统一指纹（归一化源 IP + 非空 `User-Agent` / `X-AV-Client-Info` / `X-DLNA-Client`，局域网与回环均禁止无身份头时退化为纯 IP 认领）。仅归属控制端允许复用当前 `sessionId` 在同会话内换片与执行播控（Play/Pause/Seek/Stop/Volume/Mute），且暂停空闲超时与退订宽限计时器按归属会话与控制端严格隔离——异端或匿名客户端的 `SUBSCRIBE`/`UNSUBSCRIBE`/`GetPositionInfo` 或被拒请求绝不刷新或触发归属会话退出；停止路径在单一临界区内原子核对 `expectedSessionId`、`ownedPlaybackEpoch` 与 `mediaGeneration`，杜绝迟到停止或旧播放器回调误杀新会话。所有发往 `Media3 ExoPlayer` 的远端播控指令均携带协议来源与 `sessionId`，在分发入口与播放器消费侧双重校验，杜绝 AirPlay 与 DLNA 跨协议串流；直投视频在 H.264 兼容重试仍失败时自动按原 `(sessionId, mediaGeneration)` 退出回待机并在待机页提示原因。

```mermaid
stateDiagram-v2
    [*] --> IDLE : "启动展示待机布局"
    IDLE --> PIN_CHALLENGE : "收到新连接 (已开启 PIN · Direct/AirPlay)"
    IDLE --> CASTING_QSD : "QuickScreen Direct 准入通过"
    IDLE --> CASTING_AP_MIRROR : "AirPlay 镜像连接"
    IDLE --> CASTING_AP_VIDEO : "AirPlay /play 或 DLNA SetAVTransportURI (未开 PIN)"
    IDLE --> CASTING_AP_AUDIO : "AirPlay RAOP 纯音频"

    PIN_CHALLENGE --> CASTING_QSD : "PIN HMAC 校验成功"
    PIN_CHALLENGE --> IDLE : "PIN 失败或超时"

    CASTING_QSD --> RECONNECT_GRACE : "Wi-Fi 瞬时断链"
    RECONNECT_GRACE --> CASTING_QSD : "15s 内 RESUME_SESSION 成功"
    RECONNECT_GRACE --> IDLE : "15s 超时或主动取消"

    CASTING_QSD --> CASTING_AP_MIRROR : "last_wins 抢占 (通知旧发送端)"
    CASTING_QSD --> CASTING_AP_VIDEO : "last_wins 抢占 (AirPlay / DLNA 接管)"
    CASTING_AP_MIRROR --> CASTING_QSD : "last_wins 抢占 (断开 UxPlay)"
    CASTING_AP_VIDEO --> CASTING_QSD : "last_wins 抢占 (释放 ExoPlayer)"
    CASTING_AP_MIRROR --> CASTING_AP_VIDEO : "last_wins 抢占 (AirPlay / DLNA 视频)"

    CASTING_QSD --> IDLE : "用户断开 / 电脑休眠"
    CASTING_AP_MIRROR --> IDLE : "iOS 停止镜像"
    CASTING_AP_VIDEO --> IDLE : "播放结束 / DLNA Stop / 遥控器返回"
    CASTING_AP_AUDIO --> IDLE : "停止音频投送"
```

#### 三引擎跨协议抢占矩阵

| 当前活跃会话 | 新接入请求 | `last_wins`（默认：后投抢占） | `first_locked`（先到先得锁） |
| :--- | :--- | :--- | :--- |
| **`QuickScreen Direct`** | **`QuickScreen Direct`** | 向旧发送端发 `PREEMPTED` 并断链，切入新 Direct 会话 | 拒绝新连接（`REJECT: BUSY_LOCKED`），保持原 Direct 不中断 |
| **`QuickScreen Direct`** | **AirPlay（镜像/视频/音频）** | 向旧 Direct 发 `PREEMPTED` 并释放硬解，切入新 AirPlay 会话 | 拒绝新 AirPlay 会话，保持原 Direct 不中断 |
| **`QuickScreen Direct`** | **DLNA 视频** | 若未开 PIN，向旧 Direct 发 `PREEMPTED` 并切入 DLNA `ExoPlayer`；开启 PIN 返回 SOAP Fault `701 (PIN required)` | 返回 SOAP Fault `701 Transition not available`，保持原 Direct 不中断 |
| **AirPlay（镜像/视频/音频）** | **`QuickScreen Direct`** | 停止旧 AirPlay（保活 `Surface`），切入新 Direct 会话 | 拒绝新 Direct（`REJECT: BUSY_LOCKED`），保持原 AirPlay 不中断 |
| **AirPlay（镜像/视频/音频）** | **AirPlay（新设备/模式）** | 停止旧 AirPlay 并切入新 AirPlay 会话 | 拒绝新 AirPlay 会话，保持原 AirPlay 不中断 |
| **AirPlay（镜像/视频/音频）** | **DLNA 视频** | 若未开 PIN，停止旧 AirPlay 并切入 DLNA `ExoPlayer`（播控指令按协议与 `sessionId` 隔离） | 返回 SOAP Fault `701 Transition not available`，保持原 AirPlay 不中断 |
| **DLNA 视频** | **`QuickScreen Direct`** | 停止当前 DLNA `ExoPlayer` 并重置 DLNA 会话状态，切入新 Direct 会话 | 拒绝新 Direct（`REJECT: BUSY_LOCKED`），保持当前 DLNA 播放不中断 |
| **DLNA 视频** | **AirPlay（镜像/视频/音频）** | 停止当前 DLNA `ExoPlayer` 并重置 DLNA 会话状态，切入新 AirPlay 会话 | 拒绝新 AirPlay 会话，保持当前 DLNA 播放不中断 |
| **DLNA 视频** | **DLNA 视频（同归属控制端）** | 校验控制端指纹匹配后，复用当前 `sessionId` 同会话换片（开启 PIN 仍拒返回 `701`） | **允许**归属控制端复用当前 `sessionId` 同会话换片与播控 |
| **DLNA 视频** | **DLNA 视频（异端或归属不明）** | 按新会话抢占：淘汰旧会话、签发新 `sessionId` 并绑定至新控制端指纹 | 按新会话仲裁并拒绝：返回 SOAP Fault `701 Transition not available`，原 URL 与归属不变 |

### 3.2 三引擎与共享低延迟解码容错管线

1. **Engine A — AirPlay Receiver (`UxPlay` 真源码 CMake + JNI)**：
   - 通过 `android-tv/app/src/main/cpp/CMakeLists.txt` 真源码静态编译 vendored **`FDH2/UxPlay`**（含 `llhttp`、`playfair`、`fairplay_v2` 及 `android_dnssd_shim.c`）+ **`libplist`** + Android NDK Prefab **`OpenSSL`**（`openssl::crypto`），全量构建 `arm64-v8a` 与 `armeabi-v7a` 双架构 `libquickscreen_jni.so`，完全移除桌面端 GStreamer 依赖。
   - **mDNS 去重热更新**：`android_dnssd_shim.c` 将 DNS-SD 注册桥接到 Android `NsdManager` 发布 `_airplay._tcp` 与 `_raop._tcp`；`UxPlayBridge` 维护 `lastAdvertisedBroadcastName` 实现广播名去重热更新，避免非房间名配置变更引发无意义的服务注销与重播。
   - **三路媒体分发**：镜像 H.264/HEVC NAL 帧直送共享 `LowLatencySurfaceDecoder`；`/play` HLS/MP4 URL 与进度交由 **AndroidX Media3 `ExoPlayer`** 并反向汇报播放状态；RAOP 音频经 `RaopAudioDecoder` 解码后送入共享 `LowLatencyAudioSink`。
2. **Engine B — `QuickScreen Direct` 接收器 (`QuickScreenCoreBridge` + `quickscreen_core_jni.cpp`)**：
   - 通过 `quickscreen_core_jni.cpp` 直接调用 `libquickscreen_core.so` C-ABI，支持 `9870..9880` 端口冲突顺延与持久化 TLS 自签证书加载。
   - 使用独立守护线程（`qs-core-event-poll` / `qs-core-video-poll` / `qs-core-audio-poll`）轮询控制事件、完整 Annex-B 视频帧与 48kHz 16-bit Stereo PCM 音频帧；停止时通过 `qs_receiver_stop` 唤醒阻塞调用并 `join` 全部轮询线程实现无竞态退出。
3. **Engine C — 内置 DLNA `MediaRenderer:1` 接收器 (`DlnaMediaRendererServer`)**：
   - 位于 `tv-web` 模块，纯 Java `ServerSocket` + `MulticastSocket` 零第三方依赖实现标准 UPnP/DLNA `MediaRenderer:1`（DMR-1.50），随 `QuickScreenForegroundService` **默认启动**：HTTP 监听 `TCP 9988`（冲突自动顺延 `9988..9997`），SSDP 监听组播 `239.255.255.250:1900`（响应 `M-SEARCH` 并周期广播 `NOTIFY ssdp:alive`），设备 `friendlyName` 与 `UDN` 分别与房间广播名及持久化 `device_id` 联动。
   - 完整实现 `AVTransport:1`（`SetAVTransportURI` / `Play` / `Pause` / `Stop` / `Seek` / `GetPositionInfo` / `GetTransportInfo` / `GetMediaInfo`）、`RenderingControl:1`（音量/静音）与 `ConnectionManager:1`（`GetProtocolInfo`）及 **UPnP GENA 1.0 事件订阅生命周期与异步 `NOTIFY` 推送**（保存 `SID`、回调 URL 列表、订阅超时与递增 `SEQ`，订阅即推送 `SEQ: 0` 初始快照，播放态/音量/静音变更时通过独立后台线程异步推送 `<e:propertyset><e:property><LastChange>...</LastChange></e:property></e:propertyset>`，支持续订与失效/未知 `SID` 返回 `412 Precondition Failed`），面向爱奇艺、腾讯视频、B站、优酷等主流国内视频 App 免装直投；媒体流复用于共享 **AndroidX Media3 `ExoPlayer`**（`activeMode = "dlna_video"`）。
   - 开启 4 位投屏 PIN 时自动拒绝 `SetAVTransportURI` 并返回 SOAP Fault `701 Transition not available (PIN required)`；活跃会话严格绑定发起控制端统一指纹（归一化源 IP + 非空 `User-Agent` / `X-AV-Client-Info` / `X-DLNA-Client`，无纯 IP 回退），看门狗活动时间与退订计时严格按归属控制端隔离，停止与播放器退出均按 `(expectedSessionId, mediaGeneration)` 原子校验。
4. **共享硬解与容错组件 (`LowLatencySurfaceDecoder` & `LowLatencyAudioSink`)**：
   - **编解码器能力对齐 (`alignVideoDimensions`)**：配置前查询 `MediaCodecInfo.CodecCapabilities.videoCapabilities`，按硬件 `widthAlignment`/`heightAlignment` 及宽高上下界强制偶数对齐归一化，彻底规避如 16" MacBook Pro `1728×1117` 等奇数高度触发 `MediaCodec.configure` 崩溃的问题。
   - **`FEATURE_LowLatency` 门控与二级配置回退**：Android 11+ 仅在解码器声明支持 `FEATURE_LowLatency` 时写入 `KEY_LOW_LATENCY = 1`，并附加实时优先级（`KEY_PRIORITY = 0`）及高通/晶晨/瑞芯微低延迟厂商键；若增强格式 `configure/start` 失败，自动销毁重试 **最小基线 `MediaFormat`**（`tryStartCodec` 二级回退），绝不向 UI 或轮询线程抛出未捕获异常。
   - **分辨率/模式切换清空旧 CSD**：严禁在同一 Buffer 混设 `BUFFER_FLAG_CODEC_CONFIG` 与 `BUFFER_FLAG_KEY_FRAME`；收到 `mode_switched` 或 `updateStreamFormat` 变更 MIME/尺寸时，主动清空旧 `cachedCsd`（`clearCachedCsd()`）并请求 `FORCE_IDR`，杜绝旧 SPS/PPS/VPS 重放导致花屏或卡死。
   - **真实裁剪显示尺寸计算**：输出循环捕获 `INFO_OUTPUT_FORMAT_CHANGED` 后，在 `resolveOutputDimensions` 中优先按 `crop-left`、`crop-right`、`crop-top`、`crop-bottom` 计算真实显示宽高并更新 `_videoSize`，驱动 Compose 视图精确等比信箱居中（Letterboxing）。
   - **低延迟音频输出 (`LowLatencyAudioSink`)**：采用 `AudioTrack` `PERFORMANCE_MODE_LOW_LATENCY`（48kHz / 16-bit Stereo PCM），结合解码器最近渲染视频 PTS 执行轻量唇音同步。

### 3.3 嵌入式 Ktor Web 服务、受管配对与媒体热刷新

- **嵌入式 Ktor CIO 服务 (`WebAdminServer`)**：运行于 `QuickScreenForegroundService` 中，默认监听 **`0.0.0.0:9980`**（端口冲突自动递增顺延并同步更新二维码 URL），挂载 `SameOriginGuard` 同源保护拦截跨站请求；静态 H5 SPA 打包于 `app/src/main/assets/web-admin/`（同步内置于 `tv-web` classpath）。
- **WebSocket 首帧 `AUTH` 鉴权与 `1008` 强制断开**：`/ws/v1/events` **绝不在 URL 中传递 Token**，建链后要求首帧发送 `{"type":"AUTH","token":...,"pairing_token":...}` 完成鉴权；当管理员密码变更、开启受管模式且未配对或电视端撤销配对会话时，服务端推送错误通知并立即以 **`1008 Policy Violation`（`CloseReason.Codes.VIOLATED_POLICY`）** 主动关闭受影响连接。
- **受管配对注册表 (`ManagedPairingRegistry`)**：开启受管模式后，网页端需先发起配对请求生成 6 位核验码与轮询密钥；电视端弹出 `ManagedPairingApprovalOverlay` 供遥控器确认批准后签发限时配对令牌，并支持在电视端抽屉随时撤销单个或全部已授权会话。
- **`PREVIEW_BRAND_STYLE` 30Hz 实时状态流**：手机端拖动滑块时通过 WebSocket 以节流 30Hz 发送实时预览帧，覆盖 Logo 高度（`24–160dp`）、公司/房间/时间/日期字号与对齐方式、**右侧信息面板几何（宽度 `24–58%`、四周边距 `0–96dp`、背景不透明度 `0–100%`）** 以及 **左下角二维码样式（尺寸 `24–180dp`、纯码 / 带文字模式）**；服务端自动 `clamped()` 边界校验并按 `config_version` 过滤过期帧，驱动 Compose `StateFlow` 零卡顿大屏预览（10 秒无操作自动超时清除）。
- **媒体唯一路径原子写与零闪烁热刷新**：
  - `MediaStorageService` 为每次上传的 Logo 与壁纸生成随机唯一路径（`logo-<10hex>.<ext>` / `wp-<10hex>.<ext>`，通过 `.tmp` 临时文件原子替换落盘）；
  - 上传 Logo 时采用 **先落盘 → 提交 `MutableStateFlow<QuickScreenConfig>` → 再清理旧文件**（`saveLogoFromFile(..., deferCleanup = true)` → `configRepository.update` → `cleanupPreviousLogos`）的三步提交序，既以路径变更规避 `StateFlow` 等值合并跳过刷新，又彻底消除切换瞬间的缺图闪烁；
  - `QuickScreenApp` 全局实现 Coil `ImageLoaderFactory`，开启 `addLastModifiedToFileCacheKey(true)` 并注册 `SvgDecoder.Factory()`；待机 UI 通过 `buildMediaFileCacheKey` 按 `path:lastModified:length` 构造 `memoryCacheKey` / `diskCacheKey`，保证本地媒体替换后即时生效。
- **配置双备份与克隆**：`QuickScreenConfigRepository` 以 `config.json` + `config.json.bak` 原子双写落盘，主文件损坏自动从 `.bak` 恢复，双损坏进入写保护安全模式；支持 `.qsbackup.zip` 全量导出/导入（可选保留本机房间名）与 `ApkUpdateValidator` 升级包预检。

### 3.4 沉浸式全屏、系统常驻与 OLED 像素微移分层

- **双 ABI 与开机自启**：全量编译 `armeabi-v7a` + `arm64-v8a` 兼容 64 位芯片刷 32 位 OS 的国产电视/盒子；`BootCompletedReceiver` 监听 `BOOT_COMPLETED`，Android 10+ 引导授予 `SYSTEM_ALERT_WINDOW` 权限。
- **沉浸式全屏无黑边**：`MainActivity.applyImmersiveFullscreen()` 启用 **`WindowCompat.setDecorFitsSystemWindows(window, false)`** 并配合 `WindowInsetsControllerCompat` 隐藏系统状态栏与导航栏（`BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE`），在 `onWindowFocusChanged` 重新应用，彻底消除系统栏留黑。
- **OLED 像素微移分层 (`resolveStandbyShiftOffsets`)**：保持 `FLAG_KEEP_SCREEN_ON` 防止待机息屏；开启 OLED 保护时，**底层 `WallpaperSurface` 始终固定在 `(0, 0)` 满屏边缘贴合（零黑边露底）**，仅对前景信息卡片与左下角二维码层施加每 60 秒 `±3dp` 的李萨如轨迹微移（`computeLissajousShift`）。

---

## 4. macOS 原生客户端架构 (`macos/`, Swift 6 + SwiftUI/AppKit)

最低基线 **macOS 14.2 (Sonoma)**，单 `.app` 拖入 `/Applications` 即用，**全程零内核扩展、零虚拟声卡驱动、零管理员密码安装**。工程拆分为 `CQuickScreenCore`（C-ABI 头文件模块）、`CoreBridge`（Rust FFI 封装）、`QuickScreenKit`（会话控制与时钟/状态模型）、`QuickScreenSystem`（CoreGraphics / ScreenCaptureKit / VideoToolbox / CoreAudio 系统引擎）与 `QuickScreenApp`（SwiftUI/AppKit UI）。

```mermaid
flowchart LR
    subgraph DisplayMode["画面来源选择 (3 种桌面模式)"]
        phys["物理显示器 (mirror: keep_native / fit_16x9 硬件镜像)"]
        vdisp["CGVirtualDisplay (extend · 扩展副屏 · 600x338mm Retina HiDPI)"]
        appwin["SCContentFilter desktopIndependentWindow (app_window · 共享窗口)"]
    end

    sck["ScreenCaptureKit (SCStream · 60fps NV12 · preservesAspectRatio=true)"]
    vt["VideoToolboxEncoder (HEVC/H.264 · Zero B-Frame · CSD/IDR 分离)"]
    clock["SessionMediaClock (音视频共享单调时钟)"]
    tap["CoreAudio CATapDescription (全系统 / owningPID 单应用隐私音频 · .muted)"]
    core["quickscreen-core (Rust C-ABI via CoreBridge · UDP 9871 / TCP 9870)"]

    phys --> sck
    vdisp --> sck
    appwin --> sck
    clock -. "统一单调 PTS" .-> sck
    clock -. "统一单调 PTS" .-> tap
    sck --> vt
    vt --> core
    tap -- "48kHz 16-bit Stereo PCM" --> core
```

### 4.1 `CGVirtualDisplay` Objective-C Runtime 桥接与 Retina PPI 约束

`CoreGraphicsVirtualDisplayRuntime` 动态桥接 CoreGraphics 私有类 `CGVirtualDisplayDescriptor`、`CGVirtualDisplay`、`CGVirtualDisplaySettings` 与 `CGVirtualDisplayMode`（采用 Developer ID + Apple 公证直发，不走 Mac App Store）：

- **严格 `+1` 所有权转移与零僵尸虚拟屏**：动态 IMP 调用 `+alloc`、`-initWithDescriptor:` 与 `-initWithWidth:height:refreshRate:` 时，使用 `Unmanaged<AnyObject>` 承接 `+alloc` 返回值，以 `allocated.toOpaque()` 传入 `init` IMP 后通过 `.takeRetainedValue()` 精确移交 `+1` 所有权给 Swift ARC（杜绝 Swift ARC 隐式多一次 retain 导致 `WindowServer` 残留无法注销的僵尸虚拟屏）；同时模式宽高参数严格匹配 CoreGraphics 32 位 `UInt32` 类型编码。实例由 `DisplayBox` 持有，销毁时在 `autoreleasepool { box.object = nil }` 中同步释放。
- **Retina PPI 物理尺寸约束 (`600×338 mm`)**：`VirtualDisplayConfiguration.defaultSizeInMillimeters` 统一配置为 **`600×338 mm`（27 寸 16:9，4K 下 `~162.5 PPI`）**，满足 macOS `WindowServer` 对 HiDPI 显示器的上线像素密度阈值——彻底规避按 55 寸电视真实尺寸 `1218×685 mm`（仅 `~80 PPI`）创建时被 `WindowServer` 静默拒绝上线或取消 HiDPI 的缺陷。
- **热切换与排列记忆**：底层描述符强制 `maxPixelsWide >= 3840`、`maxPixelsHigh >= 2160`，支持会话运行中通过 `applySettings:` 热切换 `1080p60 ↔ 4K60 / 4K HiDPI`；基于目标电视 `deviceID` 计算 FNV-1a 32-bit 哈希并同时写入 `serialNum` 与 `serialNumber` 双键（配合固定 `vendorID = 0x5153`、`productID = 0x1001`），使 `WindowServer` 持久化记住该电视相对 MacBook 的上下左右排列位置，并在创建瞬时失败时执行短退避重试与备选序列号兜底。

### 4.2 镜像模式双比例无拉伸与原生 `16:9` 硬件镜像

- **全链路无拉伸**：所有 `SCStreamConfiguration` 统一启用 `preservesAspectRatio = true`（`minimumFrameInterval = 1/60s`、`pixelFormat = NV12`、`showsCursor = true`、`queueDepth = 3`），严禁将 16:10 / 刘海屏强行拉伸为 16:9。
- **`keep_native`（保持原屏比例）**：直接采集选定的物理显示器，经 `CastController.normalizedWindowResolution` 按偶数对齐等比归一化输出（例如 16" MacBook Pro `1728×1117 → 1670×1080`），电视端等比居中展示无裁剪无畸变。
- **`fit_16x9`（铺满 16:9 电视屏幕）**：
  1. `VirtualDisplayConfiguration.makeMirror16x9` 使用独立序列号盐值 **`mirror16x9-hidpi:<deviceID>`**（与扩展副屏的 `deviceID` 排列缓存隔离，不污染用户扩展屏位置记忆）创建 `[3840×2160@60, 1920×1080@60]`、`hiDPI = true` 虚拟主屏；
  2. `CoreGraphicsDisplayMirrorController` 异步轮询 `CGGetOnlineDisplayList` 等待虚拟屏上线（最长 4s），随后在 `@MainActor` 执行 `CGBeginDisplayConfiguration` + `CGConfigureDisplayMirrorOfDisplay(..., .forAppOnly)` 建立硬件镜像集合（若正向镜像被拒则自动尝试虚拟屏镜像物理屏的双向回退）；
  3. 采集镜像集合中的 `1920×1080` 1:1 画面推流；断开、切换回 `keep_native` 或进程异常退出时，通过显式 `unmirrorDisplay` + `waitForUnmirroredRestoration` 叠加 `.forAppOnly` 内核级自动回滚，无损恢复 Mac 原生分辨率。
- **`PhysicalDisplayEnumerator` 与拓扑重排容错**：基于 `CGGetOnlineDisplayList` 枚举物理显示器并过滤 QuickScreen 自身虚拟屏（`0x5153:0x1001`），确保硬件镜像期间物理源列表与 15 秒断网保活目标校验稳定不丢失；`ScreenCaptureEngine.resolveTargetDisplay` 轮询目标显示器上线超时设为 **`5000ms`**，并容忍显示拓扑切换瞬间的 `SCShareableContent` 瞬态错误（仅在缺少屏幕录制权限时立即抛出 `permissionDenied`）。

### 4.3 VideoToolbox `CSD`/IDR 分离、单调时钟与零驱动隐私音频

1. **VideoToolbox 硬编与 `CSD`/IDR 分离 (`VideoToolboxEncoder`)**：
   - 自动将编码尺寸偶数对齐，强制启用硬件编码、`kVTCompressionPropertyKey_RealTime = true`、`kVTCompressionPropertyKey_AllowFrameReordering = false`（Zero B-Frame），优先协商 **HEVC (`Main`)** 并支持回退 **H.264 (`High`)**；收到接收端 `FORCE_IDR` 时对下一帧附带 `kVTEncodeFrameOptionKey_ForceKeyFrame = true`。
   - **独立 `CSD` 与 IDR 分离**：在 `extractAnnexBFrames` 中，遇到关键帧时先提取 `CMFormatDescription` 中的参数集（HEVC VPS/SPS/PPS 或 H.264 SPS/PPS）作为独立的 `isCodecConfig = true` 帧发送，随后再发送 `isKeyFrame = true` 的 IDR 切片帧，与 Android `MediaCodec` 的 `BUFFER_FLAG_CODEC_CONFIG` / `BUFFER_FLAG_KEY_FRAME` 分离约束完全契合。
2. **共享单调时钟与 15s 宽限期保活 (`SessionMediaClock` & `ContinuousClock`)**：
   - `SessionMediaClock` 基于 `DispatchTime.now().uptimeNanoseconds` 为视频采集（`ScreenCaptureEngine`）与音频采集（`CoreAudioProcessTapBackend`）提供统一单调毫秒级 PTS，确保投屏中途开启或切换音频时音画始终同源同步。
   - `CastController` 在网络闪断时使用 Swift **`ContinuousClock`** 精确计时 15 秒宽限期：期间仅暂停推流并后台重连，**保留 `CGVirtualDisplay` 与硬件镜像拓扑不销毁**，避免 MacBook 窗口瞬间跳回主屏；仅在主动断开、系统休眠或 15 秒超时后销毁虚拟屏。
3. **零驱动隐私音频 (`CATapDescription`) 与 100% 恢复守护**：
   - **全系统音频（`mirror` / `extend`）**：使用 macOS 14.2+ `CATapDescription(stereoGlobalTapButExcludeProcesses: [selfProcessObject])` 经 `AudioHardwareCreateProcessTap` 挂载至私有 CoreAudio Aggregate Device，采集并转换为 48kHz 16-bit Stereo PCM 推流。
   - **单应用隐私音频（`app_window`）**：通过 `kAudioHardwarePropertyTranslatePIDToProcessObject` 将目标窗口 `owningPID` 转换为 CoreAudio `AudioObjectID`，使用 `CATapDescription(stereoMixdownOfProcesses: [targetAppProcessObject])` 仅采集该应用混音（严格隐私不变量：**绝不回退为全系统 Tap**，避免 IM/邮件通知声泄露到会议室大屏）。若目标应用暂未注册 CoreAudio 音频对象，临时通过 `SCStream` 应用级音频回调兜底，同时 `SystemAudioTapEngine` 启动 **1 秒周期自动升级监视器**，待应用发声注册后无缝切换回主进程 Tap。
   - **无残留本机静音与 `atexit` 守护**：本机静音通过动态修改 `tapDescription.muteBehavior = .muted / .unmuted` 实现，不篡改系统音量；`ActiveTapCleanupRegistry` 登记全部活跃 Tap 与 Aggregate Device 并注册 **`atexit`** 紧急销毁钩子，确保进程正常退出或异常终止时 100% 恢复 Mac 本机扬声器输出。

### 4.4 混合窗口与菜单栏生命周期 (`NSApplication`)

- `MenuBarExtra` 常驻顶部菜单栏，与主窗口共享同一个 `@MainActor @Observable CastController` 状态容器。
- 主窗口关闭时拦截销毁仅隐藏窗口，保持后台发现与投屏；启用「纯菜单栏模式」时动态切换 `NSApp.setActivationPolicy(.accessory)` 隐藏 Dock 图标。

---

## 5. Windows 客户端架构 (`windows/`, MyGo 原生 UI + Rust 原生模块)

最低基线 **Windows 10 (2004 / Build 19041) 及以上 / Windows 11（64 位 x64）**，采用 **100% 原生 MyGo GPU 界面（无 WebView2、无本地 HTTP 服务）+ Rust 原生模块 (`Qsengine.dll`)** 架构，底层直接将 `quickscreen-core` 作为原生 Rust crate 链接，严格复用同一套 **`TCP 9870`（TLS 1.3 控制 + 通道 1 交错媒体回退）**、**`UDP 9871`（低延迟媒体）** 与 16 字节 `0xA1` 媒体分片协议。

### 5.1 分层模块划分 (`windows/` Go MyGo 应用 + Rust 引擎)

- **`windows/crates/quickscreen-win-kit`（跨平台领域逻辑与状态机）**：实现与 macOS 对齐的 `CastController`、`AppCoordinator`、`DeviceDiscoveryRegistry`（mDNS `_quickscreen._tcp.local.` 扫描 + 10 秒离线收藏 `/api/v1/bootstrap` 探测）、`FavoritesStore`、`TrustedDeviceCertStore`（TOFU 证书指纹存储）、`CoreSenderTransport`、`SessionMediaClock` 与 `MediaSendQueue` 背压丢帧策略，可在 macOS/Linux/Windows 宿主机直接运行全量单元测试与协议集成测试。
- **`windows/crates/quickscreen-win-sys`（Windows 原生系统引擎）**：封装 `Windows.Graphics.Capture`、Media Foundation 硬件编码器、WASAPI 音频捕获与崩溃安全静音守护、`IddCx` 虚拟显示器管道控制与 16:9 硬件镜像、Win32 物理屏/窗口枚举（含缩略图与图标 PNG 导出）及电源/锁屏监听，并提供非 Windows 宿主预览与测试替身（`PlatformSystemBackends::mock_preview`）。
- **`windows/internal/qsengine`（MyGo Rust 原生模块 `Qsengine.dll`）**：通过 `github.com/egoist/mygo/native`（`purego` 零 cgo）暴露 `Engine` 接口与 `WatchState` 实时状态流，将 `AppCoordinator` 与 `PlatformSystemBackends` 编译为单一动态库随主程序分发。
- **`windows/main_desktop.go` + `windows/tray_desktop.go` + `windows/internal/app`（MyGo 原生 GPU 界面 `QuickScreen.exe`）**：基于 `github.com/egoist/mygo` 与 `mygo/ui` 原生绘制主窗口（`912×768`，双栏电视发现与投屏控制台、4K/1080p 能力档位自适应、窗口缩略图选择器、6 位快连码/IP 直连、PIN 校验与 TLS 证书变更确认弹窗）与系统托盘 Flyout（`336px`，含每台设备明确「连接」按钮）；支持单实例锁、关闭隐藏至托盘、「纯托盘模式」`SetSkipTaskbar`，并在启动入口最先拦截 `--restore-mute-watchdog <parent_pid>`（早于单实例锁）与自动执行 `RecoverStaleMute()`。

### 5.2 屏幕采集与 GPU 零拷贝硬编

- **采集引擎 (`WinScreenCaptureBackend`)**：基于 `Windows.Graphics.Capture`（WGC）统一支持物理显示器、虚拟副屏与单应用窗口（`HWND`）捕获，原生监听目标窗口关闭事件自动结束会话；所有画面均严格保持原始宽高比并偶数对齐（杜绝拉伸变形或奇数分辨率引发解码异常）。
- **硬件编码 (`MfVideoEncoder`)**：通过 **Media Foundation Hardware MFT**（自动调度 NVIDIA NVENC / AMD AMF / Intel QuickSync）低延迟编码 HEVC / H.264（`CODECAPI_AVLowLatencyMode = true`、`B-Frame = 0`），并在 `nal_annexb` 中严格执行独立 `CSD`（VPS/SPS/PPS）与 IDR 关键帧分离，支持运行时动态调码率与 `FORCE_IDR` 响应。

### 5.3 隐私进程级音频采集与崩溃安全静音守护

- **全系统音频（`mirror` / `extend`）**：通过 `WASAPI Loopback` 采集 48kHz 16-bit Stereo PCM 推流，并与视频共享 `SessionMediaClock` 单调 PTS。
- **单应用隐私音频（`app_window`）**：在 Windows 10 20348+ / Windows 11 上启用 `ActivateAudioInterfaceAsync` 进程树回环（`AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS`）仅采集目标应用及其子进程声音；严格遵守隐私不变量——不支持进程级回环时仅降级为画面无声（`VideoOnlySilent`），**绝不回退到全系统音频**。
- **崩溃安全静音守护 (`WinMuteGuardian` + Watchdog)**：
  - 系统级静音通过 `IAudioEndpointVolume`、单应用静音通过每进程 `ISimpleAudioVolume` 实现，先记录用户原有静音状态（用户原本已静音时绝不误取消静音）；
  - 静音前原子写入 `%LOCALAPPDATA%\QuickScreen\mute_guard.json` 并启动无窗口守护子进程 `QuickScreen.exe --restore-mute-watchdog <parent_pid>`（通过 `OpenProcess(PROCESS_SYNCHRONIZE)` + `WaitForSingleObject` 监听主进程退出），叠加常规启动时的 `recover_stale_mute_on_startup()` 双重兜底，确保即使进程崩溃或被任务管理器强杀也能恢复本机声音。

### 5.4 免驱模式与 `IddCx` 虚拟扩展副屏集成

- **免驱即用（默认开箱可用）**：无需任何驱动即可使用「镜像屏幕」（含 `keep_native` 原屏比例与基于 `ChangeDisplaySettingsExW(CDS_FULLSCREEN)` 原生 16:9 零拉伸模式并在断开时自动恢复）与「共享应用窗口」；启动自动探测系统是否已注册 `IddCx` 虚拟显示驱动。
- **无线扩展副屏（可选 `IddCx` 虚拟显示驱动）**：通过命名管道（`\\.\pipe\QuickScreenVddControl` / `\\.\pipe\MTTVirtualDisplayPipe`）与开源已签名 `IddCx` 虚拟显示驱动通信，支持按需热插拔 `1080p60` / `4K HiDPI` / `4K 2K HiDPI` / `4K60` 副屏并在 15 秒断网宽限期内保持副屏拓扑不掉线；随包提供提权辅助脚本 `vdd/install-vdd.ps1` 与 `vdd/uninstall-vdd.ps1`，在未安装驱动时于 UI 内引导一键安装。

### 5.5 打包分发与构建流水线

- **双形态分发**：`scripts/build-windows.sh` 通过 `go tool mygo build -platform windows/amd64` + `makensis` 同时产出 **NSIS 标准安装包**（`QuickScreen-Windows-<VER>-x64-Setup.exe`，自动写入防火墙放行规则 TCP 9870 / UDP 9871 / mDNS UDP 5353、开始菜单/桌面快捷方式、可选 `IddCx` 驱动安装与干净卸载器）与 **便携免安装绿色包**（`QuickScreen-Windows-<VER>-x64-Portable.zip`，内置 `QuickScreen.exe`、`Qsengine.dll`、`icon.png` 及 `vdd/` 辅助脚本，零 `WebView2Loader.dll` 依赖）。
- **跨平台构建**：支持在 macOS 上直接通过 Go + `mygo build -platform windows/amd64` + Rust `x86_64-pc-windows-gnu` + `makensis` 一键交叉构建与 PE DLL 依赖校验。
