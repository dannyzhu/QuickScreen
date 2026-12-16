# 1.0 整改复审 · 复现记录

[复审结论](../06-v1-fix-review.md) · [7 项新增测试补丁](regression.patch) · [首轮实测](../review-v1/README.md) · [真机检查表](../review-v1/device-checklist.md)

2026-12-16，Apple Silicon Mac。工作区无 Git 历史，按文件内容和本轮产物核对。所有新增测试仅应用到临时副本。未修改电视配置，未采集真实桌面或麦克风，未向外部分发。

## 1. 基线与新增用例

| 执行范围 | 观察 |
| --- | --- |
| `./scripts/verify-phase1.sh --all --emulator` | 退出 0。Rust 41、tv-core 27、tv-web 7、Web 10、Swift 73，合计 **158**。含原 4 项回归。fmt、Clippy、Android Lint、调试 APK、Swift/Xcode、TLS 环回、JNI 编译检查通过 |
| `cd android-tv && ./gradlew :app:testDebugUnitTest --rerun --offline` | `AppLogicTest` 5 通过。现有合计 **163**。主脚本第 111 行未包含此任务，第 263 行的模拟器通过条件仅为 bootstrap 接口可达 |
| 在副本应用本轮补丁，两次执行 | 新增 Swift 4 个用例失败，共 5 个断言。Kotlin 3 个用例失败。下列 7 项独立于现有基线 |

下表省略测试名的共同前缀 `testRecheck`。Mac 用替身驱动真实控制器，Android 直接调用原生桥使用的协调器入口。

| 端与测试名 | 操作及期望 | 当前观察 |
| --- | --- | --- |
| Swift · MissingMirrorDoesNotStartMainDisplay | 指定的屏幕 999 已不在屏幕列表，禁止启动采集 | 启动了主屏 100 |
| Swift · CancelPendingConnectRejectsLateWelcome | 挂起握手，等取消完成，再返回 WELCOME，应零次采集 | 启动了 1 次 |
| Swift · AudioOffWorksWhenSignalFails | 关闭声音，令 SET_AUDIO 抛错，若采集仍活跃则注入一包音频 | 采集仍在运行，传输替身收到 1 包 |
| Swift · SilentWindowAfterTapFailure | 单窗主 Tap 启动抛错，在当前“仅共享画面”错误状态下注入备用音频 | 传输替身收到 1 包。若产品选择明确告知并授权备用音频，需同步调整此断言 |
| Kotlin · ExternalDirectRespectsLockedAirPlay | 先锁定 Alice 的 AirPlay 镜像，再注入 Bob 的 Direct 启动事件 | 当前投屏者变成 Bob |
| Kotlin · ExternalGraceClockProgresses | 收到 15 秒宽限事件，虚拟时钟前进 5 秒，预计剩 10 秒 | 仍是 15 秒。下方另有模拟器独立证据 |
| Kotlin · ForceDisconnectRotatesDynamicPinOnce | 指定顺序码，强断后再交付同一会话的结束事件，预计只换一次码 | 仍是首个测试码 1122，未切换到 3344 |

### 在临时目录复跑

从项目根目录执行。适用于本次 macOS 环境，需已缓存 Gradle 依赖。已用新副本验证命令，两个测试命令在当前版本均预期返回非零。首轮 `testReview*` 已并入源码，不要重复套用首轮补丁。

```bash
review_dir=$(mktemp -d)
mkdir -p "$review_dir/macos" "$review_dir/android-tv"
cp -R macos/{Package.swift,Sources,Tests} "$review_dir/macos/"
(cd core && cargo build --workspace --release)
ln -s "$PWD/core" "$review_dir/core"
rsync -a --exclude build --exclude .gradle --exclude .cxx \
  android-tv/{gradle,gradlew,gradle.properties,settings.gradle.kts,build.gradle.kts,tv-core,tv-web} \
  "$review_dir/android-tv/"
# 临时副本只运行 JVM 测试，不加载依赖 Android SDK 的 app 模块
sed -i '' '/^if (hasAndroidSdk())/,$d' "$review_dir/android-tv/settings.gradle.kts"
patch -d "$review_dir" -p1 < docs/review-v2/regression.patch
(cd "$review_dir/macos" && swift test --filter testRecheck)
(cd "$review_dir/android-tv" && ./gradlew --offline :tv-core:test --tests '*testRecheck*')
```

