# 03. 通信协议、快连码算法、Web API 与数据模型规范 (Protocol & API Spec)

本文档定义 QuickScreen 的全部线级协议（Wire Protocol）、服务发现字典、6 位快连码算法、Android TV 嵌入式 Web/WebSocket 接口以及本地持久化 JSON Schema，可直接作为编码契约。

---

## 1. 局域网 mDNS 服务发现规范

### 1.1 `QuickScreen Direct` 服务广播
- **Service Type**: `_quickscreen._tcp.local.`
- **Default Control Port**: `9870`（若端口被占用则自动顺延，端口值写入 SRV 记录）
- **Instance Name**: 默认等于 `room.room_name`（如 `302 观澜会议室`）；若配置了 `room.custom_broadcast_name` 则以覆写值为准。

| TXT Key | 示例值 | 说明 |
| :--- | :--- | :--- |
| `v` | `1` | 协议主版本号 |
| `id` | `qs-8f4a21c9` | 电视端首次启动生成的持久化设备唯一 ID（用于 macOS 虚拟副屏排列记忆与收藏识别） |
| `room` | `302 观澜会议室` | 当前房间名称（UTF-8） |
| `org` | `Wujie Studio` | 公司/组织名称（用于桌面端列表副标题） |
| `codecs` | `h265,h264` | 电视硬解支持的视频编码器优先级列表 |
| `max_res` | `3840x2160@60` | 电视物理 HDMI 输出能力与优先硬件视频解码器（按 `h265` → `h264` 优先级筛选，且严格过滤 `isSizeSupported(3840, 2160)` 为假或 `maxFpsAt4K <= 0` 的伪 4K 解码器，不再将不支持的 4K 抬升为 `4K24`）能力上限的交集；同时通过 `GET /api/v1/bootstrap` 的 `max_res` 字段以完全一致的口径暴露，供桌面端快连码/IP 直连探测复用 |
| `codec_caps` | `h265:3840x2160@60,h264:1920x1080@60` | （可选，非空时写入 mDNS TXT 与 `GET /api/v1/bootstrap`）按具体视频编码格式拆分的「HDMI 输出 ∩ 硬件解码器」有效分辨率与帧率上限列表（格式 `<codec>:<width>x<height>@<fps>` 逗号分隔，如 `h265:1920x1080@60,h264:3840x2160@60`），避免单一 `max_res` 无法表达跨编码差异时向仅支持 1080p 的优先编码发出超能力码流 |
| `pin` | `0` 或 `1` | 是否开启 4 位防误投 PIN 校验 |
| `busy` | `0` 或 `1` | 当前是否已有设备在投屏 |
| `preempt` | `last` 或 `lock` | 多人并发策略（后投抢占 / 先到先得锁定） |
| `ver` | `1.0.0` | QuickScreen Android TV 软件版本号 |

### 1.2 AirPlay 服务广播协同
- `UxPlay` 负责广播 `_airplay._tcp.local.` 与 `_raop._tcp.local.`。
- 每当用户通过手机扫码修改「房间名称」或「自定义广播名」时，`CastSessionCoordinator` 触发热重注册，确保 iOS 控制中心与 QuickScreen 电脑端看到的设备名称始终严格一致。

---

## 2. 6 位房间快连码（Quick-Connect Code）算法

用于企业办公网跨 VLAN / 路由器屏蔽 mDNS 组播时的直连兜底：将电视的私有局域网 IPv4 地址无损压缩编码为 **6 位易读字符（如 `000-5CC` 对应 `192.168.1.88:9870`）**，电脑端输入后直接反解出目标 IP 发起 TCP 9870 握手。

### 2.1 位打包结构（共 30 bits = 6 个 Base32 字符）
使用 **Crockford Base32 字母表**（共 32 个字符：`0123456789ABCDEFGHJKMNPQRSTVWXYZ`，输入时自动把 `O→0`、`I/L→1` 容错归一化并忽略短横线 `-` 与大小写）：

