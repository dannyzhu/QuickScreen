#!/usr/bin/env bash
# Stage pinned LGPL libmpv and its Vulkan loader even on Windows without a GPU driver.
set -euo pipefail
stage="${2:?usage: prepare-win-player.sh x64|arm64 STAGE_DIR}"
case "$1" in
  x64)
    cpu=x86_64; repo=clang64
    mpv_hash=32f644986efc0fe61088b572259d8897933c437a3825d08a1530687bd497e58a
    vk_hash=3280a9664681d523bc884ed049481c4c4b802cb4740ead41bb70fcbbb555c2f0 ;;
  arm64)
    cpu=aarch64; repo=clangarm64
    mpv_hash=4bc22ae56ce7b2ac934a0d9323649c0b359a90480d173707194e5d8fde687c98
    vk_hash=7a23b64b35b828e50d2f5037df3da0f2c6573783065ab2f74daf1384073ee7a9 ;;
  *) exit 2 ;;
esac
cache="${QS_PLAYER_CACHE:-$HOME/Library/Caches/QuickScreen/player}"
mkdir -p "$cache" "$stage/player-licenses"
archiver="$(command -v bsdtar || command -v tar)"
verify_hash() {
  if command -v sha256sum >/dev/null; then sha256sum -c -; else shasum -a 256 -c -; fi
}
fetch() {
  local url="$1" hash="$2" path="$cache/${1##*/}"
  if [[ ! -s "$path" ]]; then
    curl --proto '=https' --proto-redir '=https' -fsSL --max-time 180 --retry 3 -o "$path.$$.tmp" "$url"
    echo "$hash  $path.$$.tmp" | verify_hash
    mv "$path.$$.tmp" "$path"
  fi
  echo "$hash  $path" | verify_hash
}
release=https://github.com/zhongfly/mpv-winbuild/releases/download/2026-12-21-af4a2cd749
mpv="mpv-dev-lgpl-$cpu-20261221-git-af4a2cd749.7z"
vk="mingw-w64-clang-$cpu-vulkan-loader-1~1.4.370.0-1-any.pkg.tar.zst"
source=https://raw.githubusercontent.com/mpv-player/mpv/af4a2cd74959d5f734f3d772dae7362c661cf740
fetch "$release/$mpv" "$mpv_hash"
fetch "https://repo.msys2.org/mingw/$repo/$vk" "$vk_hash"
fetch "$source/Copyright" bfe9ee4cceabcb8ecbfadf208d04156f73d801e6a57369a5606bb8341e204a23
fetch "$source/LICENSE.LGPL" 72b672113d642cbb8ef5dcc76938db801983c56e50b1400ab930f1a64d6dc8d9
cp "$cache/Copyright" "$cache/LICENSE.LGPL" "$stage/player-licenses/"
"$archiver" -xOf "$cache/$mpv" libmpv-2.dll > "$stage/libmpv-2.dll"
"$archiver" -xOf "$cache/$vk" "$repo/bin/vulkan-1.dll" > "$stage/vulkan-1.dll"
"$archiver" -xOf "$cache/$vk" "$repo/share/licenses/vulkan-loader/LICENSE" > "$stage/player-licenses/Vulkan.txt"
printf '%s\n' "$release/$mpv" "$source" "https://repo.msys2.org/mingw/$repo/$vk" > "$stage/player-licenses/Source.txt"
python3 - "$1" "$stage" <<'PY'
import pathlib, struct, sys
for name in ('libmpv-2.dll', 'vulkan-1.dll'):
    with (pathlib.Path(sys.argv[2])/name).open('rb') as pe:
        pe.seek(60)
        pe.seek(struct.unpack('<I', pe.read(4))[0])
        sig, cpu = struct.unpack('<4sH', pe.read(6))
        if sig != b'PE\0\0' or cpu != {'x64':0x8664, 'arm64':0xaa64}[sys.argv[1]]:
            raise SystemExit('Wrong player DLL architecture: '+name)
PY
