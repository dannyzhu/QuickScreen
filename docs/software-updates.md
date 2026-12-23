# QuickScreen 软件更新

## 用户怎样更新

带有「软件更新」入口的正式版默认每天在空闲时检查一次，网络故障或校验失败后约一小时重试。可以关闭自动检查，也可以随时手动检查。投屏不依赖更新服务，检查失败不会影响会议。

- **Mac** 在主窗口点「软件更新」，或在 QuickScreen 应用菜单点「检查更新…」。下载完成后可点「安装并重新启动」。请把应用放在有写入权限的「应用程序」目录中。
- **Windows** 在主窗口点「软件更新」。程序按当前运行版本选择 x64 或 ARM64，安装版使用 Setup，便携版使用 ZIP 并在原目录替换程序文件。安装版可能需要管理员确认。公司策略禁用 PowerShell 时，请手动安装。
- **Android TV / Fire TV** 在电视设置抽屉选「检查更新」。有更新时选择「下载并安装」，按电视提示确认。若提示安装权限，请为 QuickScreen 允许安装应用，返回后再点一次安装。电视也可以在空闲时自动下载，安装仍由现场人员确认。手机扫码进入网页的「系统运维」可以检查更新或上传本地 APK。

电脑的自动安装、电视的自动下载默认关闭。电脑开启后在空闲时下载，用户退出 QuickScreen 时安装。仅关闭窗口或收起到托盘不会触发安装。安装期间请保持供电。

## 发布前准备

旧版没有这一套更新程序。第一次部署须手动安装带更新入口的新版本。仅在旧发布页添加清单无法给旧版增加自动更新功能。

三个客户端使用同一个固定 HTTPS 地址。当前预设为 `https://github.com/dannyzhu/QuickScreen/releases/latest/download/updates.json`。客户端没有私有 GitHub 仓库的访问凭据。用内网静态网站时，在构建三个客户端之前执行下列命令，域名替换为设备实际可以访问的域名。

```sh
python3 scripts/update_feed.py --configure https://updates.example.org/quickscreen/updates.json
```

安装 Python 3.11 或更高版本和 `cryptography`。更新清单使用独立的 P-256 密钥签名。发布机上的私钥位于 `~/.config/quickscreen/update-signing.pem`，文件权限为 0600。请单独加密备份，避免进入仓库、发布目录和客户端。公钥已固定在三个客户端中。日常发布沿用同一把密钥，重新生成的密钥无法给已安装客户端发布更新。独立维护的分支可在首次构建前用 `--init` 生成自己的密钥，并将输出的公钥配置到三端。

## 许可与源码检查

在 macOS 发布机上使用 Python 3.11+、7-Zip（7zz 或 7z）和系统 hdiutil。依赖变更后先更新本机 Gradle、Cargo 和 Go 缓存，再重新收集。核对新增、删除或发生变化的许可，确认能重新构建对应依赖后再提交。工具只检查列出的文件和打包结构，无法判断所有授权、专利和商标问题。

```sh
export QS_RELEASE_VERSION="$(cat VERSION)"
(cd android-tv && ./gradlew :app:releaseLicenseInventory)
python3 scripts/collect-licenses.py
python3 scripts/verify-licenses.py
python3 scripts/bundle-sources.py dist/upstream-cache dist/release
```

补充源码分为 android、desktop、media 三个归档。来源和校验值在 [upstream.txt](../compliance/upstream.txt)。发布前同步核对各版本，确保源码标签包含对应脚本、依赖清单和修改记录。每个二进制版本都应有可下载的源码与许可，旧版本的文件应继续保留。

## 生成和发布清单

1. 准备干净的发布目录，每个目标只保留一份正式包。需要一份已签名和公证的 macOS DMG、一份正式签名的电视 APK，以及 Windows x64、ARM64 各一份 Setup EXE 和 Portable ZIP。仅当包内声明与当前清单完全一致时才可沿用上一版正式包。
2. 核对安装包来源、签名和文件名中的版本号。按各包独立版本生成清单。以下示例中，`--base` 是**这一批安装包的固定下载目录**，应保留版本路径，不能指向会变动的 latest。
3. 先上传六个安装包，确认可以访问后，再将 `updates.json` 发布到客户端配置的固定地址。使用 GitHub Releases 时可先准备含安装包、校验和、许可、补充源码和更新清单的草稿，再将正式发布设为 Latest。发布前须确认二进制分发权限并附带所需许可。
4. 用未登录 GitHub 的设备检查下载。分别试一次无更新、存在新版本和正在投屏，确认电脑退出更新和电视安装确认。出现故障时撤下错误清单并发布更高版本的修复包。客户端拒绝降级。

```sh
python3 scripts/update_feed.py --assets dist/release \
  --base https://updates.example.org/quickscreen/v1.2.0
```

程序先验证清单签名，再按平台选择安装包，检查包大小和 SHA-256。Mac 还会核对开发团队、应用标识和版本，电视还会核对包名、版本和签名。Windows 的清单签名不能代替 Authenticode 发布者签名。

## 本地验证

将 `QS_TEST_UPDATE_DIRECTORY` 指向含六个正式包和签名清单的绝对路径。Mac 测试只在临时目录中挂载 DMG 和替换应用。Windows 便携版脚本用临时文件模拟失败回滚。

```sh
export QS_TEST_UPDATE_DIRECTORY="$PWD/dist/release"
python3 -m unittest discover -s scripts -p 'test_update_feed.py'
(cd macos && swift test --filter SoftwareUpdateTests)
(cd windows && go test -count=1 ./internal/update)
pwsh -NoProfile -File scripts/test-update-portable.ps1
(cd android-tv && ./gradlew :tv-web:test --tests '*SignedUpdateTest' --rerun-tasks)
```