| 字段 | 位宽 | 编码规则 |
| :--- | :---: | :--- |
| `subnet_type` | 2 bits | `00` = `192.168.A.B`（16 bits）；`01` = `10.A.B.C`（24 bits）；`10` = `172.(16+X).A.B`（20 bits）；`11` = 保留扩展 |
| `ip_payload` | 24 bits | 私有 IPv4 的可变主机位（不足 24 位时高位补 0；对于 `192.168.x.y` 空出的 8 位可存 `port_offset = port - 9870`） |
| `checksum` | 4 bits | `CRC4(subnet_type || ip_payload)`，输入输错任意 1 位字符即可在本地立即拦截提示 |

- **回退机制**：若电视处于非默认端口且位于 `10.x.y.z` 大网段，或用户习惯直接输 IP，桌面端输入框同时原生兼容 `192.168.1.88`、`10.20.3.45:9875` 与 `000-5CC` 三种格式。

---

## 3. `QuickScreen Direct` 控制与流媒体协议

### 3.1 控制通道（TCP `9870` + TLS 1.3）
- **帧封装**：统一复用帧头 `[0x24][channel: u8 (0=JSON Control, 1=Media Fallback)][len: u32 BE][payload]`（控制消息为 UTF-8 JSON 载荷，易于调试与跨语言演进）。
- **核心交互时序**：

```mermaid
sequenceDiagram
    participant Desktop as "桌面客户端 (Mac/Win)"
    participant TV as "Android TV (Receiver)"

    Desktop->>TV: "HELLO {client_name, os, codecs, mode, res, fps, audio}"
    alt "TV 开启 4 位 PIN"
        TV-->>Desktop: "CHALLENGE {nonce, pin_required: true}"
        Desktop->>TV: "AUTH {pin_hmac: HMAC_SHA256(nonce, pin)}"
    end
    alt "TV 正在被占用且策略为 LOCKED"
        TV-->>Desktop: "REJECT {code: 'BUSY_LOCKED', current_caster}"
    else "允许接入 (若 LAST_WINS 则先向旧连接发 PREEMPTED)"
        TV-->>Desktop: "WELCOME {session_id, session_token, codec, udp_port: 9871, max_bitrate_kbps}"
    end
    Desktop->>TV: "UDP Probe / START_STREAM {transport: 'udp' | 'tcp_fallback'}"
    loop "投屏运行中"
        Desktop->>TV: "UDP Video/Audio Packets (16B Header)"
        TV-->>Desktop: "NACK / FORCE_IDR / BITRATE_HINT"
        Desktop->>TV: "SWITCH_MODE {mode: 'mirror' | 'extend' | 'app_window', width, height, fps}"
        Desktop->>TV: "SET_AUDIO {enabled: true | false}"
        Desktop->>TV: "PING {ts_us}"
        TV-->>Desktop: "PONG {ts_us}"
    end
    Note over Desktop,TV: "若 Wi-Fi 闪断 <= 15s"
    Desktop->>TV: "RESUME_SESSION {session_id, session_token}"
    TV-->>Desktop: "RESUME_OK {udp_port: 9871}"
    Desktop->>TV: "BYE {reason: 'user_disconnect' | 'host_sleep'}"
```

#### 关键控制消息字段示例
```json
// 1) Client -> TV: HELLO
// desired_mode 取值枚举: "mirror" (镜像屏幕) | "extend" (扩展副屏) | "app_window" (共享应用窗口，macOS 联动单应用隐私音频)
{
  "type": "HELLO",
  "protocol_version": 1,
  "client_id": "mac-c0ffee12",
  "client_name": "Danny's MacBook Pro",
  "platform": "macos",
  "supported_codecs": ["h265", "h264"],
  "desired_mode": "extend",
  "width": 1920,
  "height": 1080,
  "fps": 60,
  "audio_enabled": true
}

// 2) TV -> Client: WELCOME
{
  "type": "WELCOME",
  "session_id": "sess-9a12bc",
  "session_token": "tok_random_32bytes_hex",
  "selected_codec": "h265",
  "udp_media_port": 9871,
  "initial_bitrate_kbps": 16000,
  "grace_period_sec": 15
}

// 3) Client -> TV: SWITCH_MODE (不停播热切换镜像 / 副屏 / 应用窗口共享)
// mode 取值枚举: "mirror" | "extend" | "app_window"
{
  "type": "SWITCH_MODE",
  "mode": "app_window",
  "width": 1600,
  "height": 1000,
  "fps": 60
}

// 4) Client -> TV: SET_AUDIO (实时开关电视声音转发)
{
  "type": "SET_AUDIO",
  "enabled": false
}

// 5) TV -> Previous Client: PREEMPTED (被新设备抢占，含跨引擎 AirPlay 接管 Direct)
{
  "type": "PREEMPTED",
  "by_client_name": "Alice's MacBook Air"
}

// 6) Bidirectional: BYE (主动退出或电视管理端强制断开)
{
  "type": "BYE",
  "reason": "force_disconnect" // 客户端发: "user_disconnect" | "host_sleep"；电视端发: "force_disconnect" | "host_shutdown"
}
```

