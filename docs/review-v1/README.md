# 1.0 评审实测记录与回归附件

[返回评审](../05-v1-pre-device-review.md) · [真机检查表](device-checklist.md) · [四项回归测试补丁](regression.patch)

> 首轮 4 项测试已并入当前源码。下方补丁命令仅适用于首轮快照。请使用[整改复审记录及新补丁](../review-v2/README.md)复测当前版本。

2026-12-16 在 Apple Silicon Mac 上检查当前工作区。以下数据只对应本次源码快照及现有分发包。没有启动真实投屏或采集个人桌面，未安装 APK，未用电视、iPhone 或 iPad 测试。

## 1. 基线

在项目根目录运行 `./scripts/verify-phase1.sh --all`，退出码 0。各组通过数相加为 **118**。单独列出的互通脚本不再折算测试个数。

| 检查 | 结果 | 能证明的范围 |
| --- | --- | --- |
| Rust | 33 通过 | 协议核心、FFI 及本机测试，Release 库构建成功 |
| Android | 25 通过 | tv-core 与 tv-web 的 JVM/Ktor 测试。应用的 testDebugUnitTest、testReleaseUnitTest 都为 NO-SOURCE |
| H5 | 6 通过 | Node 工具函数，未覆盖页面交互 |
| macOS | 54 通过 | SwiftPM 运行 16、27、11 项，含 Swift/Rust 真实环回及测试替身。Swift 构建和关闭签名的 Xcode Debug 构建成功 |
| 互通脚本 | PASSED | Python 驱动 Rust dylib、localhost TCP 握手及测试字节重组，另做 JNI C++ 语法检查 |

