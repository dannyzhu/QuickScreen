#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="$ROOT_DIR/core"
MACOS_DIR="$ROOT_DIR/macos"
DIST_DIR="$ROOT_DIR/dist"

BUMP_SCRIPT="$ROOT_DIR/scripts/bump-version.sh"

SIGN_IDENTITY="${SIGN_IDENTITY:-Apple Development: huazhi zhu (5GSZFRQNJ7)}"
REGEN_ICON=0
OPEN_AFTER_BUILD=0

usage() {
  cat <<EOF
Usage: $0 [options]

Build a fast, locally runnable arm64 macOS Debug QuickScreen.app (with debug
symbols and get-task-allow entitlement) and package dist/debug/QuickScreen-macOS-<VERSION>-debug.dmg.

Each build increments VERSION once (PATCH+1, rollover after 99).

Options:
  --regen-icon        Force regeneration of macos/Resources/QuickScreenIcon.icns
  --open              Launch dist/debug/QuickScreen.app after building and verifying
  -h, --help          Show this help

Environment variables:
  OPENSSL_ROOT        OpenSSL 3 prefix with static libcrypto for the bundled AirPlay helper
  SIGN_IDENTITY       Code signing identity (default: "${SIGN_IDENTITY}"; falls back to ad-hoc "-")
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --regen-icon)
      REGEN_ICON=1
      shift
      ;;
    --open)
      OPEN_AFTER_BUILD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

log() {
  printf "\n==> %s\n" "$1"
}