#### 可选的双端诊断

开启详细诊断日志后，发送端每秒在当前 TLS 控制连接上发送一次 `DIAGNOSTICS_PROBE`，携带随机的 64 位整数 `id`。调试版接收端取得本会话解码样本后，可用 `DIAGNOSTICS_REPORT` 返回相同的 `id` 及 `report` 数值对象。发送端仅接受匹配的响应，等待上限为 600 毫秒。该探测独立于 PING 心跳，旧版跳过未知消息，缺失回传不会中断投屏。调试版电视可在 `report.decoder.keyframe` 中附加独立的关键帧样本，结构与 `report.decoder.frame` 相同。字段缺失时仍使用普通样本。字段和计时边界见[双端诊断说明](performance-diagnostics.md)。

#### 会话终止、抢占与断线宽限语义（Control Termination Semantics）

发送端必须严格区分以下三类连接中断语义，不得混用状态机：

| 触发来源 | 线级事件 / 现象 | 发送端本地事件 (`qs_sender_poll_event`) | 自动重连次数 | 客户端与电视端行为 |
| :--- | :--- | :--- | :---: | :--- |
| **电视端 / 管理页强制断开** | 接收端发送 `BYE { reason: "force_disconnect" }` 后关闭控制连接 | `{"type":"terminated_by_host","reason":"force_disconnect"}`（**禁止**随后再发 `connection_lost`） | **0 次** | 发送端立即停止采集、释放虚拟副屏并恢复本机扬声器出声，回到 `IDLE`；电视端直接回 `IDLE` 并按需轮换动态 PIN |
| **被新设备抢占（含 AirPlay 接管 Direct）** | 接收端在 `last_wins` 策略下向旧发送端发 `PREEMPTED { by_client_name }` 后关闭旧连接 | `{"type":"preempted","by_client_name":"..."}`（**禁止**再发 `connection_lost`） | **0 次** | 旧发送端立即释放采集/音频/副屏并提示被谁接管，回到 `IDLE`；电视端无缝切至新会话 |
| **意外网络闪断 / TCP 异常 EOF** | 未收到 `BYE` 或 `PREEMPTED` 即发生连接中断或心跳超时 | `{"type":"connection_lost"}` | 在宽限期内重试 | 电视端进入 `RECONNECT_GRACE`（15 秒单调倒计时），发送端在 15 秒内使用 `RESUME_SESSION { session_id, session_token }` 恢复（收到 `RESUME_OK` 后立刻取消倒计时）；超时未恢复则电视端回 `IDLE` 并轮换动态 PIN |

### Direct 独立音频通道

发送端仅在开启音频并收到 WELCOME 或 RESUME_OK 的 `audio_ticket` 后建立独立 TLS 连接。AUDIO_OPEN 携带票据和可选的 `opus_10ms`。在验证来源 IP、活动会话、音频开关和票据后，AUDIO_READY 返回协商结果及可选的 `udp_port`。双方均接受 Opus 时使用 10 ms 双声道帧。短于一帧的首个回调可直接作为 PCM 发送。旧版仅支持独立 TLS 时保持 PCM。更早的无票据对端使用 3.2 节的共享传输。

每个独立音频记录以三个大端 u32 开头，依次为带标志的有效载荷字节数、帧号和毫秒 PTS。长度字段最高位标识 Opus，第 30–29 位按顺序编码 16、24、32 等效和 48 kHz。PCM 长度上限为 48000 字节，Opus 上限为 1100 字节。解码接口始终输出 48 kHz 双声道 S16LE。

