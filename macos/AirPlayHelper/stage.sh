#!/bin/bash
# Install a matched executable and license set before signing the outer app.
set -euo pipefail
MACOS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_DIR="$(dirname "$MACOS_DIR")"
APP="${1:?application path required}"
AIRPLAY_BIN="${2:?AirPlay executable required}"
HELPER="$APP/Contents/Helpers/quickscreen-airplay"
mkdir -p "$APP/Contents/Helpers"
install -m 755 "$AIRPLAY_BIN" "$HELPER"
NOTICES="$APP/Contents/Resources/AirPlayLicenses"
VENDOR="$ROOT_DIR/android-tv/app/src/main/cpp/third_party"
mkdir -p "$NOTICES"
cp "$VENDOR/uxplay/LICENSE" "$NOTICES/UxPlay.txt"
cp "$VENDOR/uxplay/lib/llhttp/LICENSE-MIT" "$NOTICES/llhttp.txt"
cp "$VENDOR/uxplay/lib/playfair/LICENSE.md" "$NOTICES/playfair.md"
cp "$VENDOR/libplist/COPYING.LESSER" "$NOTICES/libplist.txt"
cp "$MACOS_DIR/AirPlayHelper/OpenSSL-LICENSE.txt" "$NOTICES/OpenSSL.txt"