fail() {
  printf "\n[ERROR] %s\n" "$1" >&2
  exit 1
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quickscreen-macos-debug.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Verify prerequisites
# ---------------------------------------------------------------------------
CORE_LIB="$CORE_DIR/target/release/libquickscreen_core.a"
ENTITLEMENTS="$MACOS_DIR/Resources/QuickScreen-Debug.entitlements"
XCODEPROJ="$MACOS_DIR/QuickScreen.xcodeproj"

[[ -f "$CORE_LIB" ]] || fail "Missing Rust static library at $CORE_LIB. Build core first."
[[ -f "$ENTITLEMENTS" ]] || fail "Missing debug entitlements at $ENTITLEMENTS."

CORE_ARCHS="$(lipo -archs "$CORE_LIB")"
echo "Reusing $CORE_LIB (archs: $CORE_ARCHS)"
[[ "$CORE_ARCHS" == *"arm64"* ]] || fail "libquickscreen_core.a does not contain arm64 slice: $CORE_ARCHS"

log "Building the local Debug AirPlay helper"
MACOSX_DEPLOYMENT_TARGET=14.2 "$MACOS_DIR/AirPlayHelper/build.sh"
AIRPLAY_BIN="$MACOS_DIR/AirPlayHelper/build/quickscreen-airplay"
[[ -x "$AIRPLAY_BIN" ]] || fail "Missing AirPlay helper"
lipo -verify_arch arm64 "$AIRPLAY_BIN" || fail "AirPlay helper lacks arm64"
otool -L "$AIRPLAY_BIN" | awk 'NR > 1 && $1 !~ /^\/(usr\/lib|System\/Library)\// {print $1; exit 1}' \
  || fail "AirPlay helper must use only system dynamic libraries"

VERSION="$("$BUMP_SCRIPT")"
log "Build version: ${VERSION}"

ICON_PATH="$MACOS_DIR/Resources/QuickScreenIcon.icns"
ARTWORK_PATH="$MACOS_DIR/Resources/AppIconArtwork.png"
ICON_SCRIPT="$MACOS_DIR/Scripts/generate-app-icon.swift"
if [[ "$REGEN_ICON" -eq 1 || ! -s "$ICON_PATH" || "$ARTWORK_PATH" -nt "$ICON_PATH" || "$ICON_SCRIPT" -nt "$ICON_PATH" ]]; then
  log "Generating native macOS QuickScreenIcon.icns"
  ICONSET_DIR="$WORK_DIR/QuickScreenIcon.iconset"
  swift "$ICON_SCRIPT" "$ICONSET_DIR"
  iconutil -c icns "$ICONSET_DIR" -o "$ICON_PATH"
fi

if command -v xcodegen >/dev/null 2>&1; then
  log "Generating QuickScreen.xcodeproj via xcodegen"
  (cd "$MACOS_DIR" && xcodegen generate)
elif [[ ! -d "$XCODEPROJ" ]]; then
  fail "Missing $XCODEPROJ and xcodegen is not installed."
fi

# ---------------------------------------------------------------------------
# 2. Build Debug QuickScreen.app (native arm64, debug symbols preserved)
# ---------------------------------------------------------------------------
BUILD_DIR="$MACOS_DIR/build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
DEBUG_OUT_DIR="$BUILD_DIR/Debug"
DEBUG_APP="$DEBUG_OUT_DIR/QuickScreen.app"

log "Building QuickScreen (Debug, arm64)"
mkdir -p "$BUILD_DIR"
(
  cd "$MACOS_DIR"
  export MACOSX_DEPLOYMENT_TARGET="14.2"
  xcodebuild \
    -project QuickScreen.xcodeproj \
    -scheme QuickScreen \
    -configuration Debug \
    -derivedDataPath "$DERIVED_DATA" \
    MACOSX_DEPLOYMENT_TARGET=14.2 \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    CODE_SIGNING_ALLOWED=NO \
    build
)

BUILT_APP="$DERIVED_DATA/Build/Products/Debug/QuickScreen.app"
[[ -d "$BUILT_APP" ]] || fail "Built Debug app not found at $BUILT_APP"
rm -f "$BUILT_APP/Contents/Resources/AppIcon.icns"
touch "$BUILT_APP"

# ---------------------------------------------------------------------------
# 3. Copy built .app via ditto and clear xattrs
# ---------------------------------------------------------------------------
log "Staging Debug QuickScreen.app to $DEBUG_APP"
mkdir -p "$DEBUG_OUT_DIR"
rm -rf "$DEBUG_APP"
ditto "$BUILT_APP" "$DEBUG_APP"
HELPER="$DEBUG_APP/Contents/Helpers/quickscreen-airplay"
mkdir -p "$DEBUG_APP/Contents/Helpers"
install -m 755 "$AIRPLAY_BIN" "$HELPER"
NOTICES="$DEBUG_APP/Contents/Resources/AirPlayLicenses"
VENDOR="$ROOT_DIR/android-tv/app/src/main/cpp/third_party"
mkdir -p "$NOTICES"
cp "$VENDOR/uxplay/LICENSE" "$NOTICES/UxPlay.txt"
cp "$VENDOR/uxplay/lib/llhttp/LICENSE-MIT" "$NOTICES/llhttp.txt"
cp "$VENDOR/uxplay/lib/playfair/LICENSE.md" "$NOTICES/playfair.md"
cp "$VENDOR/libplist/COPYING.LESSER" "$NOTICES/libplist.txt"
cp "$MACOS_DIR/AirPlayHelper/OpenSSL-LICENSE.txt" "$NOTICES/OpenSSL.txt"
xattr -cr "$DEBUG_APP"
touch "$DEBUG_APP"

APP_BIN="$DEBUG_APP/Contents/MacOS/QuickScreen"
APP_ARCHS="$(lipo -archs "$APP_BIN")"
echo "QuickScreen binary archs: $APP_ARCHS"
[[ "$APP_ARCHS" == *"arm64"* ]] || fail "QuickScreen binary does not contain arm64: $APP_ARCHS"

# ---------------------------------------------------------------------------
# 4. Sign inside-out (Apple Development preferred, safe ad-hoc fallback)
# ---------------------------------------------------------------------------
log "Signing QuickScreen.app inside-out with Debug entitlements"
USED_IDENTITY="$SIGN_IDENTITY"

sign_app() {
  local identity="$1"
  local item digest
  codesign --force --sign "$identity" "$HELPER" || return 1
  # Seal the exact signed binary in the enclosing app's signed Info.plist.
  digest="$(shasum -a 256 "$HELPER" | awk '{print $1}')" || return 1
  plutil -replace QSAirPlayHelperSHA256 -string "$digest" "$DEBUG_APP/Contents/Info.plist" || return 1
  for item in "$DEBUG_APP/Contents/Frameworks"/*.framework "$DEBUG_APP/Contents/Frameworks"/*.dylib "$DEBUG_APP/Contents/MacOS"/*.dylib; do
    [[ -e "$item" ]] || continue
    codesign --force --sign "$identity" "$item" || return 1
  done
  codesign --force \
    --entitlements "$ENTITLEMENTS" \
    --sign "$identity" \
    "$DEBUG_APP"
}

if ! sign_app "$SIGN_IDENTITY"; then
  echo "[WARN] Signing with '$SIGN_IDENTITY' failed; falling back to ad-hoc '-'." >&2
  USED_IDENTITY="-"
  sign_app "-"
fi

log "Verifying code signature and entitlements (identity: $USED_IDENTITY)"
codesign --verify --deep --strict --verbose=2 "$DEBUG_APP"

ENTITLEMENTS_DUMP="$(codesign -d --entitlements - --xml "$DEBUG_APP" 2>/dev/null)"
echo "$ENTITLEMENTS_DUMP"
echo "$ENTITLEMENTS_DUMP" | grep -q "com.apple.security.get-task-allow" \
  || fail "get-task-allow entitlement missing from signed QuickScreen.app"

# ---------------------------------------------------------------------------
# 5. Copy to dist/debug/QuickScreen.app and package debug DMG under dist/debug/
# ---------------------------------------------------------------------------
DIST_DEBUG_DIR="$DIST_DIR/debug"
mkdir -p "$DIST_DEBUG_DIR"
# Clean up any legacy root-level debug artifacts so dist/ stays strictly separated
rm -rf "$DIST_DIR/QuickScreen.app" "$DIST_DIR/QuickScreen-macOS-${VERSION}-debug.dmg"

DIST_APP="$DIST_DEBUG_DIR/QuickScreen.app"
log "Copying signed Debug app to $DIST_APP"
rm -rf "$DIST_APP"
ditto "$DEBUG_APP" "$DIST_APP"
xattr -cr "$DIST_APP"
touch "$DIST_APP"
codesign --verify --deep --strict --verbose=2 "$DIST_APP"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$DIST_APP" || true
fi

DMG_NAME="QuickScreen-macOS-${VERSION}-debug.dmg"
DMG_PATH="$DIST_DEBUG_DIR/$DMG_NAME"
DMG_STAGE="$WORK_DIR/dmg-stage"
mkdir -p "$DMG_STAGE"
ditto "$DEBUG_APP" "$DMG_STAGE/QuickScreen.app"
STAGED_HELPER="$DMG_STAGE/QuickScreen.app/Contents/Helpers/quickscreen-airplay"
[[ -x "$STAGED_HELPER" && "$(shasum -a 256 "$STAGED_HELPER" | awk '{print $1}')" == \
  "$(plutil -extract QSAirPlayHelperSHA256 raw "$DMG_STAGE/QuickScreen.app/Contents/Info.plist")" ]] \
  || fail "Missing or mismatched AirPlay helper in DMG staging area"
ln -s /Applications "$DMG_STAGE/Applications"

log "Packaging $DMG_PATH"
rm -f "$DMG_PATH"
hdiutil create \
  -volname "QuickScreen Debug" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

hdiutil verify "$DMG_PATH"

log "Done"
echo "Build app:   $DEBUG_APP"
echo "Dist app:    $DIST_APP"
echo "Debug DMG:   $DMG_PATH"
echo "Identity:    $USED_IDENTITY"
echo "Archs:       $APP_ARCHS"
echo "Launch cmd:  open \"$DIST_APP\""

if [[ "$OPEN_AFTER_BUILD" -eq 1 ]]; then
  log "Launching $DIST_APP"
  open "$DIST_APP"
fi
