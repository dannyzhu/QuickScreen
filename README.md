<p align="center">
  <img src="android-tv/app/src/main/res/mipmap-xxxhdpi/ic_launcher.png" width="88" alt="QuickScreen">
</p>

# QuickScreen · 会议室 Android TV / Mac / Win 无线投屏

**会前展示企业欢迎页，开会时画面和声音一起投到大屏，投屏结束后自动回到欢迎页。**

在会议室的 Android TV 上打开 QuickScreen，就能用 **Windows 或 Mac** 演示，来宾用 **iPhone 或 iPad** 无需安装 App 即可投屏。大屏如果连着电脑，也可以直接用 [Mac 或 Windows 接收投屏](#也可以把另一台电脑当作接收屏)。

**支持电脑声音直传**，培训视频和 PPT 旁白都能从电视播放。也可以在 **爱奇艺、优酷、腾讯视频** 等手机 App 中直接投送支持投屏的视频。

[下载最新版](https://github.com/dannyzhu/QuickScreen/releases/latest) · [支持的设备](#支持哪些设备) · [让 AI 安装电视端](#让-ai-帮你安装) · [配置企业欢迎页](#配置企业欢迎页) · [开始投屏](#开始投屏) · [声音直传](#把电脑声音直传到电视) · [视频投屏](#从爱奇艺优酷腾讯视频投屏)

<a href="docs/screenshots/01-sony-tv-standby.png"><img src="docs/screenshots/01-sony-tv-standby.png" width="100%" alt="Sony TV 的湖景壁纸上显示时间、设备名、电脑快连码和投屏指引，左下角是配置二维码"></a>

**会议室欢迎页**　把图中的「SONY TV」换成会议室名称，来宾就能在投屏列表里找到同名设备。还可以加上企业 Logo、欢迎语和轮播海报。

<sub>点击截图可查看大图。连接或配置时，请使用自己屏幕上的快连码、地址和二维码。</sub>

## 在会议室里怎么用

| 使用场景 | 你可以这样做 |
| --- | --- |
| **迎接来宾** | 手机扫码上传企业 Logo 和海报，填好欢迎语，把电视命名为「三楼 · 海棠会议室」。来宾在投屏列表里选同名设备即可。 |
| **Windows / Mac 演示** | 镜像整个桌面、只分享一个应用窗口，或把电视当作无线副屏。电视全屏放 PPT，演讲者在电脑上看备注。 |
| **声音直传到电视** | 播放培训视频、产品宣传片或带旁白的 PPT 时，勾选「声音通过 QuickScreen 播放」。全场从电视听声音，无需另接音频线。 |
| **iPhone / iPad 临时投屏** | 来宾无需安装 App。打开「控制中心 → 屏幕镜像」，选会议室名称，就能展示手机上的照片、文档或操作过程。 |
| **爱奇艺、优酷、腾讯视频投屏** | 在手机视频 App 内点「TV / 投屏」，选择会议室电视。支持 DLNA 或 AirPlay 的视频可由电视直接播放，手机用来控制进度。 |

电脑、手机和电视接入同一个能互相访问的局域网即可，Wi-Fi 和网线可以混用。QuickScreen 无需注册，没有广告和水印。会议演示可以在无外网的内网使用，播放在线视频时电视需要能访问视频源。

## 在电视上操作

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/screenshots/02-sony-tv-config.png"><img src="docs/screenshots/02-sony-tv-config.png" width="100%" alt="Sony TV 运维面板选中「显示配置二维码（60 秒）」，下方可设置开机自启动和防休眠"></a><br>
      <strong>用遥控器打开运维面板</strong><br>
      待机时按 <strong>OK</strong> 或菜单键，选择「显示配置二维码」。用手机扫码，就能在浏览器里改欢迎页。
    </td>
    <td width="50%" valign="top">
      <a href="docs/screenshots/03-sony-tv-Mac-Display-Show-Debug.png"><img src="docs/screenshots/03-sony-tv-Mac-Display-Show-Debug.png" width="100%" alt="Sony TV 作为 Mac 扩展副屏，左上角显示视频帧率、解码方式和音频传输状态，右侧可关闭调试浮层"></a><br>
      <strong>Mac 扩展副屏与投屏诊断</strong><br>
      投屏卡顿或没有声音时，打开「性能与参数调试浮层」，查看帧率、网络和音频通道。演示时可随时关闭。
    </td>
  </tr>
</table>

### 用遥控器控制视频

下图是 iPhone 通过 AirPlay 直投 YouTube 的播放菜单。播放时按 **↑** 打开菜单，用 **← / →** 切换选项卡，按 **OK** 确认。按 **↓** 可打开字幕菜单。

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/screenshots/04-sony-tv-youtube-airplay-01.png"><img src="docs/screenshots/04-sony-tv-youtube-airplay-01.png" width="100%" alt="YouTube 通过 AirPlay 直投，清晰度菜单可选自动或片源提供的 240p 至 1440p 档位"></a><br>
      <strong>选择视频清晰度</strong><br>
      默认随带宽自动调整，也可以手动选择清晰度。可选档位取决于片源和电视的解码能力。
    </td>
    <td width="50%" valign="top">
      <a href="docs/screenshots/05-sony-tv-youtube-airplay-02.png"><img src="docs/screenshots/05-sony-tv-youtube-airplay-02.png" width="100%" alt="视频播放速度菜单提供 1 倍、1.25 倍、1.5 倍、1.75 倍和 2 倍"></a><br>
      <strong>调整播放速度</strong><br>
      可选 1、1.25、1.5、1.75 和 2 倍速。回顾培训录像时可以加快播放，讲到重点再切回正常速度。
    </td>
  </tr>
</table>

## 支持哪些设备

在 [GitHub Releases](https://github.com/dannyzhu/QuickScreen/releases/latest) 展开 **Assets**，按下表选文件。文件名中的 `*` 代表版本号。同一次发布中，各平台的版本号可能不同。

| 设备 | 系统要求 | 能做什么 | 下载文件 |
| --- | --- | --- | --- |
| Android TV、Google TV、电视盒子、安卓投影仪 | Android 7.0 及以上，ARM 32/64 位，可安装 APK | 接收投屏、待机展示 | `QuickScreen-TV-*-release.apk` |
| Amazon Fire TV / Fire TV Stick | 基于 Android 的 Fire OS 6 及以上，可安装 APK | 接收投屏、待机展示 | 同上 |
| Mac | macOS 14.2 及以上，Apple 芯片或 Intel | 发送和接收 | `QuickScreen-macOS-*.dmg` |
| Windows 电脑 | 64 位 Windows 10 版本 2004 及以上或 Windows 11 | 发送和接收 | Intel / AMD 选 `x64`，Windows on ARM 选 `arm64` |
| iPhone / iPad | iOS / iPadOS 14 及以上 | 通过 AirPlay 发送 | 免安装 |
| 安卓手机 / 平板 | 视频 App 支持 DLNA 投屏 | 将兼容视频投到电视 | 使用已有视频 App |

电视不能安装安卓 APK？可以在接入电视的安卓盒子上安装，或用 HDMI 连接一台开启接收的电脑。当前正式版不支持 Chromecast 接收，也没有安卓手机整屏镜像客户端。

## 安装到 Android TV 或 Fire TV

手边有电脑、电视支持网络调试，可以让 AI 帮你下载、安装和检查。电视能读 U 盘，也可以直接[手动安装](#用-u-盘手动安装)。两种方式都不需要 root 或更换电视桌面。

### 让 AI 帮你安装

1. 电脑和电视连到同一局域网。在电视「设置 → 网络」中找到 IP 地址。
2. 在能运行本机命令的电脑端 AI 助手（如 Codex 或 Claude Code）里粘贴下面这段话，填上电视 IP。
3. 留着遥控器，按助手提示打开调试、确认授权或输入配对码。装好后，电视会打开 QuickScreen，显示设备名和快连码。

```text
请在这台电脑上实际操作，帮我把 QuickScreen 最新正式版安装到电视，装好后打开并验证。
电视 IP 是 <填入电视的 IP>，型号是 <知道就填>。

先读本地仓库里的 docs/install-tv-agent.md，或通过已登录的 GitHub 读取
https://github.com/dannyzhu/QuickScreen/blob/main/docs/install-tv-agent.md
若没有访问权限，请让我提供说明、APK 和校验清单。
按说明检查连接、核对正式 APK 和 SHA-256，只操作这台电视。
需要我用遥控器授权或配对时请提醒我。已有旧版请保留数据，正在投屏时先等我确认。
不要卸载、清空数据、降级或改系统桌面。最后告诉我安装版本、是否已打开，以及怎么开始投屏。
```

如果助手无法访问 GitHub，请把[安装说明](docs/install-tv-agent.md)、正式 APK 和同一版的 `SHA256SUMS.txt` 一起发给它。无需提供 GitHub 密码或访问令牌。

<details>
<summary>电视上怎么打开调试？</summary>

| 电视上看到的选项 | 用遥控器怎么做 |
| --- | --- |
| Android TV / Google TV | 进入「设置 → 系统（或设备偏好设置）→ 关于」，连续按 7 次「Android TV 操作系统版本号 / 内部版本号」，返回后打开「开发者选项」。具体名称因机型而异。 |
| 「无线调试」里有「使用配对码配对设备」 | 打开配对页面，在电脑终端按提示输入临时配对码。配对后返回无线调试主页，查看连接地址。两处端口通常不同。 |
| 「网络调试」或「ADB 调试」 | 开启后，在电视上确认来自自己电脑的授权请求。只有 USB 调试开关的机型不一定支持网络安装。 |
| Fire TV | 进入「设置 → 我的 Fire TV → 开发者选项 → ADB 调试」。若看不到开发者选项，在「关于」中选中设备名称，连按 7 次确认键后返回。 |

只在可信网络中开启调试，安装后可以关闭，日常投屏不需要 ADB。详见 [Android 无线调试说明](https://developer.android.com/tools/adb#wireless) 和 [Fire TV 连接说明](https://developer.amazon.com/docs/fire-tv/connecting-adb-to-device)。

</details>

### 用 U 盘手动安装

1. 从[正式发布页](https://github.com/dannyzhu/QuickScreen/releases/latest)下载 `QuickScreen-TV-*-release.apk`，原样复制到 U 盘。
2. 把 U 盘插到电视或盒子上，用文件管理器选中 APK，按提示安装。如果系统询问安装权限，只为正在使用的文件管理器授权，装完可关闭。
3. 从应用列表打开 **QuickScreen**。看到欢迎页后，可以先[设置会议室名称和企业 Logo](#配置企业欢迎页)，也可以直接[开始投屏](#开始投屏)。

**更新已有版本**　在电视待机页扫码，用浏览器进入「系统运维 → 版本与局域网升级 → 本地上传新版 .apk 局域网升级」，再按电视提示确认。调试版和正式版可能签名不同，遇到冲突请先备份配置和原始素材，避免直接卸载丢失数据。

## 配置企业欢迎页

用同一局域网内的手机扫描电视上的配置二维码，在浏览器里就能修改欢迎页。看不到二维码时，在电视待机页按遥控器 **OK** 或菜单键，选择「显示配置二维码（60 秒）」。

1. **给会议室起名。** 在「品牌展示」里填写「当前房间名称」，例如「三楼 · 海棠会议室」。将「高级广播设置」里的「自定义投屏发现名」留空，电脑和 iPhone 的投屏列表就会跟随房间名。多间会议室建议分别命名。
2. **放上企业标识。** 填写「公司 / 组织名称」，上传 Logo，在「底部欢迎语 / 投屏短句」填入「欢迎合作伙伴莅临交流」。可调整字号、对齐方式、信息卡片宽度和透明度，按需显示时间、日期、访客 Wi-Fi 提示和电脑快连码。
3. **选择欢迎页样式。** 打开「布局图库」。访客较多时选「会议室投屏指引」，展示企业海报时选「全屏沉浸壁纸」或「经典左右分栏」。可上传多张图片轮播，也支持 [4K 和 HDR 壁纸](docs/advanced.md#android-tv-待机画质)。
4. **设定谁能接管。** 在「投屏安全」中设置管理密码。多人轮流汇报可允许下一位接管，重要演示可选先到先得。启用 4 位投屏 PIN 后，电视会拒绝不支持 PIN 的 DLNA 直投。

**多间会议室批量配置**　先配好一台电视，再进入「系统运维 → 多房间一键配置克隆」导出配置。在其他电视上导入时勾选「导入时保留本机原房间名」，即可共用 Logo、壁纸和排版，同时保留各自的会议室名称。

<table>
  <tr>
    <td width="50%" valign="top">
      <a href="docs/screenshots/06-android-tv-web-admin-01.jpg"><img src="docs/screenshots/06-android-tv-web-admin-01.jpg" width="100%" alt="网页管理的品牌展示页，可修改房间名称、调整字号、上传企业 Logo 和填写组织名称"></a><br>
      <strong>品牌展示</strong><br>
      把房间名称、企业 Logo 和欢迎语放到大屏上。拖动滑块可调整字号和 Logo 大小。
    </td>
    <td width="50%" valign="top">
      <a href="docs/screenshots/07-android-tv-web-admin-02.jpg"><img src="docs/screenshots/07-android-tv-web-admin-02.jpg" width="100%" alt="网页管理的布局图库已选全屏沉浸壁纸和深色毛玻璃，可设置轮播间隔、4K 和 HDR"></a><br>
      <strong>布局图库</strong><br>
      选择欢迎页模板和信息卡片样式，添加壁纸并设置轮播间隔。图中使用「全屏沉浸壁纸」和「深色毛玻璃」。
    </td>
  </tr>
</table>

## 安装到电脑

- **Mac**　打开 DMG，把 QuickScreen 拖到「应用程序」中再启动。首次发送时，按提示在「系统设置 → 隐私与安全性」允许录屏与系统录音。若系统询问本地网络权限，请允许以便发现设备。
- **Windows**　从[发布页](https://github.com/dannyzhu/QuickScreen/releases/latest)下载对应架构的 `Setup.exe` 安装，或把 `Portable.zip` **完整解压**后运行 `QuickScreen.exe`。保留同目录的组件和 DLL。可在「设置 → 系统 → 系统信息」查看系统类型。当前 Windows 安装包未做发布者签名，请核对下载来源和 SHA-256。

如果只用 iPhone、iPad 或支持 DLNA 的手机视频 App 投到电视，装好电视端就可以了，手机和电脑都无需安装 QuickScreen。

## 检查和安装更新

带有更新入口的正式版默认在空闲时每天检查一次。发现新版时会提醒，自动下载和安装需要自行开启。

- **Mac / Windows**　点主窗口的「软件更新」。可以手动检查、下载并重启安装，也可以开启「空闲时下载，退出 QuickScreen 时自动安装」。关闭窗口或收起到托盘不会触发安装。
- **Android TV / Fire TV**　在电视设置里选择「检查更新」。可以开启空闲时自动下载，安装时用遥控器确认。没有外网时仍可通过手机扫码上传 APK。

如果现有版本没有更新入口，或管理员尚未配置更新源，请先从发布页手动安装。部署说明见[软件更新与发布](docs/software-updates.md)。

## 开始投屏

### 从 Windows 或 Mac 演示

1. 在目标电视上打开 QuickScreen，或在另一台电脑上开启接收。
2. 发送电脑打开「发送」，在左侧选目标设备。找不到时点「快连码 / IP」，输入接收画面上的 6 位快连码或 IP 地址。
3. 选择「镜像屏幕」「作为扩展副屏」或「共享应用窗口」。需要大屏出声时，勾选「声音通过 QuickScreen 播放」，否则声音留在本机。
4. 点击底部蓝色按钮开始。如接收端要求验证，输入大屏显示的投屏验证码。用完后在发送端停止投屏。

<p align="center">
  <a href="docs/screenshots/08-mac-send-config.jpg"><img src="docs/screenshots/08-mac-send-config.jpg" width="660" alt="Mac 发送页选中 SONY TV，使用 4K HiDPI 扩展副屏和 150% 缩放，音频路由尚未勾选"></a>
</p>

**Mac 发送示例**　图中选择了「作为扩展副屏」，用 4K HiDPI 输出画面，桌面缩放为 150%。要让电视同时播放声音，请在下方「音频路由」里勾选[「声音通过 QuickScreen 播放」](#把电脑声音直传到电视)。

**副屏上只有壁纸？** 如果看到的是电脑桌面背景，副屏已经连上了。把窗口拖过主屏边缘试试。如果方向相反，在电脑的显示器设置里调整两个屏幕的相对位置。

- Mac 扩展副屏免装驱动。文字太小时可以选 HiDPI 缩放。自动匹配按接收端目标显示器的比例输出，最高 3840 × 2160。
- Windows 仅扩展副屏可能需要「安装或修复虚拟副屏驱动」。镜像、共享窗口和接收均可免驱使用。

### 把电脑声音直传到电视

播放产品演示、培训录像或带声音的幻灯片时，在 Windows 或 Mac 的「发送 → 音频路由」中勾选 **「声音通过 QuickScreen 播放」**。这样，坐在会议室后排的人也能通过电视扬声器或电视连接的音响听到讲解。

- **让电视出声**　镜像或扩展副屏时，电脑会把系统声音传给电视。默认静音本机扬声器，停止投屏后恢复。需要两边都出声时，可启用「电脑与电视同时发声」。
- **只分享一个应用的声音**　选「共享应用窗口」并开启声音。其他应用的提示音留在电脑上。同一应用的其他窗口也可能发声，例如浏览器里另一个标签页的视频。
- **只展示画面**　取消勾选，声音留在电脑上，适合只展示文档的会议。

新版 QuickScreen 优先用独立通道传输声音，减少画面卡顿对声音的影响。开会前可以先播放一小段带旁白的视频，确认电视音量合适、本机没有重复出声。

### 从 iPhone 或 iPad 发送

先打开电视上的 QuickScreen，或在接收电脑上开启「允许接收投屏」。手机连到同一局域网后，按要展示的内容选择入口。

- **照片、文档、操作演示**　打开「控制中心 → 屏幕镜像」，选择接收端名称。结束时回到这里点「停止镜像」。
- **YouTube 等在线视频**　在视频 App 里点投屏图标，选择「AirPlay 和蓝牙设备」，再选接收端。不同 App 的入口可能不同。视频直投时可用手机控制播放，支持的清晰度、字幕和倍速取决于片源、应用和接收设备。
- **音乐**　在播放控制里点 AirPlay 图标，选择接收端播放声音。

### 从爱奇艺、优酷、腾讯视频投屏

1. 在电视上打开 QuickScreen，让手机和电视连到同一局域网。
2. 在手机上的 **爱奇艺、优酷、腾讯视频** 等 App 里播放视频，点播放器上的 **TV** 或 **投屏** 图标。
3. 在设备列表里选择欢迎页上的会议室名称。电视开始播放画面和声音后，可用手机暂停、拖动进度或结束投屏。直投只播放选中的视频，手机上的聊天和通知不会显示到大屏上。

QuickScreen 通过 DLNA 或 AirPlay 接收视频。可投内容和清晰度取决于 App 版本、片源授权及电视解码能力。部分版权视频仅允许投到指定设备，只有 Google Cast 入口的应用也无法通过这条路径连接。

### 在大屏上控制播放

| 接收设备 | 操作 |
| --- | --- |
| 电视遥控器 | 视频直投时，按 **OK** 暂停或继续，按 **← / →** 快退或快进 10 秒。按 **↑** 打开清晰度和倍速菜单，按 **↓** 打开字幕菜单。方向键选择，**OK** 确认，返回键收起。 |
| Mac / Windows | 在播放画面上点右键，选择速度、视频轨道或字幕。双击窗口或画中画进入全屏，再双击回到窗口。 |

**字幕底部间距** 默认为 3 dp，可在 0–100 dp 之间每次调整 1 dp，设置会保存在接收设备上。电视按 **↓** 打开字幕菜单，选中「底部间距」，按 **← / →** 调整，按 **OK** 恢复默认。Mac 和 Windows 在播放画面上点右键，进入「字幕 → 底部间距」调整。

镜像时，画面和字幕由发送设备控制。片源已把字幕压进画面时，接收端无法单独关闭或移动字幕。

## 也可以把另一台电脑当作接收屏

两台电脑都安装 QuickScreen，Windows 和 Mac 可以互投。接收电脑打开「接收 → 允许接收投屏」，确认需要的服务显示「可用」。发送电脑在「发送」页选择它，就能像连接电视一样开始演示。

接收服务每次启动默认关闭，请只在可信网络开启。开启后可以静默等待，也可以勾选「显示待机画面」，在「接收 → 在浏览器中打开设置」里配置欢迎页。支持指定显示器、窗口、全屏、画中画和始终置顶。

<table>
  <tr>
    <td width="59%" valign="top">
      <a href="docs/screenshots/09-mac-receiver-screen.jpg"><img src="docs/screenshots/09-mac-receiver-screen.jpg" width="100%" alt="Mac 接收窗口展示待机壁纸、设备名和快连码，左上角开启了可选的调试信息"></a><br>
      <strong>Mac 接收待机画面</strong><br>
      开启「显示待机画面」后，来宾可以按屏幕上的设备名或快连码连接。左上角的调试信息可以关闭。
    </td>
    <td width="41%" valign="top">
      <a href="docs/screenshots/10-mac-receiver-config.jpg"><img src="docs/screenshots/10-mac-receiver-config.jpg" width="100%" alt="Mac 接收设置已开启允许接收投屏，Direct、AirPlay 和 DLNA 均可用，可选择窗口、全屏或画中画"></a><br>
      <strong>Mac 接收设置</strong><br>
      选择接收画面所在的显示器，再选择窗口、全屏或画中画。演示时需要同时查看其他内容，可以勾选「始终置顶」。
    </td>
  </tr>
</table>

## 常见问题

| 遇到的情况 | 先试这一步 |
| --- | --- |
| 列表里没有电视 | 确认接收端正在运行，设备间能互访。访客 Wi-Fi 可能隔离设备。电脑可试快连码或 IP，Windows 便携版请检查专用网络的防火墙权限。 |
| 选中了电视，画面却没切过来 | 在 QuickScreen 待机页按 **OK**，选择「开启悬浮窗权限」，按系统提示允许「显示在其他应用上层」。部分电视还会限制后台启动，可先打开 QuickScreen 再投屏。 |
| 投屏时按了电视的 Home 键 | 返回桌面或切到其他应用会断开本次投屏。重新打开 QuickScreen 会回到待机页，需要从发送端重新投屏。 |
| Mac 已开启录屏，仍提示缺少权限 | 按 **⌘Q** 完全退出 QuickScreen。若曾安装旧调试版，在「系统设置 → 隐私与安全性 → 录屏与系统录音」中移除旧条目，用 **＋** 重新添加「应用程序」中的 QuickScreen，允许录屏与录音后重新打开。详见 [Apple 权限说明](https://support.apple.com/zh-cn/guide/mac-help/mchld6aa7d23/mac)。 |
| iPhone 找不到接收电脑 | 在电脑「接收」页检查 AirPlay 是否可用。电脑开启投屏 PIN 后只接受 QuickScreen Direct，AirPlay 和 DLNA 会暂停。 |
| 电视有画面没声音 | 在发送电脑勾选「声音通过 QuickScreen 播放」，检查接收端音量和静音状态。Mac 还需检查录音权限。 |
| 视频 App 能看到电视但播不了 | 先看电视是否启用了投屏 PIN。再试一段允许投屏的公开视频，确认电视能访问视频源。若仅个别影片失败，请查看 App 的版权或设备限制提示。 |
| 4K 卡顿或字太小 | 卡顿先试 1080p 或「流畅」。文字太小可调桌面缩放。在线视频能否升到 4K 还受片源、带宽和硬件解码能力限制。 |
| 不想让电脑继续接收 | 关闭「允许接收投屏」。只关闭待机窗口，接收服务仍可能在后台等待。 |

## 更多资料

[电视 Agent 安装说明](docs/install-tv-agent.md) · [进阶使用与构建](docs/advanced.md) · [性能诊断](docs/performance-diagnostics.md) · [开发文档](docs/README.md)

独立自研核心与桌面源码可选 MIT 或 Apache-2.0。Android TV 自研代码采用 GPL-3.0-or-later。Android 组合程序与桌面版内置的 AirPlay 接收组件按 GPLv3 分发。第三方组件保留各自许可。详见[许可范围](LICENSE)、[组件及源码获取说明](THIRD_PARTY_NOTICES.md)与[离线许可全文](licenses/OpenSource.txt)。

在 Mac 应用菜单点「开源许可」，在 Windows 的「软件更新」页点「关于与开源许可」，或在电视设置抽屉选择「关于 QuickScreen · 开源许可」，都可以离线查看。
