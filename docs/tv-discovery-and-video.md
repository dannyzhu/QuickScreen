# Android TV 发现恢复与视频直投

## 为什么网页能访问，投屏列表里却没有电视

QuickScreen Direct、AirPlay 和 RAOP 分别通过 `_quickscreen._tcp`、`_airplay._tcp`、`_raop._tcp` 发布。三项都消失时，先区分服务是否仍在监听，以及广播能否传到另一台设备。Android NSD 返回注册成功只说明本机接受了注册。

### 自动选择广播方式

从 v1.0.88 起，两种广播方式共用 QuickScreen Direct、AirPlay 和 RAOP 的配置，不需要维护电视型号表。首次发布、切换网络或从深度休眠恢复时，应用重新判断当前接口。

| 当前条件 | 首选方式 |
| --- | --- |
| Wi-Fi 接口已启用，有局域网 IPv4 地址并支持组播 | 应用内 JmDNS（日志标记 LOCAL） |
| 有线网络、接口能力未知或未检测到组播能力 | Android NSD（日志标记 SYSTEM） |
| 系统没有 NSD 服务 | 尝试 JmDNS |
| 应用内首次注册失败且没有正在发布的服务 | 有 NSD 时立即回退到系统广播 |

应用内广播只附加同一网卡的链路本地 IPv6 地址，在 IPv4 单栈网络上仅发布 IPv4。若最近没有观察到其他设备的组播记录，应用尝试每四秒补发完整服务记录。Android 10 及以上设备使用应用内广播且电视界面在前台时，Wi-Fi 网络可申请低延迟锁。切到后台或有线网络时释放该锁。

### 电视端恢复方案

1. 前台服务约每 5 秒检查局域网接口、IPv4 地址和 Android 网络句柄。检查中断超过 30 秒按唤醒处理，网络稳定至少 5 秒后在空闲时重新发布。
2. 空闲时约每 20 秒从临时 UDP 端口发起 mDNS 查询，核对本机 5353 端口的有效回应。先看 PTR 是否指向本机注册名，再检查 SRV 端口、TXT 和目标主机的 IPv4 地址。支持分包。只对当前网络和广播方式下曾经成功的检查判定后续失联，避免系统抑制本机查询或只回送部分记录时误报。注册失败单独计入。
3. 同一服务连续三次异常，先重新注册该服务。若修复后该服务仍连续异常，并有备选方式，切换整组广播。每个稳定网络的切换冷却时间为 15 分钟。投屏、PIN 验证和重连宽限期间暂停修复，清空连续异常计数。
4. 修复按 1、2、4、8、15 分钟退避。Wi-Fi 下的系统广播还会在空闲时约每 15 分钟续发一次。恢复不切换电视 Wi-Fi，也不重启投屏引擎。
5. 调试日志中的 registered、local、resolved 和 failed 分别表示已注册、收到本机回应、可完整解析和判定异常的服务类别。电视无法从本机确认路由器是否将报文转发给手机，企业网络的客户端隔离、组播过滤等问题仍需从其他设备验收。

### 从另一台电脑验收

在同一局域网运行下面的命令，替换电视 IP。默认要求组播查询的单播回复，第二项使用标准 5353 组播回复。输出只显示 IP 和各服务状态，不记录实例名和 TXT。检查针对应答设备上的服务类型，若系统还内置 AirPlay，应结合 QuickScreen 的身份测试核对。

```sh
python3 scripts/check-tv-mdns.py <电视IP>
python3 scripts/check-tv-mdns.py --multicast --resolve --rounds 3 <电视IP>
python3 scripts/test-airplay-discovery.py <电视IP> <实际AirPlay端口>
```

前两项任一目标缺少服务会返回非零。每种模式单独测，个别设备可能只响应其中一种。第三项验证 AirPlay 并发握手及身份一致性，只在电视空闲且已确认端口时执行。自动化回归在 android-tv 目录运行 `./gradlew :app:testDebugUnitTest --tests '*Discovery*' --tests '*VideoLadder*'`。

## 直投选轨与调试信息

AirPlay 视频直投使用来源交给接收端的媒体地址。第三方应用中可见的最高画质不保证出现在接收端清单。原生 HLS 代理不再按固定编码白名单预删视频轨道。Media3 根据解码支持、物理屏幕尺寸和最高 3840×2160 的限制选择。分辨率相同时偏好 H.265，保留播放器动态选择码率的能力。异常重试时偏好 H.264，最高 1080p，软件解码回退最高 720p 30 fps。这套策略用于电视上的媒体直投，与桌面发送端的软件编码档位无关。

调试栏「传入流」显示正在播放的格式。「源→可用」按编码列出播放器看到的最高分辨率，若受到限制则显示可用上限。例如 `H.265 2160p→1080p` 表示有 2160p 轨道，当前最多可用 1080p。`→无` 表示未找到在所列限制内可用的该编码轨道。未给出尺寸时标为未知。若只见 `H.264 1080p`，只能确认播放器识别到这一档上限，无法从中推断视频平台保存的所有版本。

参考 [Media3 选轨说明](https://developer.android.com/media/media3/exoplayer/track-selection)、[Android MulticastLock](https://developer.android.com/reference/android/net/wifi/WifiManager.MulticastLock) 和 [YouTube 画质说明](https://support.google.com/youtube/answer/91449?hl=zh-Hans)。
