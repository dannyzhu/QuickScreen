# QuickScreen 1.0 整改复审

2026-12-16　·　[首轮评审](05-v1-pre-device-review.md)　·　[实测与截图](review-v2/README.md)　·　[新增回归补丁](review-v2/regression.patch)　·　[真机验收表](review-v1/device-checklist.md)

**建议进入隔离环境的 Direct 真机联调，暂缓共享会议室试点和公开发布。** 首轮“连上却没有画面”的主问题已取得实质进展。电视应用在前台时，H.264 和 HEVC 均能显示连续变化的合成画面。当前最需要处理的是用户取消、指定屏幕消失或关闭音频后仍可能发生的采集，以及电视端两套接收引擎执行不同的准入规则。

现有 **163 项测试通过**，包含首轮 4 项回归。本轮新增 **7 项回归全部复现问题**，其中 4 项针对 Mac 控制器，3 项针对电视协调器。补丁仅在临时副本运行，未改业务代码。原生 AirPlay 的崩溃风险来自源码审查，尚无 iPhone 实测。完整证据和适用范围见[附件](review-v2/README.md)。

## 首轮整改对照

按当前源码和 [PRD](PRD.md) 对照首轮编号。工作区没有 Git 历史，无法按提交归因。“已修”限于原缺陷和列出的验证范围。P0 建议在相关功能试点前处理，P1 在对应场景验收或发布前处理，P2 纳入维护计划。

