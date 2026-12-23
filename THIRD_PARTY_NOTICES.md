# QuickScreen 发行包与源码

按安装包版本在 https://github.com/dannyzhu/QuickScreen/releases 下载同一发布的 Source code 和补充源码包 QuickScreen-Upstream。Git 标签为 v 加版本号。源码包含修改后的组件、构建与安装脚本。无需付费或提供账号。历史版本以各自发布页的对应关系为准。v1.1.85 恢复 Apache 2.0 和 GPLv3 完整正文，保留此前标签。旧文件存在删节，请同时核对许可原文。

## 组件范围

- 三端共用 https://github.com/FDH2/UxPlay 的接收代码，含 RPiPlay、Shairport 衍生代码及 playfair。组合接收程序按 GPLv3 分发。libplist 来自 https://github.com/libimobiledevice/libplist ，适用 LGPL 2.1 系列条款。llhttp 采用 MIT。修改后的 C 源码、原作者及逐文件许可在 android-tv/app/src/main/cpp/third_party 下。QuickScreen Contributors 在 2026-12-16 至 2026-12-22 期间做了平台移植、镜像与音频回调、HLS 清单请求与会话生命周期等调整。平台适配代码见 uxplay_jni.cpp、macos/AirPlayHelper 和 windows/AirPlayHelper。以对应标签的 git log 和文件声明为准。
- OpenSSL https://github.com/openssl/openssl 采用 Apache-2.0。2026-12-23 Android JNI 改用 OpenSSL 3.5.10 静态 libcrypto，桌面正式版辅助进程使用 3.6.3。Windows 辅助进程另用 https://ffmpeg.org 的 FFmpeg 9.1，配置见 scripts/prepare-win-airplay.sh。重新链接可替换相应库源码，在本机重建静态库和接收程序，再使用自己的签名安装。请按构建脚本同步调整替换源码的版本和摘要。
- Windows 播放器动态加载 libmpv-2.dll 和 Vulkan Loader。mpv 来自 https://github.com/zhongfly/mpv-winbuild/releases/tag/2026-12-21-af4a2cd749 的 LGPL 构建，mpv af4a2cd749、FFmpeg 065ec55e1d。对应源码和构建配方见补充源码包，其他依赖以该构建的清单为准。可使用相同 ABI 的修改版 DLL。具体下载地址、作者和条款见 player-licenses。虚拟显示器驱动 MttVDD 26.12.3 与 nefcon v1.21.1 采用 MIT，见 vdd/driver。
- Web 图片解码使用未修改的 libheif-js 1.23.7（LGPLv3），含 libheif 和 libde265。替换时从 https://github.com/catdad-experiments/libheif-js 重建独立模块并替换 libheif.mjs 后重新打包。Symphonia 0.6.1 的四个未修改 Rust 包按 MPL 2.0 提供，源码地址见下方许可文本和 android-tv/app/src/main/assets/licenses/Symphonia.txt。Opus 见 https://opus-codec.org/ 和 Opus.txt。
- Go、Rust 与 Android 依赖按构建清单合并列出，可能含仅在构建或其他架构上使用的项目。各项保留原作者权利。项目名称和第三方商标用于说明兼容性。
- 从 v1.1.85 起，alpine、coast、dunes 由 QuickScreen Contributors 使用数学曲线、噪声和渐变生成。运行 uv run scripts/generate-wallpapers.py 可重新生成三张 3840×2160 壁纸。用户自行上传的素材不在授权范围内。

## 构建与替换

检出与安装包一致的标签，在根目录执行下面的命令。各平台可分别构建。Android 需要 JDK 17、SDK 与 NDK，macOS 需要 Xcode 和 XcodeGen，Windows 交叉构建需 Go、Rust、LLVM-MinGW 和 NSIS。依赖下载地址、校验值和编译选项见对应脚本。签名密钥不随源码发布。

    export QS_RELEASE_VERSION="$(cat VERSION)"
    scripts/build-apk.sh --debug-only
    scripts/build-dmg.sh
    scripts/build-windows.sh --arch x64
    scripts/build-windows.sh --arch arm64

Android 正式构建用自己的签名配置和 --release 代替 --debug-only。Mac 可用本地签名，开发者正式分发另加 --strict-release --notarize。Windows 可以直接解压便携版。安装修改版前先备份配置，签名不同可能需要单独安装。修改和调试 LGPL 组件适用其原许可，本项目不额外限制为调试这些修改所必需的逆向工程。
