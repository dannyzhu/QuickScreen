# 第一期开发构建与实测 · 2026-12-20

[设计索引](README.md) · [验收标准](06-test-acceptance.md)

**状态**　Q71、Q72 和本机诊断服务已有可安装版本。Windows 来宾系统尚未完成电视实测，第一期保留验收项。普通 Direct 桌面播放、全屏 Space、待机、AirPlay、DLNA 及完整 Web 管理仍按后续阶段排期。

## 试用

1. Mac 或 Windows 启动时接收服务关闭。发送页照常选择电视，或者通过 IP、快连码选择仅检测。快速检查展示 TLS 连接耗时，配套接收端另测请求往返。老版本可单测本机编码，不提供接收解码或网络质量结论。
2. 在空闲电视的遥控器菜单开启「允许投屏前完整检测」。也可从已授权的电视 Web 管理页设置。未设置管理密码或受管配对时，远端网页不能直接打开该权限。仅在可信网络开放，用完可随时关闭。
3. 在电脑的连接质量区域手动执行完整检测。配套接收端校验身份，启用投屏 PIN 时还需通过验证。测试不会申请屏幕或麦克风采集。正常来投会终止诊断。返回的建议须明确采用或保存，不会自动改动固定 4K。
4. 在设备偏好中选择要记住的参数。未勾选的字段跟随全局值。临时调整、停用记忆和清除偏好分别生效。临时地址不能代替设备身份。证书变化须重新确认，窗口分享每次重新选窗。
5. 测试另一台电脑时，在对端手动启动接收服务并通过本机 Web 设置允许完整检测。在发送端输入对端显示的快连码或 IP 加端口。当前桌面仅接收网络检测，独立发布 `_qsdiagnostic._tcp`，不会宣称能播放普通投屏。桌面测试目标暂用手工入口。设置页可以独立于服务开启，仅绑定回环，临时授权最长 10 分钟，重新打开会替换上一次入口。

## 构建与回退

| 产物 | 工作区路径 |
|---|---|
| Android TV | `dist/QuickScreen-TV-1.1.8-debug.apk` |
| Windows x64 | `dist/QuickScreen-Windows-1.1.10-x64-Portable.zip`，同版本 Setup.exe |
| Windows ARM64 | `dist/QuickScreen-Windows-1.1.11-arm64-Portable.zip`，同版本 Setup.exe |
| Apple Silicon | `dist/debug/QuickScreen.app` 和 `dist/debug/QuickScreen-macOS-1.1.12-debug.dmg` |

各次打包独立取号。已核对 Windows 和 APK 校验和、Mac 应用签名与 DMG 完整性。回退可先关闭完整检测、停止桌面接收，恢复原有投屏。若要回滚程序，使用稳定基线 `bbaf660` 的独立工作树构建。电视保留原签名并使用更高版本号覆盖安装，避免卸载清空配置。

## 实测结果

Fire TV 已从 1.1.1-debug 更新至 1.1.8-debug。Mac 发送 1280×720 H.264 合成图，60 帧，无音频。初次实测发现解码器保留尾帧及首个关键帧丢失风险。接收端增加输入等待和结束排空，两端编码器定期请求关键帧。最终三轮均完成，检测开关已恢复关闭。

| 轮次 | TLS 往返中位数 | UDP 末档有效吞吐 | 末档丢包 | 到达抖动 | 解码回报 | 平均离屏耗时 |
|---|---:|---:|---:|---:|---:|---:|
| 1 | 5.6 ms | 33.8 Mbps | 0.09% | 0.11 ms | 60/60 | 56.4 ms |
| 2 | 5.6 ms | 33.3 Mbps | 0.06% | 0.10 ms | 60/60 | 54.2 ms |
| 3 | 5.7 ms | 33.8 Mbps | 0.00% | 0.12 ms | 60/60 | 52.0 ms |

UDP 按 8、20、40 Mbps 目标逐级发送，吞吐按去重字节数与发送窗口计算。离屏耗时包含解码器内部排队。流水线可同时处理多帧，平均延迟不能直接换算为帧率。此测量不覆盖物理屏幕显示时间、持续 4K 编解码或最大网络容量。当前保守建议限于试用 1080p 30 fps，尚未做多档合成视频比较。

另一次测试在完整检测运行时发起真实 Direct 静音合成图投屏。检测提前退出，无有效建议，电视确认首帧并在断开后恢复 IDLE。旧 Fire TV 与 Sony 1.1.2 均通过快速检查。Sony 正在使用其他应用，保留原版本。

## 可重复验证

| 检查 | 结果 |
|---|---|
| 共享 Rust | 工作区 76 项通过，另单跑故障注入 1 项通过。Clippy 和格式检查通过 |
| Swift | 172 项常规用例通过，两个按需开启的真机用例另行在 Fire TV 通过 |
| Windows 代码 | Rust 工作区 77 项通过。Go 竞态检测 18 个测试及子测试通过。MyGo native check、vet 和双架构交叉打包通过 |
| Android TV 与 Web | 138 个应用、51 个核心、35 个 Web 服务和 20 个 Node 测试通过。独立 Android instrumentation 用例仅编译，实际解码通过上述端到端用例验证 |
| 桌面控制 | 独立临时配置验证冷启动、回环授权、无效来源、入口替换、开关、忙碌状态和端口释放。默认 9870/9980 有冲突时使用 9970/10080 |

从项目根目录运行以下检查。最后两条命令需要手动指定空闲、已启用检测的测试电视。最后一条会显示约两秒无声测试图。

```sh
(cd core && cargo test --workspace --locked)
(cd core && QS_REVIEW_FAIL_WELCOME=1 cargo test --lib review_failed_welcome_releases_receiver -- --ignored)
(cd core && cargo build --release)
python3 -B scripts/test-desktop-server.py --lan
(cd macos && swift test)
(cd windows && cargo test --locked --workspace && go tool mygo native check ./internal/qsengine && go test -count=1 -race ./...)
(cd android-tv && ./gradlew :app:testDebugUnitTest :tv-core:test :tv-web:test)
(cd android-tv/web-admin && npm test)
(cd macos && QS_QUALITY_TV="$TV_IP" QS_QUALITY_FULL=1 swift test --filter QualityBridgeTests)
(cd macos && QS_QUALITY_TV="$TV_IP" QS_QUALITY_HANDOFF=1 swift test --filter DiagnosticHandoffTests)
```

## 仍待验收

- VMware Fusion 当前没有运行中的虚拟机。需在 Windows 上实际运行 Media Foundation 编码与电视完整检测，另测物理 GPU，不能用交叉编译代替。
- 仍需验证 Sony 新版、两台真实桌面间的诊断、切换设备并重启后的实际画面与音频路由，以及锁屏和网络切换的长稳表现。接口变化时当前接收服务停止，恢复需手动开启。
- Android TV 的检测按设备开关、空闲状态及 PIN 准入。独立热保护、完整限速和异常网络矩阵仍需额外测试。桌面普通播放留在阶段 2。