| 原项 | 结论 | 本次核对 |
| --- | --- | --- |
| S1 · F2　Direct 接收和画面 | 原缺口已修 | Rust 事件与媒体分流，JNI 驱动电视切态。两种编码均实际出画。仍需区分接入与首帧 |
| S2 · F1　AirPlay | 部分完成 | 已接真实 UxPlay，能注册服务。回调和 PIN 仍有阻断，镜像、HLS、纯音频需分开验收 |
| S3　链路与身份 | 部分完成 | TLS、首次信任、证书变更拒绝、UDP 探测认证已接入。设备身份跨入口和普通媒体包保护仍待处理 |
| S4　PIN、策略、端口 | 部分完成 | Direct 使用实际监听端口与策略更新。强断换码、AirPlay 和跨引擎锁定有缺口 |
| S5　升级与分发 | 部分完成 | 缺发布密钥时已阻止生成伪正式 APK。上传限额暂存、解析包名和版本已实现。签名与升级版本预检仍不完整 |
| S6　操作反馈 | 主要问题已修 | 浏览器复验清空广播名、双页同步、改密撤销旧连接。电视已接入查询更新与视频中 Menu 抽屉，仍需实机测遥控器焦点 |
| S7　句柄生命周期 | 原风险已缓解 | [ffi.rs:65–80](../core/crates/quickscreen-core/src/ffi.rs#L65) 改用注册表与 Arc 保留在途引用。异步握手过期另见 R2 |
| S8　配置损坏 | 原覆盖路径已修 | [配置仓库:53–81](../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/config/QuickScreenConfigRepository.kt#L53) 尝试备份恢复，双坏进入写保护。待验证断电和恢复后的访问策略 |
| S9　管理服务职责 | 部分完成 | 已提取统一提交和会话撤销，三份 app.mjs 内容一致。路由、预览、鉴权和落盘仍集中在 WebAdminServer |
| F3　抢占与恢复 | 部分完成 | Direct 对 Direct 的 last_wins 已通过真实 Rust 环回。强断、跨引擎接管和倒计时见 E2、E6、R4 |
| F4　共享范围 | 部分完成 | 选窗取消、首次采集失败、切换失败清理已改。新增用例发现另四条异常路径，见 R1–R3 |
| F5　占用与 PIN | 原缺陷已修 | Direct 对 Direct 的 first_locked 返回占用，菜单栏可前往主窗输入 PIN |
| F6　默认值与协商 | 原缺陷已修 | 默认 1080p60，实际请求和协商结果穿透 FFI。H.264 单能力、HEVC 优先的模拟器结果均符合请求 |

## Standards

工程实现有 6 项需跟进。E1–E4 涉及原生稳定性、资源归属和授权。E5–E6 涉及升级判断和界面状态。

### E1 · P0 · AirPlay 回调表不完整，常规会话存在原生崩溃风险

**源码确认。** [uxplay_jni.cpp:699–720](../android-tv/app/src/main/cpp/uxplay_jni.cpp#L699) 把回调表清零后未设置 `audio_set_client_volume`、`conn_feedback`、`video_pause`、`video_resume`。[raop.c:625](../android-tv/app/src/main/cpp/third_party/uxplay/lib/raop.c#L625) 直接复制此表。完整设备信息查询和心跳分别在 [raop_handlers.h:168](../android-tv/app/src/main/cpp/third_party/uxplay/lib/raop_handlers.h#L168) 和 [1290](../android-tv/app/src/main/cpp/third_party/uxplay/lib/raop_handlers.h#L1290) 直接调用前两项，镜像暂停恢复在 [raop_rtp_mirror.c:592–594](../android-tv/app/src/main/cpp/third_party/uxplay/lib/raop_rtp_mirror.c#L592) 调用后两项。发现列表可见时，这些路径仍可能尚未执行。

**处理及验收。** 在 JNI 适配层实现必要回调，并在启动时校验必需项。原生测试逐一覆盖信息查询、心跳、暂停及恢复。再用 iPhone 完成连接、旋转、暂停、继续和断开，观察电视进程是否存活及能否再次投屏。

### E2 · P0 · AirPlay 在播时，Direct 入口绕过锁定并可能停掉新声轨

**协调器已复现，黑屏或无声待双端验证。** 现有测试走 `requestQsdSession`。真实 Rust 事件走 [onExternalQsdStarted:218–256](../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/coordinator/CastSessionCoordinator.kt#L218)，直接替换旧会话。开启 first_locked，Alice 已在镜像，注入 Bob 的 Direct 启动后当前投屏者变为 Bob。

[QuickScreenCoreBridge.kt:248–269](../android-tv/app/src/main/java/com/quickscreen/tv/airplay/QuickScreenCoreBridge.kt#L248) 在仲裁前已清参数集、启动声轨、更新格式。随后停止旧 AirPlay 的 [disconnectCurrent:112–121](../android-tv/app/src/main/java/com/quickscreen/tv/airplay/UxPlayBridge.kt#L112) 又释放共享解码器并停止声轨。[解码器:106–119、159–167](../android-tv/app/src/main/java/com/quickscreen/tv/media/LowLatencySurfaceDecoder.kt#L106) 释放时清空 Surface，若 Compose 复用原视图，仅靠格式更新可能无法重新绑定。

**处理及验收。** 把跨引擎准入放到返回 WELCOME 之前。先决定放行，再按旧会话 ID 释放，最后绑定新画面和声音。迟到的旧回调不得操作新资源。两个方向各测锁定和抢占，锁定要保留旧画面与声音并告知占用者，抢占要验证新首帧、声音、旧端退出且不重连。

### E3 · P0 · PIN 未同步至 AirPlay，Direct 强断后动态码未换

**源码与新增用例。** [服务:120–124](../android-tv/app/src/main/java/com/quickscreen/tv/service/QuickScreenForegroundService.kt#L120) 只更新 Direct。[原生适配:594–602](../android-tv/app/src/main/cpp/uxplay_jni.cpp#L594) 从 `activePin` 取值，未找到对该字符串的赋值。尚无证据表明 iPhone 能按电视显示的四位码准入。

另一路中，[forceDisconnect:621–639](../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/coordinator/CastSessionCoordinator.kt#L621) 先把状态置为空闲，迟到的 [onExternalQsdEnded:334–353](../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/coordinator/CastSessionCoordinator.kt#L334) 因会话不匹配直接返回，跳过换码。顺序码测试中强断后仍为首个码。

**处理及验收。** 统一普通结束、管理员强断和抢占的收尾逻辑，每个已结束的会话仅换码一次，先同步准入策略再显示。按 FR-TV-12、FR-WEB-07、FR-IOS-01 分别验证固定码、动态码、错码、旧码和重复结束事件。AirPlay 尚未支持防误投时要明确限制其可用范围。

### E4 · P0 · 受管模式承诺本机确认，实际默认批准

**浏览器已复现。** 在临时 Ktor 实例开启“修改配置前需电视本机配对授权”，另一独立页面刷新后直接改名成功。[WebAdminServer.kt:102、889](../android-tv/tv-web/src/main/kotlin/com/quickscreen/tv/web/WebAdminServer.kt#L102) 默认批准，[Android 服务:256–272](../android-tv/app/src/main/java/com/quickscreen/tv/service/QuickScreenForegroundService.kt#L256) 没有注入本机确认逻辑。[WebSocket:519–542](../android-tv/tv-web/src/main/kotlin/com/quickscreen/tv/web/WebAdminServer.kt#L519) 单独处理密码状态，未统一检查配对。

**处理及验收。** 能力未接通前隐藏开关或明确标为不可用。受管模式按浏览器会话申请短时授权，由电视本机确认。未批准、拒绝、超时、撤销后均不得改配置或推送预览，批准 A 不应放行 B。保留普通家庭模式的免密初装流程。

### E5 · P1 · 升级预检缺少当前安装信息

[ApkUpdateValidator.kt:21–23、99–110](../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/backup/ApkUpdateValidator.kt#L21) 校验包名、最低版本 1 和签名块存在性。当前工程 versionCode 为 100，服务使用默认校验器，随后[调用系统安装器](../android-tv/app/src/main/java/com/quickscreen/tv/update/ApkInstaller.kt#L9)。预检可能把同版、旧版或不匹配的签名标成可升级，最终安装结果仍由系统决定。

从当前安装包取得版本与签名信息，按支持的升级路径校验候选包。分别反馈文件收到、预检失败、等待电视确认、安装结果。用同签高版、同版、低版、异签包和用户取消验收。正式 TV 包与 Mac 公证状态见[产物记录](review-v2/README.md#4-产物)。

### E6 · P1 · 电视宽限期会结束，但数字始终显示 15 秒

**模拟器和单测均复现。** [Rust:1068–1103](../core/crates/quickscreen-core/src/session.rs#L1068) 发出一次宽限开始事件，[协调器:299–315](../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/coordinator/CastSessionCoordinator.kt#L299) 只保存初值，[界面:98](../android-tv/app/src/main/java/com/quickscreen/tv/ui/CastOverlays.kt#L98) 直接显示。断流后第 2、8 秒截图相同，第 16 秒已回到待机。

按 FR-TV-13 以单调时钟计算剩余秒数，Rust 继续决定最终超时，恢复或切换会话立即取消旧计时。复测第 2、8 秒应分别约为 13、7 秒，同时验证 8 秒内恢复不会被旧定时器切回待机。

## Spec

需求与用户可见行为有 5 项需跟进。R1–R3 由 4 个独立的替身测试复现。它们可以证明控制器选择了哪个目标、何时调用了采集接口、是否向传输层交包。未采集真实个人画面或声音，也没有据此认定真实数据已经外泄。

### R1 · P0 · 已选外屏消失时，首次连接会改投主屏

FR-MAC-05 要求投射所选的物理显示器。[CastController.swift:185–190、231、535](../macos/Sources/QuickScreenKit/CastController.swift#L185) 在连接前刷新列表，发现原目标不存在就改选主屏，后续校验看到的是新值。模拟外屏 999 不在列表时，采集替身实际收到主屏 100。重连时已有目标检查，首次连接仍会漏过。

仅在从未选过屏幕时自动取默认值。显式选择丢失时保留目标信息，提示“原显示器已断开，请重新选择”，确认前不启动视频或音频。验收应覆盖拔线后点击投屏、握手中拔线、恢复前拔线。

### R2 · P0 · 点击取消后，迟到的连接成功仍会启动投屏

[菜单栏:66–81](../macos/Sources/QuickScreenApp/MenuBarPopoverView.swift#L66) 在连接期间提供取消。挂起握手，调用并等待 `disconnect()` 完成，再交付 WELCOME，采集替身仍启动一次。[控制器:259–273、491–501](../macos/Sources/QuickScreenKit/CastController.swift#L259) 没有在异步返回后核对本次连接是否仍有效，[FFI:488–553](../macos/Sources/CoreBridge/QuickScreenCoreFFI.swift#L488) 会安装返回的句柄。现有事件轮询代次无法覆盖尚未安装的连接。

按 FR-MAC-01、07，在握手开始时生成操作 ID。取消、锁屏、休眠、改连另一台电视时先使其失效。等待连接、PIN、恢复和启动采集后都核对 ID，过期结果只清理自己的句柄。验收取消后零采集、零音频、零副屏，且旧连接不能覆盖后发连接。

### R3 · P0 · 关闭声音和“仅共享画面”都可能继续交付音频

FR-MAC-10、11 涉及音频热切换与本机恢复。需要同时处理两条路径。

| 触发 | 证据与观察 | 通过条件 |
| --- | --- | --- |
| 用户关闭电视声音，SET_AUDIO 失败 | [CastController.swift:458–478、637–641](../macos/Sources/QuickScreenKit/CastController.swift#L458) 在等待信令后才停主 Tap。抛错时替身仍运行，随后送出的 1 包到达传输层 | 点击关闭立即阻止两路新包、丢弃待发音频、停止 Tap 并恢复本机出声，再异步通知电视。信令失败不恢复采集 |
| 单窗主 Tap 启动失败 | [主窗:543–546](../macos/Sources/QuickScreenApp/MainWindowView.swift#L543) 显示“仅共享画面”，[控制器:573–615](../macos/Sources/QuickScreenKit/CastController.swift#L573) 仍可能放行 ScreenCaptureKit 备用音频。注入的 1 包到达传输层 | 区分等待音轨、正在使用备用音频和仅画面。显示仅画面时，主路和备用路均为零包。允许备用音频时要明确显示共享范围与本机出声状态 |

建议真机验收使用可区分的三路声音，分别来自目标应用、同应用另一窗口和另一应用。按产品约定核对整应用音频范围，再测静音、断网、权限拒绝和进程退出。

### R4 · P1 · 管理员强断被当成网络闪断，跨引擎接管也可能触发重连

**实测到发送端事件，后续行为由代码推断。** 管理页强断后电视立即返回 IDLE，Rust 发送端收到 `connection_lost`。[session.rs:587–605、1519–1524](../core/crates/quickscreen-core/src/session.rs#L587) 将 BYE 原因丢弃。[Swift 桥:705](../macos/Sources/CoreBridge/QuickScreenCoreFFI.swift#L705) 和 [控制器:690–708](../macos/Sources/QuickScreenKit/CastController.swift#L690) 会走闪断保活，最多 15 秒内可能继续保留副屏和静音 Tap。AirPlay 接管 Direct 时，[电视服务:86–92](../android-tv/app/src/main/java/com/quickscreen/tv/service/QuickScreenForegroundService.kt#L86) 同样调用强断，丢失新投屏者名称。

现有 [testReceiverForceDisconnectDeliversConnectionDroppedEvent](../macos/Tests/CoreBridgeTests/RustCoreFFIIntegrationTests.swift#L322) 恰好要求收到掉线事件。因此该测试通过仍会掩盖体验问题。按 FR-MAC-07、10 把管理终止、被抢占、意外断链分成三种结果。前两种立即释放并通知原因，重连次数为零。仅意外断链保留恢复窗口。增加从电视强断到 Mac 恢复本机声音的完整断言。

### R5 · P1 · 同一电视经不同入口连接时，信任记录分开且缺少重新配对入口

FR-MAC-03、04 提供发现、快连码和 IP 入口。[WireModels.swift:246、277–284](../macos/Sources/QuickScreenKit/WireModels.swift#L246) 分别使用广播设备 ID 与手动地址 ID。[传输层](../macos/Sources/CoreBridge/QuickScreenCoreFFI.swift#L483) 按该 ID 查指纹。用户可能在另一入口再次经历首次信任。证书变化时[提示重新信任](../macos/Sources/QuickScreenKit/ServiceProtocols.swift#L158)，[存储层](../macos/Sources/QuickScreenKit/TrustedDeviceCertStore.swift#L56) 有清除方法，界面未找到核验入口。

建议以已核实的设备身份关联多个地址。换证时展示电视端可比对的信息，经用户明确确认后更新。验收同一设备从发现、快连码、IP 进入时复用已确认身份，地址被另一设备使用时必须重新核验。

## 方案、界面与下一轮验收

**先把准入、播放和终止的含义对齐。** 两套接收引擎保留各自协议实现，由同一个协调器决定谁可以接入、何时接管资源和谁可以结束。Mac 端将用户选择、正在进行的连接、已生效的采集范围分别保存。这样可直接用会话 ID 检查迟到回调，界面也能从实际播放和音频状态生成提示。

| 场景 | 本次看到的结果 | 下一步 |
| --- | --- | --- |
| TV 待机 | [默认画面](review-v2/grace16.png) 右侧已有房间名、快连码和地址。无海报时，左侧大块渐变区域空置，二维码视觉权重较高 | P2 · 缺素材时自动展示两步投屏指引，区分“电脑投屏码”和“管理员配置码”。实测 3 米可读性、扫码与焦点 |
| TV 播放 | [首帧前](review-v2/before.png) 已是 CASTING_QSD 并提示“已连接”，[发帧后](review-v2/cast106.png) 画面可见且提示消退。另一次桌面在前台时接口也显示在投 | P1 · 应用未在前台、等待首帧、正常播放分别反馈。已有 [hasRenderedFirstFrame](../android-tv/app/src/main/java/com/quickscreen/tv/media/LowLatencySurfaceDecoder.kt#L208)，建议将首帧结果回传，超时提供重试和返回待机 |
| 手机管理 | 12 组视口与默认页面组合无横向溢出，抽查的可见控件满足 44×44。广播清空、同步和改密断连已恢复 | P1 · 受管模式显示具体授权对象与期限，撤销后即时关闭旧连接。实机补测多图操作、长错误提示和弱网保存 |
| Mac 主窗及菜单栏 | 模式选择取消、启动失败清理和异步退出已有改进。声音描述、取消和丢失屏幕仍可能误导用户 | P0 · 两入口共享实际状态。取消后显示已停止，只有在后台确实停止时才确认。丢屏时禁止自动改投，备用音频工作时标清来源 |

**协议与工程收尾。** [协议 §3.2](03-protocol-and-api-spec.md#L145) 仍写 Opus 和约 300KB 上限，现实现为 PCM16，并已有跨 306,000 字节的 12 位分片扩展测试。补齐实际格式、扩展协商和兼容样例。[UDP 探测](../core/crates/quickscreen-core/src/media.rs#L301) 有 HMAC，[普通音视频包](../core/crates/quickscreen-core/src/session.rs#L446) 按当前会话和来源地址接收。会议室部署应明确媒体保密、完整性和重放处理要求，单独验收 UDP 路径。本次模拟器实测走 TCP。备份已改为按引用导出并保留目标安全和系统设置，仍需在低内存盒子验证批量导入峰值。开机受限时已有恢复通知代码，需实测通知权限关闭时的恢复入口。

**建议按以下顺序复验。**

1. **隔离联调**。先修 R1–R3，复跑首轮与本轮用例，再用合成内容测 Mac 三种模式和双向音频切换。E1 修复后再接入 iPhone。E4 未完成时不在共享网络开放管理功能。
2. **会议室试点前**。完成 E2–E4、E6、R4、R5。两种策略 × 两个接管方向，逐项记下新旧发送端、电视画面、声音、PIN 和重连次数。对照[真机检查表](review-v1/device-checklist.md)补测 UDP、8 秒恢复、16 秒超时、延迟、2 小时漂移及 24 小时稳定性。
3. **发布前**。完成 E5、正式签名升级和干净 Mac 首次安装。将 app 单测加入统一脚本，拆开接口可达、首帧显示和端到端体验三项结果，分别保存证据。

**分轴汇总**　Standards 共 6 项（4 P0、2 P1），首要风险为 AirPlay 原生回调缺失。Spec 共 5 项（3 P0、2 P1），首要风险为共享超出用户确认的范围。两轴存在关联，按各自验收条件关闭。
