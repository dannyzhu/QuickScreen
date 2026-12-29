# macOS AirPlay 接收辅助进程

自 v1.1.54 起，`scripts/build-macos-debug.sh` 生成的本地 arm64 Debug 应用与 DMG 内置接收组件。自 v1.1.82 起，`scripts/build-dmg.sh` 也会内置 Universal 接收组件。单独的 Xcode、SwiftPM 构建仍需自行准备组件。QuickScreen 启动时不会自动接收。仅在用户开启接收、允许 AirPlay 且无需 PIN 时启动独立子进程。关闭或父进程退出时，子进程释放监听端口并撤销 Bonjour 广播。请在可信局域网内使用。测试期间也会短暂注册 AirPlay 和 RAOP 服务。

## 从另一台 Mac 验证高清镜像

1. 在接收端打开「接收」，选择实际输出的显示器，勾选「显示调试信息」并允许接收。需要使用 AirPlay 时请在可信网络中测试，启用 PIN 会限制为 Direct。
2. 进入「在浏览器中打开设置 → 投屏安全 → 接收协议」。先保留两个「自动」选项。自动分辨率使用目标屏幕的物理像素和比例，在 60 Hz 屏上最高请求 3840×2160、60 fps。超过 4K 时，自动帧率上限为 30 fps。可手动选 60 fps，低刷新率屏幕仍按 30 fps 请求。实际编码格式和输出帧率由发送端决定。
3. 在发送端用 macOS 控制中心的「屏幕镜像」选择 QuickScreen，分别试用镜像和扩展桌面。用非隐私画面检查细字和滚动效果。接收端调试栏的「声明」是握手请求，「实收」是解码图像像素。系统显示的桌面缩放尺寸、接收窗口大小和目标屏幕像素都不能代替实收值。
4. 在接收端接有 5K 显示器时，可手动选择「5K · 实验性」，保存后断开并重新连接。只有实收 5120×2880 才能确认传输了这一尺寸。若调试栏显示 H.264 且硬解请求失败，建议把分辨率和帧率都改回「自动」，或使用 QuickScreen Direct 扩展副屏并选择「自动匹配」。此设置不影响 YouTube 视频直投、DLNA 或 QuickScreen Direct。

缺少 HEVC 硬件解码能力时使用 1080p 兼容模式。若在首帧前至少有两次关键帧解码失败且断开时仍没有图像，下次连接会临时降低请求上限，从 5K 到 4K，再到 1080p。修改分辨率或帧率、切换目标屏幕或重启接收服务可重新尝试，已保存的偏好不变。若发送端在出帧前就拒绝连接，请手动选 1080p 重试。

## 本机构建与安装

需要 Xcode 命令行工具、Python 3、当前架构的 OpenSSL 3 开发头文件与静态 libcrypto。脚本依次检查 MacPorts 和 Homebrew 安装位置，也可设置 OPENSSL_ROOT 指向本机可信安装前缀。播放器集成测试需要 ffmpeg。

本地 Debug DMG 使用与主程序一致的 macOS 14.2 部署目标。构建机的静态 libcrypto 也应支持该目标，可用 `OPENSSL_ROOT` 指向相应的构建目录。脚本会检查架构和动态依赖，先签名组件，再把组件摘要写入主程序的 Info.plist 并签名主程序。运行时只使用包内组件，校验失败不会回退到用户目录。测试机只需退出旧版并将 DMG 内的整个应用拖到「应用程序」替换。

从已挂载的 Debug DMG 验证接收组件和临时局域网会话时，使用以下命令。测试会短暂广播接收服务。

```bash
cd macos
QS_TEST_APP_PATH="/Volumes/QuickScreen Debug/QuickScreen.app" QS_TEST_AIRPLAY=1 QS_TEST_INSTALLED_AIRPLAY=1 QS_LAN_TEST=1 swift test --filter 'MacAirPlayTests|AirPlaySessionTests'
```

仅需为未打包的开发构建单独安装时，从仓库根目录执行以下命令。不带参数时仅构建并执行离线测试，不开启网络监听。第二条命令会额外启动临时服务测试协议。安装命令也会重新构建并测试。

```bash
macos/AirPlayHelper/build.sh
macos/AirPlayHelper/build.sh --test
macos/AirPlayHelper/build.sh --install
```

安装位置为 `~/Library/Application Support/QuickScreen/AirPlay/quickscreen-airplay`。不需要 sudo。目录必须属于当前用户，且其他用户不可写。安装器拒绝符号链接和现有目标，采用同卷硬链接原子新增文件，权限为 0700。更新时先关闭接收并核对原文件来源，再自行移走原文件。卸载时关闭接收并删除该辅助程序即可。