发送端先用 TLS 送音频，同时发送空载荷 UDP 探测。UDP 使用独立端口。每次音频连接从 TLS 导出单向密钥，使用 ChaCha20-Poly1305 保护记录，报文尾部附加 64 位大端计数器。接收端验证来源、认证标签及重放窗口。TLS 上的 0 表示探测确认，其他反馈为帧号对 255 取余后加 1。反馈仅用于判断通道是否可用。探测成功后优先使用 UDP，持续无反馈则在原 TLS 上补送短尾并重新探测。视频的 TCP 回退不改变该协商。禁用音频、抢占或重连时原音频通道失效。

音频统计中 `rx_audio_wire_bytes` 仅含收到的音频有效载荷，排除头部及反馈。 `rx_audio_bytes` 记录送往播放端的 PCM，可能包含丢包补偿。 `audio_jitter_buffer_ms` 是有缺口时的最大重排等待时间。播放设备的动态缓冲另计。

### Direct 音视频链路诊断

接收端在 `WELCOME` 和 `RESUME_OK` 中用 `video_profile: true` 声明支持编码参数上报。发送端只在对端支持时，通过已有 TLS 控制通道发送 `VIDEO_PROFILE`，在首次配置、编码参数变化及重连时更新。该消息仅用于显示，接收端不据此调整编码或分配带宽。

```json
{"type":"VIDEO_PROFILE","quality":"hd","bitrate_mode":"abr","target_kbps":36000,"fps":60}
```

`quality` 取 `smooth`、`hd`、`original` 或 `unknown`。`bitrate_mode` 取 `abr`、`cbr`、`vbr` 或 `unknown`。目标码率、目标帧率为零表示未知。接收端只接受当前会话的枚举及范围内数值，重连时清空旧参数。

`qs_receiver_get_stats_json` 在活动会话中提供以下可选字段。

| 字段 | 含义 |
| --- | --- |
| `video_sender`、`video_receiver` | 视频源和目的套接字地址，`transport` 区分 UDP 与 TCP/TLS 回退 |
| `audio_sender`、`audio_receiver` | 最近收到音频数据的源和目的地址，`audio_transport` 取 `udp`、`tls` 或 `shared`，共享通道沿用视频协议 |
| `video_quality`、`video_bitrate_mode`、`video_target_kbps`、`video_fps` | 当前发送端上报的编码参数 |
| `video_limit_kbps` | 初始协商建议值，可能与正在使用的编码目标不同 |
| `rx_video_bytes`、`rx_audio_wire_bytes` | 按时间差换算实收视频和音频有效载荷速率，不含外层协议开销 |

地址格式为 `IPv4:端口` 或 `[IPv6]:端口`。独立音频以实际数据包更新路径，探测包不计入。旧版缺失参数时保留未知，禁止用默认端口或手机控制连接补全。

### 3.2 低延迟媒体传输通道（UDP `9871` / TCP 交错回退）

#### 16 字节二进制包头（Big-Endian）

| 字节偏移 | 字段名 | 类型 | 说明 |
| :---: | :--- | :---: | :--- |
| `0` | `magic_ver` | `u8` | 高 4 位魔数 `0xA`，低 4 位版本 `0x1`（固定 `0xA1`） |
| `1` | `pkt_type` | `u8` | `0x01`=Video (Annex B H.264/HEVC), `0x02`=Audio (`48kHz 16-bit Stereo Little-Endian PCM`, 即 PCM16), `0x03`=NACK, `0x04`=Probe/KeepAlive |
| `2` | `flags` | `u8` | bit0: `IS_KEYFRAME`, bit1: `END_OF_FRAME`, bit2: `CODEC_CONFIG (SPS/PPS/VPS)`，仅视频包使用 bit3（0x08，硬编）和 bit4（0x10，软编）。所有分片保持一致，两位均为 0、同时置位或分片冲突时为未知 |
| `3` | `frag_hi` | `u8` | **12 位分片扩展高位字节**：高 4 位 = `frag_idx[11..8]`，低 4 位 = `frag_total[11..8]`。当 `frag_idx <= 255` 且 `frag_total <= 255` 时恒为 `0x00`，与 8 位分片完全前向/后向兼容 |
| `4..5` | `seq_num` | `u16` | 递增包序号（用于丢包检测与 NACK 精确重传） |
| `6..9` | `frame_id` | `u32` | 单帧自增 ID（同一视频/音频帧的所有分片共享相同 `frame_id`） |
| `10..13` | `pts_ms` | `u32` | 相对会话起点的毫秒时间戳（用于音画同步，约 49 天回绕） |
| `14` | `frag_idx_lo` | `u8` | 当前分片索引低 8 位；完整 12 位值 `frag_idx = ((frag_hi >> 4) << 8) | frag_idx_lo`（范围 `0..frag_total-1`） |
| `15` | `frag_total_lo` | `u8` | 当前帧总分片数低 8 位；完整 12 位值 `frag_total = ((frag_hi & 0x0F) << 8) | frag_total_lo`（最大 `4095` 分片） |