[verify-phase1.sh](../../scripts/verify-phase1.sh#L195) 195–201 在互通脚本不存在或不可执行时仍会标为 PASSED。本次确实执行了脚本。[e2e-interop.sh](../../scripts/e2e-interop.sh#L70) 的接收端运行在本机，测试帧为示例字节，JNI 使用 `-fsyntax-only`。[Swift 互通测试](../../macos/Tests/CoreBridgeTests/RustCoreFFIIntegrationTests.swift#L68) 也有实际网络传输与手动恢复。建议分开显示“协议环回、JNI 构建、APK 首帧、硬件验收”，缺测试任务应标明跳过或失败。

| 补充命令 | 本次结果与建议 |
| --- | --- |
| `cd android-tv && ./gradlew :app:lintDebug` | 0 错误、18 警告。离线缓存缺依赖，正常联网重跑成功。优先看 LeanbackUsesWifi，纯以太网盒子应声明 Wi-Fi 为可选。其余包括旧依赖、冗余版本判断和图标，按产品范围处理 |
| `cd core && cargo clippy --all-targets --workspace --offline` | 构建通过，31 条警告。其中 27 个 unsafe 函数缺 Safety 说明。优先补全句柄有效期、缓冲区长度、可否并发和释放责任，避免跨语言调用猜测 |
| `cd core && cargo fmt --all -- --check` | 未通过，首处差异为 ffi.rs 第 387 行。仅检查，未执行格式化写回 |

## 2. 新增的四项回归测试

仅把补丁应用在临时副本中，格式整理后在第二个干净副本复跑。**4 个用例失败，共 6 条失败断言**。这些用例与上面的 118 项分开统计。前两个用真实 Rust 接收器和产品使用的 Swift FFI 适配器，后两个用工程原有的测试替身模拟采集启动异常。

| 用例 | 场景 | 原版观测值 | 修复判据 |
| --- | --- | --- | --- |
| testReviewFirstLocked | 无 PIN，先到先得，A 投屏后 B 连接 | B 得到 `pinChallenge("rust-pin-challenge")` | B 收到 `BUSY_LOCKED`，A 保持播放 |
| testReviewLastWins | 后投抢占，A 和 B 依次成功握手 | 只收到各自的 UDP 模式事件。等待 2 秒，A 仍未收到 `preempted` | 主动向 A 送达抢占事件。补丁留 2 秒容忍调度，真机按 PRD 1 秒验收 |
| testReviewFailureOnInitialCapture | 副屏建立后首次启动采集抛错 | `isCasting=false`，显示器替身仍存在，传输断开次数 0 | 回收虚拟屏，断开一次，不遗留会话 |
| testReviewFailureOnSwitchCapture | 镜像并采集全局音频，切窗口时新采集抛错 | `selectedMode=appWindow`、`isCasting=true`、全局音频替身仍在运行 | 本次采用保守的失败停投方案，停止旧音频并退出投屏。若后续设计允许明确回滚，应同步更新断言并验证用户能确认真实共享范围 |

本次没有测到实际音频外泄，替身记录证明控制器没有执行相应停止动作。补丁只扩展两个测试文件。可在项目根目录按以下方式复跑，原目录的测试源码保持不变。需要当前工程的 macOS、Swift 和 Rust 构建环境。

```bash
set -eu
review_dir="$(mktemp -d)"
mkdir -p "$review_dir/macos"
cp -R macos/Package.swift macos/Sources macos/Tests "$review_dir/macos/"
(cd core && cargo build --workspace --release)
ln -s "$PWD/core" "$review_dir/core"
patch -d "$review_dir" -p1 < docs/review-v1/regression.patch
(cd "$review_dir/macos" && swift test --filter testReview)
```

## 3. 浏览器复现

复制 tv-core 和 tv-web 到临时目录，按 [WebAdminServerTest.kt](../../android-tv/tv-web/src/test/kotlin/com/quickscreen/tv/web/WebAdminServerTest.kt#L61) 的方式用临时配置和媒体目录启动 Ktor，监听 `127.0.0.1` 随机端口，模拟地址为 `192.168.1.88`。Chrome 无头浏览器用真实 HTTP 和 WebSocket 访问该服务。没有伪造前端接口返回。测完已停止服务。

- **改名清除**。进入品牌展示，展开高级广播设置，填“展厅电视”后移焦，再清空并移焦。两次均返回 200，第二次返回的广播名仍为“展厅电视”，输入框回填。应随当前房间名变化。可让客户端提交 `clear_custom_broadcast_name=true`，服务端字段见 `WebModels.kt:52–57`。
- **多窗口**。两个页面均显示实时同步。在页面 A 把房间名改为“新房间”并移焦，等待 1.2 秒。A 标题为“新房间”，B 仍为“QuickScreen TV”。此为管理页面同步问题，未测 mDNS 广播延迟。
- **布局与上传**。四页在 320、390、768 × 844 CSS 像素视口逐页测量，默认内容下页面滚动宽度等于视口宽度。上传一张长文件名 PNG 后显示缩略图，在 320、390 宽度下也未发现横向溢出。按钮按 DOM 盒模型实测，未测试真实手机命中率、HEIC 和微信环境。
- **原型**。查看了本地原型工作台的电视与手机、Mac 双入口、iOS 流转三个视图。仅用作设计参照。下列截图均来自 Ktor 页面。

[品牌页 390](390-brand.png) · [布局页 390](390-layout.png) · [安全页 320](320-security.png) · [运维页 390](390-system.png) · [长文件名上传 390](390-upload.png)

## 4. 分发包核对

现有三份 SHA-256 校验文件均匹配。以下为本次核对值的前 12 位，仅用于识别版本。哈希匹配不能证明这些产物一定由当前源码生成。

| dist 文件 | SHA-256 前缀 | 核对结果 |
| --- | --- | --- |
| QuickScreen-TV-1.0.0-debug.apk | `1f2c55e2b7b9` | apksigner 通过，Android Debug 证书 |
| QuickScreen-TV-1.0.0-release.apk | `b7e2bb052c89` | apksigner 通过，和 Debug 证书指纹相同。包含 arm64-v8a 和 armeabi-v7a 的 core、JNI 动态库及 Web 资源 |
| QuickScreen-macOS-1.0.0.dmg | `4db7ae0c5e34` | DMG 显示 Developer ID Application 签名身份。只读挂载后对包内主程序运行 lipo，结果为 x86_64 和 arm64。未验证公证或干净系统首次打开 |

`dist/QuickScreen.app` 独立目录为 arm64 开发签名制品，不能用它代替正式 DMG 做架构判定。`scripts/build-dmg.sh:180–217,237–255` 允许签名失败回退 ad-hoc，公证为可选。建议内部包和公开发布任务分离，发布任务验证证书、架构、公证和校验清单，任何必需项缺失即停止。
