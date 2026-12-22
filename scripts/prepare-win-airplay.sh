#!/usr/bin/env bash
# Build the local AirPlay adapter separately from the main executable.
# Requires LLVM-MinGW (UCRT), perl, make and curl. Sources are pinned and cached.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
arch="$1"
stage="$2"
cache="$HOME/Library/Caches/QuickScreen/windows-airplay"
case "$arch" in
  x64) target=x86_64; os=mingw64; machine=AMD64 ;;
  arm64) target=aarch64; os=mingwarm64; machine=ARM64 ;;
  *) echo 'Usage: prepare-win-airplay.sh x64|arm64 STAGE_DIR' >&2; exit 2 ;;
esac

command -v "$target-w64-mingw32-clang" >/dev/null || { echo 'LLVM-MinGW required for AirPlay' >&2; exit 1; }
export PATH="$(dirname "$(command -v "$target-w64-mingw32-clang")"):$PATH"
mkdir -p "$cache/$arch" "$stage/AirPlayLicenses"
stage="$(cd "$stage" && pwd)"
cd "$cache"
verify_hash() {
  if command -v sha256sum >/dev/null; then sha256sum -c -; else shasum -a 256 -c -; fi
}
fetch() {
  local url="$1" hash="$2" path
  path="$(basename "$url")"
  if [[ ! -f "$path" ]]; then
    local tmp
    tmp="$(mktemp "$cache/.fetch.XXXXXXXX")"
    curl -fsSL --retry 2 --max-time 240 "$url" -o "$tmp"
    echo "$hash  $tmp" | verify_hash
    mv "$tmp" "$path"
  fi
  echo "$hash  $path" | verify_hash
}
fetch https://github.com/openssl/openssl/releases/download/openssl-3.6.3/openssl-3.6.3.tar.gz \
  243a86649cf6f23eeb6a2ff2456e09e5d77dd9018a54d3d96b0c6bdd6ba6c7f1
fetch https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz \
  1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
ssl="$cache/$arch/openssl-3.6.3"
ff="$cache/$arch/ffmpeg-9.1"
if [[ ! -f "$ssl/libcrypto.a" ]]; then
  tar -xzf openssl-3.6.3.tar.gz -C "$arch"
  (
    cd "$ssl"
    ./Configure "$os" --cross-compile-prefix="$target-w64-mingw32-" no-shared no-tests --prefix='C:/QuickScreen'
    make -j6 build_generated
    make -j6 libcrypto.a
  )
fi
if [[ ! -f "$ff/libavcodec/libavcodec.a" || ! -f "$ff/libswresample/libswresample.a" || ! -f "$ff/libavutil/libavutil.a" ]]; then
  tar -xJf ffmpeg-9.1.tar.xz -C "$arch"
  (
    cd "$ff"
    ./configure --arch="$target" --target-os=mingw32 --cross-prefix="$target-w64-mingw32-" \
      --enable-cross-compile --disable-everything --disable-autodetect --disable-network \
      --disable-doc --disable-programs --disable-avformat --disable-swscale --disable-avfilter \
      --disable-avdevice --disable-debug --disable-asm --enable-decoder=alac,aac --enable-swresample
    make -j5
  )
fi
bash "$root/windows/AirPlayHelper/build.sh" "$arch" "$stage"
exe="$stage/quickscreen-airplay.exe"
llvm-readobj --file-headers "$exe" | grep -F "IMAGE_FILE_MACHINE_$machine"
llvm-readobj --coff-imports "$exe" | awk '/^  Name:/ {print tolower($2)}' |
  while read -r lib; do
    case "$lib" in
      api-ms-win-*.dll|ws2_32.dll|iphlpapi.dll|advapi32.dll|kernel32.dll|user32.dll|crypt32.dll|bcrypt.dll|gdi32.dll|ucrtbase.dll) ;;
      *) echo "Unexpected AirPlay DLL $lib" >&2; exit 1;;
    esac
  done
notices="$stage/AirPlayLicenses"
vendor="$root/android-tv/app/src/main/cpp/third_party"
cp "$vendor/uxplay/LICENSE" "$notices/UxPlay.txt"
cp "$vendor/uxplay/lib/llhttp/LICENSE-MIT" "$notices/llhttp.txt"
cp "$vendor/uxplay/lib/playfair/LICENSE.md" "$notices/playfair.md"
cp "$vendor/libplist/COPYING.LESSER" "$notices/libplist.txt"
cp "$ssl/LICENSE.txt" "$notices/OpenSSL.txt"
cp "$ff/COPYING.LGPLv2.1" "$notices/FFmpeg.txt"