- **音频载荷格式（`pkt_type = 0x02`）**：
  - 共享媒体通道兼容模式的线级音频载荷为未压缩 **48 kHz、16-bit 有符号小端序双声道交错 PCM（`PCM16`, `L/R` interleaved）**，码率 `192,000 B/s`（`1536 kbps`），典型分包粒度 `10ms = 1,920 bytes` 或 `20ms = 3,840 bytes`，由电视端 `LowLatencyAudioSink`（`AudioTrack` `ENCODING_PCM_16BIT` / `CHANNEL_OUT_STEREO` / `48000Hz`）直接零转码低延迟播放。
- **12 位分片扩展与 8 位兼容样例**：
  - 单包最大媒体载荷 `1200 bytes`；12 位分片支持单帧最多 **`4095` 个分片**，单帧理论上限 **`4,914,000 bytes`（约 `4.9 MB`）**，可无压力承载 4K60 高码率 IDR 关键帧。
  - **8 位兼容场景（`<= 306,000 bytes` / `<= 255` 分片）**：例如 `306,000 bytes`（`255` 分片），`frag_hi = 0x00`，`frag_total_lo = 0xFF`，`frag_idx_lo = 0x00..0xFE`，与早期将 Byte 3 置 `0x00` 的 8 位编码逐字节一致。
  - **12 位扩展场景（`> 306,000 bytes` / `256..4095` 分片）**：例如 `306,001 bytes` 拆分为 `frag_total = 256 (0x100)` 个分片：
    - 第 `0..255` 片：`frag_hi = 0x01`，`frag_idx_lo = 0x00..0xFF`，`frag_total_lo = 0x00`；
    - 若帧为 `512` 片（`0x200`），第 `256` 片（`frag_idx = 0x100`）编码为 `frag_hi = 0x12`，`frag_idx_lo = 0x00`，`frag_total_lo = 0x00`。
- **选择性 NACK 包（`pkt_type = 0x03`）**：载荷为丢失的 `seq_num` 列表（每项 2 字节，最多 16 项）；发送端收到后从 2048 包环形缓存中 1ms 内立即重发；若已滑出窗口则回复并触发 `FORCE_IDR`。
- **TCP 交错回退封装**：若 UDP 探测超时 500ms（或客户端主动指定 `force_tcp_fallback = true`），则直接在已建好的 TLS 1.3 TCP 9870 连接上以 `[0x24][channel: u8 (0=Ctrl, 1=Media)][len: u32 BE][payload]` 交错传输，保证严格防火墙下 100% 可用且媒体全程受 TLS 1.3 加密保护。

### 3.3 局域网安全模型与会议室部署建议

QuickScreen v1 面向局域网低延迟投屏场景，各通道的安全边界与部署建议明确如下：

1. **控制通道（TCP `9870` — TLS 1.3 + TOFU 指纹钉扎）**：
   - 全程强制 **TLS 1.3** 加密与完整性校验。电视端首次启动持久化生成自签名证书及 SHA-256 指纹。
   - 桌面端按**规范设备身份**统一钉扎指纹（Trust-On-First-Use）：同一台电视无论通过 Bonjour 发现、6 位快连码或直连 IP 接入均复用同一条信任记录；若目标设备或地址证书指纹变更，连接立即拒绝并提示用户核对电视端显示的 SHA-256 指纹后显式重新信任。
   - 4 位防误投 PIN 通过 `HMAC_SHA256(nonce, pin)` 质询-响应校验，不以明文传输 PIN。
