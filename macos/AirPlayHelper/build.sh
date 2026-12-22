#!/bin/bash
# Shared by the Universal release helper, local Debug packager and standalone tests.
set -euo pipefail
cd "$(dirname "$0")"
umask 077
C=../../android-tv/app/src/main/cpp
L=$C/third_party/uxplay/lib
P=$C/third_party/libplist
if [[ -z "${OPENSSL_ROOT:-}" ]]; then
  for dir in /opt/local/libexec/openssl3 /opt/homebrew/opt/openssl@3 /usr/local/opt/openssl@3; do
    if [[ -f "$dir/lib/libcrypto.a" ]]; then OPENSSL_ROOT="$dir"; break; fi
  done
fi
: "${OPENSSL_ROOT:?Please set OPENSSL_ROOT to your OpenSSL 3.x prefix}"
mkdir -p build
arch="$(uname -m)"
output=build/quickscreen-airplay
if [[ "${1:-}" == --slice ]]; then
  arch="${2:?missing architecture}"
  output="${3:?missing output path}"
fi
# Mac adapters include the unchanged vendor HTTP and playlist sources.
sources=()
for src in "$L"/*.c; do
  if [[ "$src" != "$L/httpd.c" && "$src" != "$L/airplay_video.c" ]]; then sources+=("$src"); fi
done
xcrun clang -arch "$arch" -O2 -std=gnu11 -mmacosx-version-min="${MACOSX_DEPLOYMENT_TARGET:-14.2}" -fvisibility=hidden \
  -DSTANDALONE=1 -DTARGET_POSIX=1 -D_REENTRANT=1 -DNOHOLD=1 -DPLIST_210=1 -DPLIST_230=1 \
  -DOPENSSL_API_COMPAT=0x10101000L -DHAVE_CONFIG_H=1 \
  -I"$OPENSSL_ROOT/include" -Icompat -I"$C" -I"$L" -I"$L/llhttp" -I"$L/playfair" -I"$L/fairplay_v2" \
  -I"$P" -I"$P/include" -I"$P/libcnary/include" -I"$P/src" \
  receiver.c http_session.c mac_master.c "$C"/android_dnssd_shim.c "${sources[@]}" "$L"/{llhttp,playfair,fairplay_v2}/*.c \
  "$P"/src/*.c "$P"/libcnary/node*.c "$OPENSSL_ROOT/lib/libcrypto.a" \
  -lz -framework CoreFoundation -framework Security -framework AudioToolbox -o "$output"
if [[ "${1:-}" == --slice ]]; then exit 0; fi
xcrun clang -O2 -std=gnu11 -I"$C" -I"$L" -Wl,-dead_strip test_feed.c \
  -framework CoreFoundation -framework AudioToolbox -o build/test-feed
xcrun clang -O2 -std=gnu11 -DSTANDALONE=1 -DTARGET_POSIX=1 -Icompat -I"$C" -I"$L" -I"$L/llhttp" \
  -Wl,-dead_strip test_playback.c -framework CoreFoundation -framework AudioToolbox -o build/test-playback
build/test-playback
xcrun clang -O2 -std=gnu11 -I"$L" -Wl,-dead_strip test_master.c -o build/test-master
build/test-master
case "${1:-}" in
  --install|--test)
    python3 -B test_receiver.py
    if [[ "$1" = "--install" ]]; then python3 -B install.py; fi
    ;;
  "") ;;
  *) echo "Usage: $0 [--test|--install]" >&2; exit 2;;
esac
