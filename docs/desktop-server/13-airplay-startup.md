# AirPlay 视频直投起播验证

2026-12-22。Android TV 1.1.74、Mac 1.1.75、Windows ARM64 1.1.76 和 x64 1.1.77。各平台独立构建，按构建顺序递增版本号。

## 从手机到播放器

手机通过 FCUP 把主清单和分轨清单交给接收组件。过去组件会按原始顺序串行请求所有分轨，字幕排在前面也会拖延起播。现在优先请求兼容的高清视频和对应默认音频，最多同时请求两条。按请求标识和完整路径匹配回复，避免同名文件和乱序回复串轨。首对可播清单就绪时只通知一次播放器，其他档位和字幕继续载入。收到停止后立即丢弃当前清单。

- 已知但未到的分轨在本地返回 503 和 Retry-After。失败和未知路径返回 404。再次获取主清单时会剔除已知失败轨。首选音轨失败优先尝试同组的其他音轨。
- Mac 保留 AVPlayer 自适应选档和画面。终止性播放失败后，最多再读取两次主清单，恢复位置、暂停意图和清晰度上限。停止后取消重试。
- Android TV 由 Media3 短时排除失败轨，保留设备解码限制。HLS 首次播放缓冲门槛为 1 秒，发生卡顿后沿用原恢复阈值。
- Windows 先选兼容档位，满足条件时预加载目标视频轨。只有匹配点播时间轴和音频组才允许切换。切换两秒后仍无法稳定推进、同步或满足高清硬解条件时回到原轨。手动选档会按进度重新加载。

## 如何读调试面板

FCUP 计时从接到手机播放请求到首批可用清单就绪。后续各时间点以本机播放器载入为起点，不能把各个累计时间相加。Mac 的首像素与提交、Android 的解码输出与首帧回调、Windows 的播放器状态采样都无法测量面板实际亮起时间。显示缺失值表示没有该项观测。调试面板不应记录清单或分片地址。

## 本轮记录

| 验证 | 观测 | 限制 |
| --- | --- | --- |
| iPhone YouTube → Mac 上的接收组件和 Windows 播放代码 | FCUP 478 ms，本机清单 5 ms，首包 2233 ms，首个完整分片观测 2421 ms，首帧 7897 ms，H.264 1920×1080 | 静音离屏。进度一度停在 4.611 秒，随后推进至 36.12 秒。初始位置合并传递在此轮之后增加，仅用合成片复验 |
| Windows 播放代码与本机 libmpv | 合成 1080p H.264 升至 3840×2160 VP9，独立 AAC 音轨保持。连续 3 轮在 1.833 秒播放位置采样到 4K，音画偏差 7.0–8.7 ms，播放器报告丢帧 0 | 本机回环及 Mac 硬解，不能据此判断 VMware 是否有 4K 硬解或实际屏幕是否闪黑 |
| Mac 接收端 | 真实辅助进程与合成 HLS、故障回退、字幕、倍速、停止和图层保帧测试通过。另跑 100 轮 Direct 合成投屏和接收端重启 | Direct 的耗时单独统计，不代表 YouTube 起播 |
| Android TV | 256 项 Kotlin 测试通过，原生分轨和字幕测试通过地址及未定义行为检测，调试 APK 通过 ABI 和签名校验 | 未在 Sony 或 Fire TV 上安装本版 |

## 复验入口

在项目根目录执行以下测试。原生测试直接编译 Android 共用源文件。Mac 脚本通过本机合成手机请求覆盖慢字幕、404、乱序与停止。Windows 适配器复用同一套手机请求。播放器离屏测试需要 ffmpeg 和本机 libmpv。

```bash
lib=android-tv/app/src/main/cpp/third_party/uxplay/lib
stage=$(mktemp -d)
for test in subtitles fcup; do
  /usr/bin/clang -g -O1 -Wl,-dead_strip -fsanitize=address,undefined -I"$lib" \
    "scripts/test_tv_$test.c" "$lib/airplay_video.c" "$lib/logger.c" -o "$stage/$test"
  "$stage/$test"
done
bash macos/AirPlayHelper/build.sh --test
bash windows/AirPlayHelper/build.sh mac-test "$stage"
python3 -B windows/AirPlayHelper/test_adapter.py "$stage/quickscreen-airplay.exe"
(cd macos && QS_TEST_AIRPLAY=1 swift test)
(cd android-tv && ./gradlew :tv-core:test :tv-web:test :app:testDebugUnitTest)
(cd windows && QS_TEST_4K=1 QS_TEST_VP9=1 QS_TEST_MPV=/Applications/IINA.app/Contents/Frameworks/libmpv.2.dylib \
  DYLD_LIBRARY_PATH=/Applications/IINA.app/Contents/Frameworks go test -race -count=1 -v ./internal/player)
```