2. **TCP 交错媒体通道（TCP `9870`, `channel = 1`）**：
   - 直接复用控制通道的 **TLS 1.3 会话**，提供端到端的机密性（防局域网抓包窃听）、完整性与防重放保护。
3. **UDP 低延迟媒体通道（UDP `9871` — HMAC 探测认证 + 活跃会话源地址绑定）**：
   - 探测包（`pkt_type = 0x04`）携带 8 字节截断认证标签：`tag = HMAC_SHA256(session_token, "qs-udp:" || session_id || seq_num_be)[0..8]`（总长 24 字节）。接收端用当前活跃会话的 `session_token` 常量时间校验通过后，将活跃会话与该对端 `SocketAddr`（IP:Port）绑定。
   - 绑定后的普通音视频包（`pkt_type = 0x01 / 0x02`）按**当前活跃会话且来源地址匹配**的规则放行；已被抢占或失效会话的滞后 UDP 包会被直接丢弃。
   - **v1 明文说明**：UDP `9871` 上的音视频载荷在 v1 中未做逐包对称加密（AEAD/SRTP），仅依赖探测认证与来源地址绑定防止非活跃会话误注入。
4. **企业 / 共享会议室安全部署建议**：
   - **涉密或共享公共 Wi-Fi 环境**：若需防范同网段被动抓包窃听或源地址伪造，建议将会议室电视部署于**独立隔离 VLAN**，并在桌面端优先启用 **TCP/TLS 交错传输（`force_tcp_fallback = true`）** 以获得全程 TLS 1.3 媒体加密。
   - **防误投与防越权管理**：共享会议室建议同时开启 **4 位动态防误投 PIN** 与 Web 管理端 **受管模式（`managed_pairing_required = true`，需电视本机确认授权）**，或设置管理员密码。

---

## 4. Android TV 嵌入式 Web 配置 API (`http://<TV_IP>:9980`)

### 4.1 RESTful 接口清单

| 方法与路径 | 鉴权 | 说明 |
| :--- | :---: | :--- |
| `GET /api/v1/bootstrap` | 公开 | 返回设备基本信息、版本号、是否需要管理员密码（`auth_required: bool`）、当前投屏活跃状态以及与 mDNS TXT 完全一致的 `max_res` 与分编码能力 `codec_caps`（电视物理 HDMI 输出与 `MediaCodecList` HEVC/AVC 硬件解码能力交集，供桌面端直连探测复用） |
| `POST /api/v1/auth/login` | 公开 | 提交 `{ "password": "..." }`，校验通过返回 24h Bearer Token（未设密码时免调） |
| `GET /api/v1/config` | Token* | 获取完整 `QuickScreenConfig` 配置与已上传图片清单 |
| `PATCH /api/v1/config` | Token* | 增量更新配置（公司名、字号、Logo 尺寸、房间名、布局、主题、安全项等），成功后自动向所有 WS 客户端与 TV UI 广播并按需刷新 mDNS 广播名 |
| `POST /api/v1/media/logo` | Token* | `multipart/form-data` 上传公司 Logo（PNG/SVG/WebP，限 `<= 5MB`），自动保留透明通道并立即刷新 TV 显示 |
| `DELETE /api/v1/media/logo` | Token* | 删除当前公司 Logo |
| `POST /api/v1/media/wallpapers` | Token* | 上传一张或多张已由手机浏览器压缩的壁纸/海报（每张 `<= 8MB`，默认上限 20 张） |
| `PUT /api/v1/media/wallpapers/order` | Token* | 更新壁纸轮播顺序 `{ "ids": ["wp-1", "wp-2"] }` |
| `DELETE /api/v1/media/wallpapers/{id}` | Token* | 删除指定壁纸 |
| `POST /api/v1/session/disconnect` | Token* | 强制断开当前正在投屏的设备（支持 AirPlay、QuickScreen Direct 与内置 DLNA） |
| `GET /api/v1/backup/export` | Token* | 导出 `.qsbackup.zip`（包含 `config.json`、`logo.*` 与所有壁纸）用于多房间克隆 |
| `POST /api/v1/backup/import?keep_room_name=true` | Token* | 上传 `.qsbackup.zip` 导入配置与图库；默认保留目标电视原有房间名防止撞名 |
| `GET /api/v1/update/check` | Token* | 查询 GitHub Releases 最新版本信息（离线时返回 `offline: true`） |
| `POST /api/v1/update/upload-apk` | Token* | 局域网上传新版 `.apk`（流式落盘校验签名包名一致后，在 TV 端触发系统安装 Intent） |

