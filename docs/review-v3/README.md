# QuickScreen 全项目代码审查

> 本文记录 1.0.36 修复前的状态。请查看 [1.0.42 修复与回归结果](regression-results.md)。下方两个复现补丁保留为历史证据，当前工作区已包含对应回归用例，无需再次应用。

2026-12-19 · 工作区 1.0.36 · `main` / `5815992` · [控制器与 Android 回归用例](regression.patch) · [传输故障模拟](transport-faults.patch)

**建议暂缓面向公司和公共场所发布。** 单窗口共享的音频边界在 macOS、Windows 都失效过。Windows 卸载器可能删除用户原有文件和驱动。电视端有跨会话停解码、关闭服务死锁和对外返回投屏者名称的风险。

按整个项目审查，含历史实现、59 个已修改文件、83 个未跟踪文件，包括 Windows 客户端。以审查开始时的本地内容为准。范围覆盖 Android TV、JNI/UxPlay 接口、Direct、AirPlay、DLNA、Web 管理、Rust 核心、macOS、Windows、打包脚本和 CI。对第三方库只审查项目集成边界。没有逐行审计第三方实现、驱动二进制或系统框架。

依据为 [产品与体验](../01-product-and-ux-spec.md)、[系统架构](../02-system-architecture.md)、[协议与 API](../03-protocol-and-api-spec.md)、[PRD](../PRD.md) 和最新需求。以“主屏幕不显示任何客户信息”覆盖旧版产品文档第 103、186 行的实名提示和曲目卡片要求。P1 表示建议发布前修复，P2 表示应安排近期修复。行号均为应用测试补丁前的工作区行号。下方独立核验与两个审查维度分别计数，同一问题可能有多份证据。

## 独立核验

### 画面、声音和身份信息

