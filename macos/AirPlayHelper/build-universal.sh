#!/bin/bash
# Build both slices from the same pinned source, independent of Homebrew's host architecture.
set -euo pipefail
cd "$(dirname "$0")"
work="${1:?absolute temporary build directory required}"
[[ "$work" == /* && -d "$work" ]]
export MACOSX_DEPLOYMENT_TARGET=14.2
version=3.6.3
archive=openssl-$version.tar.gz
src="${OPENSSL_SOURCE_ARCHIVE:-$HOME/Library/Caches/QuickScreen/windows-airplay/$archive}"
if [[ -f "$src" ]]; then
  cp "$src" "$work/$archive"
else
  curl -fsSL --retry 2 --max-time 240 -o "$work/$archive" \
    "https://github.com/openssl/openssl/releases/download/openssl-$version/$archive"
fi
(cd "$work" && echo "243a86649cf6f23eeb6a2ff2456e09e5d77dd9018a54d3d96b0c6bdd6ba6c7f1  $archive" | shasum -a 256 -c -)
for arch in arm64 x86_64; do
  mkdir "$work/$arch"
  tar -xzf "$work/$archive" -C "$work/$arch"
  export OPENSSL_ROOT="$work/$arch/openssl-$version"
  (
    cd "$OPENSSL_ROOT" &&
    ./Configure "darwin64-$arch-cc" no-shared no-tests no-module no-apps -mmacosx-version-min=14.2 &&
    make -j6 build_generated &&
    make -j6 libcrypto.a &&
    mkdir -p lib &&
    ln -s ../libcrypto.a lib/libcrypto.a
  ) > "$work/$arch/crypto.log" 2>&1 || { tail -30 "$work/$arch/crypto.log" >&2; exit 1; }
  ./build.sh --slice "$arch" "$work/$arch/helper"
done
helper="$work/quickscreen-airplay"
lipo -create "$work/arm64/helper" "$work/x86_64/helper" -output "$helper"
lipo -verify_arch arm64 "$helper"
lipo -verify_arch x86_64 "$helper"
otool -arch all -L "$helper" | awk '/^\t/ && $1 !~ /^\/(usr\/lib|System\/Library)\// { print "Unexpected AirPlay dependency: " $1; exit 1 }'