```bash
cd macos
QS_TEST_AIRPLAY=1 swift test --filter MacAirPlayTests
QS_TEST_AIRPLAY=1 QS_TEST_INSTALLED_AIRPLAY=1 swift test --filter MacAirPlayTests
QS_TEST_INSTALLED_AIRPLAY=1 QS_LAN_TEST=1 swift test --filter AirPlaySessionTests
```

第一组使用构建目录中的程序，第二组启停和直投使用真实安装路径。两组的音频、视频回调测试都使用 build/test-feed 合成输入。最后一组短暂开启完整接收服务，使用本机局域网地址提供合成静音 HLS，并向接收会话输入合成镜像帧。该测试不要求电视或手机参与。

## 协议边界

- 接收进程通过标准输入输出管道与应用通信，标准错误和第三方调试日志丢弃。仅回传播放所需的图像、音频、媒体 URL 和控制事件。广播标识为持久化的随机本地地址，不读取物理网卡地址。
- 镜像交付 H.264 或 HEVC Annex B、关键帧标志和毫秒时间戳。RAOP 音频使用 AudioToolbox 转为 44.1 kHz 双声道有符号 16 位 PCM。音频独立停止不会关闭仍在显示的镜像。
- 普通 /play 的 HTTP(S) URL 需走播放器预检。FCUP 的本地播放清单仅接受运行中辅助程序的固定地址 `http://localhost:<端口>/master.m3u8`，其他端口、路径和查询参数不享有本机访问例外。主清单可能引用远端分片。FCUP 支持在就绪前提交非零起始位置，并在初次定位未成功时就绪后重试。HTTP 200 只表示接收了请求，真实渲染应检查 AVPlayerLayer 和播放进度。
- 控制连接与分片请求生命周期分开处理。手机的事件连接断开后等待约一秒，原会话重连时撤销结束通知。普通分片连接关闭不会停止播放。每半秒同步播放进度，缓冲状态变化也会回传。
- 镜像时管道读取会等待解码器空位，避免开窗期间连续丢掉非关键帧。这一路不依赖 Direct 的关键帧请求机制。
- 只有 Mac 本地交给 AVPlayer 的 HLS 主清单调整起播顺序，优先选择峰值不超过 6 Mbps 的 1080p、其次不超过 5 Mbps 的 720p。先考虑 AVC 和 HEVC，同档优先较低峰值。同时具备预算内的 AVC 或 HEVC 高清档和不超过 1.8 Mbps 的兼容 480p 退路时，播放器的清单略去短边小于 480 的视频档。仅含低清的清单保留全部档位，音轨、字幕和无分辨率的条目保留。AVPlayer 根据网络和设备继续调整。Mac 在打开媒体前注册系统可用的 VP9 补充解码器。未能正确解析的流标签或 URI 对保持输入顺序。测试可单独运行 `build/test-master`。
- 仅验证非受保护媒体。自动测试没有覆盖 iPhone 实机、实际 YouTube FCUP、AAC/HEVC 设备互通、长时间播放或受保护内容。无法根据 URL 回调或合成帧推断上述链路通过。

## 来源与许可

本目录不复制第三方源码。构建时直接引用项目 Android TV 目录中已有的代码及服务发现接口，未修改其实现。

- [UxPlay](../../android-tv/app/src/main/cpp/third_party/uxplay/LICENSE) 及其内置 [llhttp](../../android-tv/app/src/main/cpp/third_party/uxplay/lib/llhttp/LICENSE-MIT)，分别随附 GPL v3 和 MIT 许可文本。
- [libplist](../../android-tv/app/src/main/cpp/third_party/libplist/COPYING.LESSER) 随附 LGPL v2.1 许可文本。
- 其他依赖包括本机 OpenSSL 3 的静态 libcrypto、系统 DNS-SD、AudioToolbox、CoreFoundation、Security 和 zlib。各依赖按其随附许可使用。

## Mac 正式包

在仓库根目录运行 `scripts/build-dmg.sh --strict-release`。打包脚本校验 OpenSSL 3.6.3 源码归档的 SHA-256，分别构建 arm64 与 x86_64 接收组件，并检查动态依赖。可通过 `OPENSSL_SOURCE_ARCHIVE` 指定同一归档的绝对路径。应用先签名辅助程序，再将签名后的摘要写入 Info.plist，最后签名主程序。组件的许可文件位于 `Contents/Resources/AirPlayLicenses`。

Developer ID 签名和 Apple 公证是两个步骤。提供钥匙串公证配置名后，打包时可设置 `NOTARY_PROFILE` 并加上 `--notarize`。已有签名的 DMG 也可直接提交公证，装订并验证票据后应重新计算 DMG 的 SHA-256。