**R1 · P1 · Windows 切到单窗口时仍能开启系统声音，控制器测试复现。** [controller.rs](../../windows/crates/quickscreen-win-kit/src/controller.rs#L1025) 第 1025–1037、1218–1255、1465–1516、2139–2140、2779–2785 行。切换时新采集代次已生效，但活动会话仍是镜像。此时打开声音会按旧模式选择 `SystemGlobal`。[Go 界面](../../windows/internal/app/backend.go#L240) 第 240、289 行将两次操作放入独立 goroutine。测试挂起窗口采集后打开声音，记录到 `[SystemGlobal]`，违反架构第 318 行。切换中先保存开关意愿，窗口、进程和代次一致后才开启采集。补测取消切换和从窗口 A 切到 B。macOS 的独立证据见 F1。

**R2 · P1 · 公开的 Web 初始化响应仍带有投屏者姓名，静态确认。** [WebAdminServer.kt](../../android-tv/tv-web/src/main/kotlin/com/quickscreen/tv/web/WebAdminServer.kt#L206) 第 206–224 行直接返回 `snap.activeCaster`。[WebModels.kt](../../android-tv/tv-web/src/main/kotlin/com/quickscreen/tv/web/WebModels.kt#L68) 将其序列化为 `active_caster`。密码与配对状态不会过滤此字段。协议第 208 行只要求公开当前投屏状态。该问题影响局域网隐私，与电视待机显示分开处理。建议公开响应只保留状态和模式，确有需要时由授权管理界面单独获取名称。用带明显标记的虚构设备名覆盖未登录、未配对、会话结束三种响应。

### Android TV 与 AirPlay

**R3 · P1 · 带连接停止或重启 AirPlay 可能死锁，静态调用链。** [uxplay_jni.cpp](../../android-tv/app/src/main/cpp/uxplay_jni.cpp#L1353) 第 1002–1006、1353–1355 行持有 `g_ctx.mutex`，第 964–980 行停止 HTTP 线程并等待退出。[httpd.c](../../android-tv/app/src/main/cpp/third_party/uxplay/lib/httpd.c#L757) 第 757 行等待的线程会在 646–653、229 行逐个销毁连接，经 [raop.c](../../android-tv/app/src/main/cpp/third_party/uxplay/lib/raop.c#L579) 回到 JNI 第 413–422 行。计数先被清零，再递减也会进入结束回调，第 386 行重新等待同一把锁。[服务销毁](../../android-tv/app/src/main/java/com/quickscreen/tv/service/QuickScreenForegroundService.kt#L599) 同步走这条路径。建议锁内标记停止并摘除实例，锁外停止并等待线程，再释放 JNI 引用。用保持控制连接时反复停启服务的限时测试验收。尚无真机卡死堆栈。

**R4 · P1 · 旧 AirPlay 回调会停止新 Direct 画面，JVM 复现。** [UxPlayBridge.kt](../../android-tv/app/src/main/java/com/quickscreen/tv/airplay/UxPlayBridge.kt#L636) 第 636–654 行在检查会话归属前就调用 `stopDecodingPreservingSurface`。旧镜像结束信号迟到时，协调器仍为 `CASTING_QSD`，新解码器却从运行变成停止。违反架构第 146 行。建议回调携带原会话代次，先校验再释放该代次持有的资源，并覆盖同模式 A→B 的晚到回调。

**R5 · P1 · 先到先得模式下，先到的音频能挡住同一投屏的画面，JVM 复现。** [JNI](../../android-tv/app/src/main/cpp/uxplay_jni.cpp#L798) 第 451、508、524、798–809 行只记录 `usingScreen`，镜像准入由视频回调触发。[Kotlin 桥](../../android-tv/app/src/main/java/com/quickscreen/tv/airplay/UxPlayBridge.kt#L585) 第 585–600 行先建立纯音频会话，随后[协调器](../../android-tv/tv-core/src/main/kotlin/com/quickscreen/tv/coordinator/CastSessionCoordinator.kt#L556) 第 556–570 行按忙碌拒绝镜像。测试模拟了该回调顺序，手机实际出现此顺序的频率未知。应以原生连接标识关联音视频，允许同一会话升级，保持其他设备受锁定策略约束。

**R6 · P2 · 默认后投抢占对纯音频失效，JVM 复现。** [UxPlayBridge.kt](../../android-tv/app/src/main/java/com/quickscreen/tv/airplay/UxPlayBridge.kt#L589) 第 589–595 行发现 Direct 正在投屏就返回，协调器收不到新音频请求。现有 [协调器用例](../../android-tv/tv-core/src/test/kotlin/com/quickscreen/tv/coordinator/CastSessionCoordinatorTest.kt#L282) 直接调用准入方法，绕过了这个分支。应在确认新流身份后交由统一仲裁，避免旧流的尾包反向抢占。按产品第 143 行分别测两种策略。

**R7 · P2 · mDNS 发布失败后可能长期不可见，静态确认。** [UxPlayBridge.kt](../../android-tv/app/src/main/java/com/quickscreen/tv/airplay/UxPlayBridge.kt#L190) 第 190–215、354–402 行在端口监听成功时就记住广播名。异步注册失败仅置发布状态为假，同名更新被跳过，旧注销回调也可能覆盖新注册状态。[Direct 注册](../../android-tv/app/src/main/java/com/quickscreen/tv/service/QuickScreenForegroundService.kt#L792) 失败仅记录日志。建议分开管理监听与发布状态，只接受当前 listener 回调，对失败做有上限的退避重试。Sony 的同名冲突已有后缀处理和测试，此项是另一种可能导致设备不可见的情形，未认定为历史故障根因。

### Rust 传输、发现与构建

**R8 · P1 · 握手回复失败使接收器残留占用，故障模拟复现。** [session.rs](../../core/crates/quickscreen-core/src/session.rs#L1013) 第 1013–1074 行在写出 `WELCOME` 前已登记活动会话，写入失败直接返回，跳过第 1380 行清理。模拟写失败，宽限期设 100 ms，350 ms 后仍有会话。先到先得模式下后续用户会被拒绝。第 1135–1149 行恢复握手存在同样的提前提交路径，仅做了静态检查。建议以连接 ID 为条件回滚失败的新建或恢复，避免误清已接管的新连接。

**R9 · P2 · 主动断开也会进入断线倒计时，故障模拟复现。** [session.rs](../../core/crates/quickscreen-core/src/session.rs#L2056) 第 1817–1836、2056–2067 行仅等待 BYE 排队，忽略错误，25 ms 后中止写任务并返回成功。模拟写任务延迟 80 ms，现有测试观测到 `saw_ended=false, saw_grace=true`。协议第 145–153 行要求区分主动断开和意外掉线。建议由写任务在写出并刷新后通知调用方，并对超时明确返回错误。这是 Direct 的现象，不能据此解释 AirPlay 曲目信息残留。

**R10 · P2 · 收藏设备在非默认 Web 端口上会被判断为离线，静态确认。** [TV 服务](../../android-tv/app/src/main/java/com/quickscreen/tv/service/QuickScreenForegroundService.kt#L737) 允许配置端口并在冲突时顺延 10 个端口。[macOS](../../macos/Sources/QuickScreenApp/AppContainer.swift#L120) 第 120、245–272 行固定探测 9980，失败时移除单播记录。[Windows](../../windows/internal/qsengine/rust/src/lib.rs#L213) 同样传入固定默认值。应在发现记录和收藏中持久化实际管理端口，区分管理端口与投屏控制端口。验收时关闭 mDNS 并让 9980 被占用，确认收藏仍可发现。

**R11 · P2 · 自动加版本号依赖任务拼写，临时副本复现。** [build.gradle.kts](../../android-tv/app/build.gradle.kts#L14) 第 14–35 行按原始任务名前缀在配置阶段加号。不存在的 `:app:compileNonexistent` 使 1.0.36 变为 1.0.37，合法缩写 `:app:compDebKot` 执行了 `compileDebugKotlin` 却仍为 1.0.37。[Windows CI](../../.github/workflows/build-windows.yml#L60) 也绕过了[脚本](../../scripts/build-windows.sh#L90)的版本分配。进位算法测试通过。建议所有产物入口统一分配版本，覆盖任务缩写、多目标、无效任务及 CI 重跑。测试、查询和 dry-run 保持不加号。

**R12 · P2 · 两份 Windows 锁文件均不能锁定构建，命令复现。** [工作区锁文件](../../windows/Cargo.lock#L376) 和 [引擎锁文件](../../windows/internal/qsengine/rust/Cargo.lock#L348) 仍记录 1.0.32，且缺少 Symphonia 依赖。两次独立的 `cargo test --locked` 都返回 101。[版本脚本](../../scripts/bump-version.sh#L252) 只同步工作区清单。建议分离应用版本与内部包版本，或同步更新两份锁文件并在 CI 强制锁定。另有独立的质量检查失败，详见验证表。

**R13 · P1 · 直接 Gradle 打包可静默缺少 Direct 与 Sony 所需的 ALAC 软件解码，构建复现。** [CMakeLists.txt](../../android-tv/app/src/main/cpp/CMakeLists.txt#L141) 第 141–149 行允许没有 Rust 核心库时继续构建，[uxplay_jni.cpp](../../android-tv/app/src/main/cpp/uxplay_jni.cpp#L589) 第 589–601 行会编译掉软件解码。临时副本移除预编译库、旧 CMake 缓存与产物后，`:app:assembleDebug` 成功，解包确认两个 ARM 架构都有 `libquickscreen_jni.so`，均缺 `libquickscreen_core.so`。[build-apk.sh](../../scripts/build-apk.sh#L150) 第 150–158、255–263 行会准备并校验库。建议 Gradle 显式依赖 Rust 构建，或在缺库时让完整产品构建失败。只有明确声明的精简变体可跳过。未发现已装 Sony 的 APK 缺库证据。

## 验证记录

全部命令在临时副本执行。未向电视安装 APK，未修改生产源码、版本文件或设备配置。以下数字为现有测试，合计 **416 项通过**，不含版本脚本和后加的故障用例。部分依赖需要先生成或刷新，无法据此认定干净构建已通过。

| 范围 | 结果 | 限制 |
| --- | --- | --- |
| Android | app 63、tv-core 49、tv-web 31，共 143 项通过。Debug Lint 0 错误、13 警告。含预编译库时原生构建通过 | 主机 JVM 和构建验证，未在电视运行新增用例 |
| Web 管理 | Node 15 项通过 | 主要覆盖工具函数，未操作真实管理员浏览器 |
| Rust 核心 | `cargo test --workspace --locked` 53 项通过，含 ALAC 精确采样和短包测试 | `cargo clippy --locked --all-targets -- -D warnings` 在 [session.rs:2167](../../core/crates/quickscreen-core/src/session.rs#L2167) 报 `field_reassign_with_default`，会阻断 [verify-phase1.sh:99](../../scripts/verify-phase1.sh#L99)。改用结构体初始化即可。Release 编译成功，但本机 rust-objcopy 缺 libLLVM，剥离调试信息时告警 |
| macOS | Swift 40 + 85 + 21，共 146 项通过 | 未用真实桌面音频或真机验证竞态 |
| Windows | 临时刷新依赖后 Rust 53 项通过，Windows GNU 目标交叉检查通过。生成宿主机原生模块后 Go 3 个包共 6 项通过，MyGo vet 通过 | 初次裸跑 Go 缺原生模块，按 CI 先做 `go tool mygo native check ./internal/qsengine` 后通过。测试宿主为 macOS，未在 Windows 执行驱动安装、卸载或 WASAPI |
| 版本和工作区 | 1.0.98 → 1.0.99 → 1.1.0 → 1.1.1，版本码连续。原有改动 `git diff --check` 通过 | 脚本算术正确，编译入口仍有 R11 的问题 |

### 7 个可复现的失败场景

[regression.patch](regression.patch) 仅在测试文件里增加 Android 3 个、Swift 1 个、Windows 控制器 1 个用例。[transport-faults.patch](transport-faults.patch) 在 Rust 测试构建中增加故障开关和 1 个用例，并复用原有主动断开用例。补丁是复现材料，不包含修复。两份都已对本工作区执行 `git apply --check`。在包含未跟踪文件的临时副本根目录，使用与项目相同的编译环境，逐条运行下列命令。当前版本预期各组定向测试返回非零。

```bash
git apply docs/review-v3/regression.patch
git apply docs/review-v3/transport-faults.patch
(cd android-tv && ./gradlew :app:testDebugUnitTest --tests '*AppLogicTest.review*')
(cd core && cargo build --release --locked)
(cd macos && swift test --filter testReviewSwitchThenAudio)
(cd windows && cargo test --workspace review_switch_then_audio -- --nocapture)
(cd core && QS_REVIEW_FAIL_WELCOME=1 cargo test --locked --lib review_failed_welcome -- --ignored --nocapture)
(cd core && QS_REVIEW_SLOW_WRITER=1 cargo test --locked --lib arc_sender_send_bye_and_shutdown_ends_session_immediately_without_grace -- --nocapture)
```

| 用例 | 观察 |
| --- | --- |
| reviewLateEnd | 仍属 Direct，解码器已停止 |
| reviewAudioFirst | 纯音频先占用，随后镜像准入返回 false |
| reviewAudioLastWins | 预期纯音频接管，实际仍属 Direct |
| testReviewSwitchThenAudio | 单窗口切换期间启动全局采集，模拟传输收到 1 个合成音频包 |
| review_switch_then_audio | 采集替身记录 SystemGlobal，未验证实际音频外发 |
| review_failed_welcome_releases_receiver | 回复写入失败后接收器仍被占用 |
| arc_sender_send_bye_and_shutdown_ends_session_immediately_without_grace | 写任务延迟时触发重连宽限，未立即结束 |

### 电视专项结论与待验证项

- [主屏状态](../../android-tv/app/src/main/java/com/quickscreen/tv/ui/QuickScreenUiState.kt#L65) 未传递投屏人姓名、媒体 URL 或曲目信息。[切换提示](../../android-tv/app/src/main/java/com/quickscreen/tv/MainActivity.kt#L326) 只显示模式。没有发现旧音频卡片重新显示的路径。调试浮层仍能显示音频类型和性能指标，设备日志仍有包含客户名称的条目，例如 [QuickScreenCoreBridge.kt:325](../../android-tv/app/src/main/java/com/quickscreen/tv/airplay/QuickScreenCoreBridge.kt#L325)，建议同样脱敏。
- 控制连接保留时释放纯音频、旧音频结束回调、30 秒空闲回收、Direct 和 AirPlay 广播名分离的现有测试通过。新增用例进一步覆盖跨引擎和先音频后画面的顺序。
- 发布前应让 Sony 和 Fire TV 使用同一完整 APK，分别验证 iPhone 同时发现两台设备、待机唤醒后重新发现、纯音乐停止、断网回收、切换 Direct 和 AirPlay、旧回调到达后仍有画面。用虚构的设备名、曲名、封面检查待机、提示、错误返回和诊断浮层。此次没有重新连接两台电视或用 iPhone 验收。
- Windows 卸载回归应在可还原的隔离虚拟机内进行，预置无关文件和已有的虚拟显示驱动，分别测试勾选与跳过驱动安装。保留原文件、驱动、音量状态作为验收条件。

## Standards

### 明确的规范偏差

1. **S1 · P1 · Windows 副屏可能选中实体屏。** [vdd_controller.rs:223–259](../../windows/crates/quickscreen-win-sys/src/win/vdd_controller.rs#L223) 按 `!before_ids.contains(&m.id)` 选第一个新屏。此时若热插拔实体屏，可能改变其分辨率并采集其内容。超时路径也未撤销添加请求。按架构第 312、326 行校验驱动和显示器身份，失败回滚。测试并发接屏和超时。
2. **S2 · P1 · Windows 可能恢复错音频设备。** [mute_guardian.rs:74–89、217–248](../../windows/crates/quickscreen-win-sys/src/win/mute_guardian.rs#L74) 仅记录 `"default"`。从未静音的 A 切到原本静音的 B，断开时可能误解除 B 静音而 A 仍静音。按架构第 320 行保存并恢复原端点 ID。
3. **S3 · P1 · 强杀后可能丢失静音恢复数据。** [mute_guardian.rs:75–82、95–114、188–192](../../windows/crates/quickscreen-win-sys/src/win/mute_guardian.rs#L95) 应用静音只写 `st.app_pid_muted`。系统静音也忽略持久化和启动守护失败。按架构第 321 行在静音前确认可恢复，测试主进程异常退出和写入失败。
4. **S4 · P2 · 码率建议只更新统计值。** [Windows 控制器:2275–2278](../../windows/crates/quickscreen-win-kit/src/controller.rs#L2275) 和 [macOS 控制器:1555–1556](../../macos/Sources/QuickScreenKit/CastController.swift#L1555) 收到 `BITRATE_HINT` 时未同步调整编码器。Windows 与架构第 313 行的动态调码率要求有偏差。用编码器替身验证实际收到调整调用。

### 生命周期与维护判断

5. **S5 · P2 · 守护进程会累积。** [mute_guardian.rs:77–88、126、157](../../windows/crates/quickscreen-win-sys/src/win/mute_guardian.rs#L77) 解除静音后清空启动标记，已有守护进程仍执行 `WaitForSingleObject(handle, INFINITE)`。建议按主进程复用，反复投屏后检查守护进程数。
6. **S6 · 可维护性建议 · 两个退出分支存在重复代码。** [controller.rs:2287–2339](../../windows/crates/quickscreen-win-kit/src/controller.rs#L2287) 的抢占和主机终止重复了 `self.send_queue.reset(false)` 等二十余行清理。可提取收尾流程，保留各自状态和提示。此项属于工程判断。

## Spec

1. **F1 · P1 · macOS 共享窗口可能发送全系统声音。** 产品第 163 行要求“仅转发所选应用的声音”。[CastController.swift](../../macos/Sources/QuickScreenKit/CastController.swift#L625) 第 625–634、775–783、907–927、1425–1446、1877–1885 行在新窗口启动期间保留旧镜像会话。此时开声音，新令牌允许系统音频入队。模拟采集和传输已复现。建议将音频开关意愿与采集启动分开，目标提交前不打开任何旧路由。
2. **F2 · P1 · Windows 卸载删除范围过大。** 架构第 330 行要求“可选 IddCx 驱动安装与干净卸载器”。[QuickScreen.nsi:178–194](../../windows/installer/QuickScreen.nsi#L178) 在脚本存在时就运行卸载逻辑，即使安装时未选驱动。[uninstall-vdd.ps1:78–106、120–134](../../windows/installer/vdd/uninstall-vdd.ps1#L78) 以通用名称匹配 PnP 设备和 OEM 包。安装目录可自选，最后还递归删除整个目录。若选择已有共用目录，无关文件也可能丢失。仅按安装清单删除自有文件、实际新增的设备实例及驱动包，保留原有内容。未执行卸载。
3. **F3 · P1 · Windows 静音恢复不完整。** 架构第 321 行要求“强杀也能恢复本机声音”。[mute_guardian.rs:69–85、95–124](../../windows/crates/quickscreen-win-sys/src/win/mute_guardian.rs#L69) 单窗口静音仅存内存，全局静音只记录默认设备。与 S2、S3 是同一组实现，需分别验证切换输出设备和应用异常退出。
4. **F4 · P2 · macOS 音频未按协议转换。** 架构第 288 行要求“转换为 48kHz 16-bit Stereo PCM”。[SystemAudioTapEngine.swift:178–195](../../macos/Sources/QuickScreenSystem/SystemAudioTapEngine.swift#L178) 只读首个缓冲区并硬编码采样率。44.1 kHz 或非交错输入可能变速或丢声道。读取实际格式，重采样并交错输出。用左右独立信号验证时长和声道。
5. **F5 · P2 · 随包 Windows 驱动的三个 4K 档位没有实现缩放差异。** 架构第 326 行要求“4K HiDPI / 4K 2K HiDPI / 4K60”。[vdd_protocol.rs:163–165](../../windows/crates/quickscreen-win-sys/src/vdd_protocol.rs#L163) 仅用缩放比例区分三档，[vdd_controller.rs:245–246、335–346](../../windows/crates/quickscreen-win-sys/src/win/vdd_controller.rs#L245) 的 MttVDD 路径未应用缩放参数，还忽略初次设置失败。需验证 200%、150%、100% 实际缩放并反馈失败。

**Standards 共 6 项，最高 P1，副屏可能误投实体屏。Spec 共 5 项，最高 P1，单窗口共享可能转发系统声音、卸载可能误删用户文件。**
