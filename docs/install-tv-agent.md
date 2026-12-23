# 用电脑上的 AI 助手安装 QuickScreen TV

[返回使用指南](../README.md) · [正式发布页](https://github.com/dannyzhu/QuickScreen/releases/latest)

这份说明给能在用户电脑上执行命令的 Agent，也可用于手动 ADB 安装。适用于 Android TV、Google TV 和基于 Android 的 Fire TV。用户只需提供目标电视的局域网 IP，在电视上完成授权，并在需要时自行输入配对码。

**操作范围**　只操作用户指定的一台电视。先核对设备，再安装。不要扫描整个网段、修改默认桌面、停用系统应用、开启常驻调试端口或重置授权。不要卸载、清空数据、强行降级或中断正在使用的设备。不要收集密码、令牌、配对码或屏幕内容。

下文命令中的 `192.168.1.20`、端口和版本均为示例。执行时换成实际值，所有设备命令都应指定 `adb -s` 和已核对的设备序列号。若有多台设备，不能凭列表顺序猜测。

## 1. 准备工具和安装包

1. 运行 `adb version`。若找不到，先检查本机 Android SDK 的 `platform-tools`。缺少时，从 [Google 官方 Platform-Tools](https://developer.android.com/tools/releases/platform-tools) 获取匹配电脑系统的压缩包并解压，使用其中的 adb。无需安装 Android Studio。若需接受许可，请用户自行确认。
2. 优先使用用户提供的正式 APK 和同版 `SHA256SUMS.txt`。若需要下载且电脑上的 GitHub CLI 已有仓库访问权限，在新的空目录执行下列命令。先查询最新正式发布，再用查到的标签下载，避免两次请求间发生版本切换。

```sh
gh release view --repo dannyzhu/QuickScreen --json tagName,isDraft,isPrerelease,assets --jq '{tagName,isDraft,isPrerelease,files:[.assets[].name]}'
```

例如，返回标签为 `v1.1.85`，且 `isDraft` 和 `isPrerelease` 均为 false 时执行

```sh
gh release download v1.1.85 --repo dannyzhu/QuickScreen --pattern 'QuickScreen-TV-*-release.apk' --pattern 'SHA256SUMS.txt'
```

GitHub CLI 不可用时，可以从公开的 Releases 页面下载这两个文件。不要从第三方站点搜索同名 APK。若有多个 APK 且无法确定适用版本，请暂停并说明。

3. 核对校验清单中与 APK **文件名完全一致**的唯一一行。用以下任意一种方式计算并比较完整 SHA-256，缺少记录或不匹配就停止。以下用本次发布的 `QuickScreen-TV-1.1.85-release.apk` 举例，APK 版本可能与 GitHub 标签不同。

```sh
# macOS
shasum -a 256 QuickScreen-TV-1.1.85-release.apk
# Linux
sha256sum QuickScreen-TV-1.1.85-release.apk
```

```powershell
# Windows PowerShell
Get-FileHash -Algorithm SHA256 .\QuickScreen-TV-1.1.85-release.apk
```

如已有 Android SDK Build-Tools，再执行 `aapt dump badging` 和 `apksigner verify` 检查 APK。包名应为 `com.quickscreen.tv`，记下实际 versionName、versionCode 和支持的 ABI。签名校验失败或包名不符时停止。

## 2. 只连接指定的电视

先运行 `adb devices -l`。若该电视已连接且状态为 `device`，直接核对设备。否则让用户在电视上打开[调试选项](../README.md#让-ai-帮你安装)，按电视提供的方式选择下面一条路径。

### 电视显示「使用配对码配对设备」

让用户保持配对页面打开。使用页面上的配对地址，在用户可交互的终端运行

```sh
adb pair 192.168.1.20:37115
```

让用户在终端提示处输入临时配对码。如果 Agent 无交互终端，只请用户在本机终端完成这一步。配对成功后返回电视无线调试主页，读取**连接端口**。若未自动连接，执行

```sh
adb connect 192.168.1.20:39201
adb devices -l
```

配对端口和连接端口通常不同，重开无线调试后可能改变。已配对的电视可直接用当前连接地址重连。详见 [Android 无线调试](https://developer.android.com/tools/adb#wireless)。

### 电视提供网络 ADB 或 Fire TV 的 ADB 调试

按电视指定端口连接。支持传统 ADB 且未另行指定端口时，可尝试 5555。请用户核对并接受来自本机的调试授权。

```sh
adb connect 192.168.1.20:5555
adb devices -l
```

出现 `unauthorized` 时等待用户授权。显示 `offline` 或连接超时时，检查调试开关、IP、端口与网络隔离。无法建立授权连接时，改用 [U 盘安装](../README.md#用-u-盘手动安装)。参见 [Amazon 官方说明](https://developer.amazon.com/docs/fire-tv/connecting-adb-to-device)。

## 3. 确认机型、系统和安装状态

以下示例使用 `192.168.1.20:39201`。替换为 `adb devices -l` 中目标行的完整序列号。若自动连接显示的是服务名，先用该序列号查询网络接口，核对用户给出的 IP。

```sh
adb -s 192.168.1.20:39201 shell ip -o -4 addr show
adb -s 192.168.1.20:39201 shell getprop ro.product.model
adb -s 192.168.1.20:39201 shell getprop ro.build.version.sdk
adb -s 192.168.1.20:39201 shell getprop ro.product.cpu.abilist
adb -s 192.168.1.20:39201 shell pm path com.quickscreen.tv
```

当前正式 APK 要求 API 24 及以上，支持 `arm64-v8a` 或 `armeabi-v7a`。IP、机型不匹配或无法确认时停下核实。确认电视空闲且可打开应用后继续。

- **没有安装**　查询成功且无包路径，执行第 4 节的首次安装。查询失败时先排查连接和权限。
- **已有安装**　用下方命令检查已装版本，只保留 versionName 和 versionCode。相同版本跳过安装，较新版本保留。若无法确定新旧，先核实。升级前让用户打开 QuickScreen 回到待机页，确认没有人在投屏。
- **调试版或签名冲突**　先提示用户备份配置、原始壁纸等素材。出现 `INSTALL_FAILED_UPDATE_INCOMPATIBLE` 或 `INSTALL_FAILED_VERSION_DOWNGRADE` 时停止，保留原应用和数据。

```sh
adb -s 192.168.1.20:39201 shell "dumpsys package com.quickscreen.tv | grep -E 'versionName=|versionCode='"
```

## 4. 按安装状态选择一条路径

**首次安装**只运行

```sh
adb -s 192.168.1.20:39201 install QuickScreen-TV-1.1.85-release.apk
```

**已有旧版**且有本地仓库、Python 3、adb 和 aapt 时，优先在仓库根目录使用[电视更新工具](../scripts/install_tv.py)。将示例文件名换成 APK 的实际路径。

```sh
python3 scripts/install_tv.py --check QuickScreen-TV-1.1.85-release.apk 192.168.1.20
```

只有检查显示 ADB 可用、设备空闲且版本可升级，才运行

```sh
python3 scripts/install_tv.py QuickScreen-TV-1.1.85-release.apk 192.168.1.20
```

工具会核对电视身份和版本，更新后自动打开并验证。若状态改变、检查失败或工具拒绝更新，停止并说明原因，不要绕过检查。

**没有本地更新工具**时，如已确认目标、旧版本、待机状态和保留数据升级意图，可以执行

```sh
adb -s 192.168.1.20:39201 install -r QuickScreen-TV-1.1.85-release.apk
```

ADB 安装必须返回 `Success`。如电视弹出系统确认框，等用户确认。系统策略禁止安装时，不要关闭安全检查。

## 5. 验收后再报告

安装成功但应用尚未启动时，运行第一条命令。已由工具启动的设备直接核对版本和前台状态。

```sh
adb -s 192.168.1.20:39201 shell am start -W -n com.quickscreen.tv/.MainActivity
adb -s 192.168.1.20:39201 shell "dumpsys package com.quickscreen.tv | grep -E 'versionName=|versionCode='"
adb -s 192.168.1.20:39201 shell "dumpsys window | grep -E 'mCurrentFocus|mFocusedApp' | grep com.quickscreen.tv"
```

- 核对已安装的应用版本与 APK 一致。前台应包含 `com.quickscreen.tv`。若系统弹窗挡住或固件没有返回焦点信息，请用户确认电视上是否出现设备名和快连码。
- 可用浏览器或本机 HTTP 客户端直接访问目标电视的 `http://192.168.1.20:9980/api/v1/bootstrap`。只取 `app_version`、`app_in_foreground` 和 `cast_state`，不要输出完整响应。待机时后两项应为 `true` 和 `IDLE`。网页不可达时分别说明安装、启动和网络验证结果。
- 只断开本次由助手新建的 ADB 连接，例如 `adb disconnect 192.168.1.20:39201`。建议用户关闭临时开启的调试。不要断开其他设备。
- 报告机型、安装或跳过原因、实际版本、校验结果、是否已到待机页。未实际投屏时标明尚未验证播放。提示用户在电脑「发送」页选电视，或在 iPhone「控制中心 → 屏幕镜像」中选择设备名。
