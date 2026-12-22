#!/usr/bin/env bash
# Build an optional, offline Windows acceptance kit from an existing portable
# ZIP. Never attach tests to the release ZIP or run the installer.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
input="${1:?usage: package-win-receiver-tests.sh path/to/QuickScreen-Windows-VERSION-ARCH-Portable.zip}"
input="$(cd "$(dirname "$input")" && pwd)/$(basename "$input")"
case "$input" in
  *-arm64-Portable.zip) export GOARCH=arm64 ;;
  *-x64-Portable.zip) export GOARCH=amd64 ;;
  *) echo "Expected a QuickScreen Windows portable ZIP" >&2; exit 2 ;;
esac
export GOOS=windows CGO_ENABLED=0
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
dest="${input%-Portable.zip}-ReceiverTests.zip"
(cd "$(dirname "$input")" && shasum -a 256 -c "$(basename "$input").sha256")
unzip -q "$input" -d "$stage"
cd "$root/windows"
bundle="$stage/$(basename "${input%-Portable.zip}")"
for pkg in direct dlna remote airplay receiver player app window; do
  path="./internal/$pkg"
  if [[ "$pkg" == window ]]; then path=.; fi
  go test -tags receiverprobe -c -ldflags="-s -w" -o "$bundle/test-$pkg.exe" "$path"
done
cp "$root/scripts/test-win-receiver.cmd" "$bundle/"
(cd "$stage" && zip -qr -1 tests.zip "$(basename "$bundle")")
mv "$stage/tests.zip" "$dest"
(cd "$(dirname "$dest")" && shasum -a 256 "$(basename "$dest")" > "$dest.sha256")
echo "$dest"
