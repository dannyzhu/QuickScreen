#!/usr/bin/env bash
# One static libcrypto per Android ABI. Never resolve the obsolete Prefab library.
set -euo pipefail
abi=${1:?Android ABI required}
export ANDROID_NDK_ROOT=${2:?NDK root required}
dest=${3:?output directory required}
version=3.5.10
hash=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
case "$abi" in
  arm64-v8a) target=android-arm64 ;;
  armeabi-v7a) target=android-arm ;;
  *) echo "Unsupported ABI: $abi" >&2; exit 1 ;;
esac
case "$(uname -s)" in
  Darwin) host=darwin-x86_64 ;;
  Linux) host=linux-x86_64 ;;
  *) echo "Build Android native libraries on macOS or Linux" >&2; exit 1 ;;
esac
export PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/$host/bin:$PATH"
cache="${QS_SSL_CACHE:-$HOME/Library/Caches/QuickScreen/android-openssl}"
mkdir -p "$cache" "$(dirname "$dest")"
key="$hash $target $(shasum -a 256 < "$0" | cut -d' ' -f1) $(grep Pkg.Revision "$ANDROID_NDK_ROOT/source.properties")"
if [[ -s "$dest/libcrypto.a" && -f "$dest/identity" && "$(cat "$dest/identity")" == "$key" ]]; then exit 0; fi
archive="$cache/openssl-$version.tar.gz"
tmp=$(mktemp -d "$(dirname "$dest")/.build-$abi.XXXXXX")
trap 'rm -rf "$tmp"; rm -f "$archive.$$.part"' EXIT
if [[ ! -s "$archive" ]]; then
  curl --proto '=https' --proto-redir '=https' -fLSs --retry 3 "https://github.com/openssl/openssl/releases/download/openssl-$version/openssl-$version.tar.gz" -o "$archive.$$.part"
  echo "$hash  $archive.$$.part" | shasum -a 256 -c -
  mv "$archive.$$.part" "$archive"
fi
echo "$hash  $archive" | shasum -a 256 -c -
tar -xzf "$archive" -C "$tmp"
(
  cd "$tmp/openssl-$version"
  ./Configure "$target" -D__ANDROID_API__=24 -fPIC no-shared no-tests no-module no-dso no-engine
  make -s -j4 build_generated
  make -s -j4 libcrypto.a
  mkdir -p "$dest"
  cp -R include "$dest/"
  cp libcrypto.a LICENSE.txt "$dest/"
  echo "$key" > "$dest/identity"
)