## 2. 模拟器显示与断线

Android 14 TV 模拟器，1920×1080。已装 APK 与 `dist/QuickScreen-TV-1.0.0-debug.apk` 的 SHA-256 均为 `da1dcfd09ac8f839bf776d93901043ba1a87bf02e3004b418818701e76ad3b52`。下图均为模拟器截图的缩小版。

1. ADB 转发 9870 和 8080。用 FFmpeg 的 testsrc2 生成 1280×720、30fps、1 秒的 H.264 与 HEVC Annex B 测试片，循环播放。用本机 Release 动态库 `qs_sender_connect_ex`，模式 mirror，关闭声音，强制 TLS 上的 TCP 交错通道。
2. 分别声明 `h264` 与 `h265,h264`，实际协商为 H.264 和 H.265。按访问单元拆包，配置与关键帧分开调用 `qs_sender_send_video`。在发送循环索引 34、106 时截屏。两次画面内计时、斜线及底部图形位置均变化。
3. 通过管理接口结束本轮测试会话，返回 `{"disconnected":true,"cast_state":"IDLE"}`，发送端轮询得到 `{"type":"connection_lost"}`。没有运行真实 SwiftUI 客户端，Mac 进入重连的判断来自事件映射及控制器实现。
4. 另起 H.264 会话，发送 50 帧后调用 `qs_sender_drop_abruptly`。第 2、8 秒都是 RECONNECT_GRACE，截屏原文件逐字节一致。第 16 秒为 IDLE。本次验证超时退出，未验证在第 8 秒恢复成功。

| 场景 | 较早截屏 | 较晚截屏 |
| --- | --- | --- |
| H.264 | ![H.264 前段](cast34.png) | ![H.264 后段](cast106.png) |
| HEVC | ![HEVC 前段](hevc34.png) | ![HEVC 后段](hevc106.png) |
| 突然断流 | ![断流 2 秒，仍显示 15 秒](grace2.png) | ![断流 8 秒，仍显示 15 秒](grace8.png) |
| 状态边界 | ![尚未发送媒体时已提示连接](before.png) | ![断流 16 秒回待机](grace16.png) |

另一次观察中，模拟器位于系统桌面，接口仍报告 CASTING_QSD，截屏持续显示桌面。回到应用前台后重测才观察到上表画面。未确认进入后台的原因。建议将“应用在后台时如何提示接收”列入真机验收，不能仅凭接口状态判定播放成功。

## 3. 管理页实测

复制 tv-core、tv-web，使用临时配置、媒体目录和默认授权参数，在回环地址随机端口启动 Ktor。通过本机 Chrome 创建两个独立浏览器上下文。下述修改只作用于这份临时配置。

- 四个标签页依次测 320、390、768 × 844 CSS px，12 组默认页面均无横向溢出。可见的 button、summary、.btn 和 range 控件盒子未发现任一边小于 44px。未覆盖图库有图时的所有动态按钮、微信或真实手指操作。
- 输入“展厅电视”再清空，两次 PATCH 均返回 200，保存的配置不再包含旧值。A 改房间名，480ms 后读取 B 的标题，已经同步。保存管理员密码后，A、B 原有 WebSocket 均关闭。
- A 打开受管模式，读取 bootstrap 确认 `managed_pairing_required=true`。B 刷新后直接修改房间名，PATCH 200，bootstrap 返回新名称。该实例未注入本机授权提供器，与 Android 服务的构造方式一致。未在实体电视上操作配对。

## 4. 产物

- 两份 `.sha256` 校验通过。正式命名的 DMG 通过 `hdiutil verify`。只读挂载后，内部应用通过 `codesign --verify --deep --strict`，为 Developer ID Application 签名，arm64、x86_64 两个切片均声明最低 14.2。旁边的 `dist/QuickScreen.app` 是 arm64 开发签名调试产物，交付时应与正式包分目录。
- `xcrun stapler validate` 对该 DMG 和内部应用均报告未附票据。此结果不能判断是否已在线公证。需核对公证记录、装订票据，并用干净 Mac 做首次安装。常规验证脚本链接本机 Rust 库时另有目标版本 27.3 高于 14.2 的警告，建议与 `scripts/build-dmg.sh:117–119` 统一构建环境。
- 本次 dist 只有 TV 调试 APK。未安装、升级或重签任何包。正式签名与原机覆盖安装留待发布验收。
