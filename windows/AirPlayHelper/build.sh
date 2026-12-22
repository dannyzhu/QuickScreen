#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
arch=$1
stage=$2
cache="$HOME/Library/Caches/QuickScreen/windows-airplay"
case "$arch" in
arm64) target=aarch64;;
x64) target=x86_64;;
mac-test) ;;
*) exit 2;;
esac
set -e
mkdir -p "$stage"
C="$root/android-tv/app/src/main/cpp"
L="$C/third_party/uxplay/lib"
P="$C/third_party/libplist"
M="$root/macos/AirPlayHelper"
W="$root/windows/AirPlayHelper"
src=()
for f in "$L"/*.c; do
  [[ "$f" == "$L/httpd.c" || "$f" == "$L/airplay_video.c" ]] || src+=("$f")
done
flags=()
if [[ "$arch" == mac-test ]]; then
  cc=/usr/bin/clang
  ssl=/opt/local/libexec/openssl3
  ff=/opt/homebrew/opt/ffmpeg
  flags+=(-I"$ff/include" -DTARGET_POSIX=1)
  libs=("$ssl/lib/libcrypto.a" -L"$ff/lib" -lavcodec -lavutil -lswresample -lz -framework Security -framework CoreFoundation)
else
  cc="$target-w64-mingw32-gcc"
  ssl="$cache/$arch/openssl-3.6.3"
  ff="$cache/$arch/ffmpeg-9.1"
  flags+=(-I"$W/compat" -I"$ff" -D_WIN32_WINNT=0x0A00 -DWIN32_LEAN_AND_MEAN -Wno-incompatible-pointer-types -municode -static)
  libs=("$ssl/libcrypto.a" "$ff/libavcodec/libavcodec.a" "$ff/libswresample/libswresample.a" "$ff/libavutil/libavutil.a"
    -lpthread -lws2_32 -lcrypt32 -lbcrypt -liphlpapi -ladvapi32 -luser32 -lgdi32)
fi
"$cc" -O2 -std=gnu11 -DSTANDALONE=1 -D_REENTRANT=1 -DNOHOLD=1 -DPLIST_210=1 -DPLIST_230=1 \
  -DOPENSSL_API_COMPAT=0x10101000L -DHAVE_CONFIG_H=1 \
  "${flags[@]}" -I"$ssl/include" -I"$M/compat" -I"$C" -I"$L" -I"$L/llhttp" -I"$L/playfair" -I"$L/fairplay_v2" \
  -I"$P" -I"$P/include" -I"$P/libcnary/include" -I"$P/src" \
  "$W/receiver.c" "$M/http_session.c" "$M/mac_master.c" "$C/android_dnssd_shim.c" "${src[@]}" "$L"/{llhttp,playfair,fairplay_v2}/*.c \
  "$P"/src/*.c "$P"/libcnary/node*.c "${libs[@]}" -o "$stage/quickscreen-airplay.exe"
if [[ "$arch" == mac-test ]]; then
  # Compile the common sample fixture on stdin so its #include "receiver.c"
  # binds to this adapter rather than to the Mac AudioToolbox implementation.
  "$cc" -O2 -std=gnu11 -ffunction-sections -Wl,-dead_strip -I"$W" -I"$C" -I"$L" \
    -I"$ff/include" -L"$ff/lib" -lavcodec -lavutil -lswresample \
    -x c - < "$M/test_feed.c" -o "$stage/test-feed"
fi