> *注：`Token*` 表示仅当管理员设置了网页管理密码时强制校验 `Authorization: Bearer <token>`；未设密码时自动放行。

### 4.2 实时联动 WebSocket (`/ws/v1/events`)
- **手机端 → 电视端（滑块实时拖动预览，30Hz 节流）**：
  ```json
  {
    "type": "PREVIEW_BRAND_STYLE",
    "logo_height_dp": 72,
    "title_font_size_sp": 38,
    "time_font_size_sp": 64,
    "date_font_size_sp": 18,
    "room_font_size_sp": 28,
    "info_align": "center"
  }
  ```
  电视端 Compose UI 立即按新尺寸重绘 Logo 与公司名称；用户松开滑块后前端再调用 `PATCH /api/v1/config` 持久化落盘。
- **电视端 → 手机端（实时状态同步）**：
  ```json
  {
    "type": "STATE_SNAPSHOT",
    "config_version": 14,
    "cast_state": "CASTING_QSD",
    "active_caster": "Danny's MacBook Pro",
    "active_mode": "extend", // "mirror" | "extend" | "app_window" | "airplay_mirror" | "airplay_video" | "airplay_audio" | "dlna_video"
    "lan_ip": "192.168.1.88",
    "quick_code": "K7M-9P2"
  }
  ```

---

## 5. 本地持久化配置模型 (`QuickScreenConfig`, JSON Schema v1)

存储路径：Android TV `context.filesDir/config.json`（原子替换写入）。

```json
{
  "schema_version": 1,
  "device_id": "qs-8f4a21c9",
  "brand": {
    "logo_visible": true,
    "logo_file": "media/logo.png",
    "logo_height_dp": 56,
    "company_name": "Wujie Studio",
    "title_font_size_sp": 32
  },
  "room": {
    "room_name": "302 观澜会议室",
    "room_font_size_sp": 22,
    "custom_broadcast_name": null
  },
  "display": {
    "layout": "split",
    "card_theme": "dark",
    "info_align": "left",
    "clock_24h": true,
    "time_font_size_sp": 54,
    "show_date": true,
    "date_font_size_sp": 16,
    "show_wifi_hint": true,
    "wifi_ssid": "Office-5G",
    "wifi_password": "",
    "show_quick_code": true,
    "welcome_notice": "支持 iPhone 屏幕镜像或使用 QuickScreen 桌面端无线扩展副屏"
  },
  "wallpapers": {
    "fit_mode": "cover",
    "interval_sec": 15,
    "items": [
      { "id": "wp-default-1", "file": "builtin://aurora-grid", "label": "默认几何背景" }
    ]
  },
  "security": {
    "admin_password_hash": null,
    "hide_standby_qr": false,
    "cast_pin_enabled": false,
    "cast_pin_mode": "dynamic",
    "cast_pin_static": "4829",
    "preemption_policy": "last_wins"
  },
  "system": {
    "auto_start_on_boot": true,
    "keep_screen_on": true,
    "oled_pixel_shift": false,
    "web_port": 9980,
    "control_port": 9870
  }
}
```

### 字段边界校验规则
- `brand.logo_height_dp`：整数区间 `[24, 160]`，默认 `56`。
- `brand.title_font_size_sp`：整数区间 `[18, 64]`，默认 `32`。
- `room.room_font_size_sp`：整数区间 `[16, 48]`，默认 `22`。
- `display.time_font_size_sp`：整数区间 `[32, 96]`，默认 `54`。
- `display.date_font_size_sp`：整数区间 `[12, 32]`，默认 `16`。
- `display.layout`：枚举 `"split" | "immersive" | "guide"`。
- `display.card_theme`：枚举 `"dark" | "light" | "auto"`。
- `display.info_align`：枚举 `"left" | "center"`，默认 `"left"`。
- `security.preemption_policy`：枚举 `"last_wins" | "first_locked"`。
- `wallpapers.interval_sec`：整数区间 `[5, 300]`（或 `0` 表示关闭轮播固定首图）。
