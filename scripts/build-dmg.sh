#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_DIR="$ROOT_DIR/core"
MACOS_DIR="$ROOT_DIR/macos"
DIST_DIR="$ROOT_DIR/dist"

BUMP_SCRIPT="$ROOT_DIR/scripts/bump-version.sh"

SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Hangzhou Wujie Tongshun Technology Co., Ltd (PS7PJY4CYN)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
DO_NOTARIZE=0
STRICT_RELEASE=0
REGEN_ICON=0
SKIP_RUST=0

usage() {
  cat <<EOF
Usage: $0 [options]

Each build increments VERSION once (PATCH+1, rollover after 99).

Options:
  --notarize          Notarize and staple the DMG using NOTARY_PROFILE
  --strict-release    Fail immediately if Developer ID signing or notarization fails (no ad-hoc fallback)
  --regen-icon        Force regeneration of macos/Resources/QuickScreenIcon.icns
  --skip-rust         Reuse existing universal core/target/release/libquickscreen_core.{a,dylib}
  -h, --help          Show this help

Environment variables:
  SIGN_IDENTITY       Developer ID Application identity (default: Hangzhou Wujie Tongshun)
  OPENSSL_SOURCE_ARCHIVE Optional local openssl-3.6.3.tar.gz (verified against a pinned hash)
  NOTARY_PROFILE      Keychain profile name for xcrun notarytool (required with --notarize)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --notarize)
      DO_NOTARIZE=1
      shift
      ;;
    --strict-release)
      STRICT_RELEASE=1
      shift
      ;;
    --regen-icon)
      REGEN_ICON=1
      shift
      ;;
    --skip-rust)
      SKIP_RUST=1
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

# Ensure Apple timestamp service and local addresses bypass any local proxy.
DEFAULT_NO_PROXY="127.0.0.1,localhost,timestamp.apple.com,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12"
if [[ -n "${NO_PROXY:-}" ]]; then
  case ",${NO_PROXY}," in
    *,timestamp.apple.com,*) ;;
    *) export NO_PROXY="${NO_PROXY},timestamp.apple.com" ;;
  esac
else
  export NO_PROXY="$DEFAULT_NO_PROXY"
fi
export no_proxy="$NO_PROXY"

# Prepend rustup's stable toolchain ahead of Homebrew's rustc so cross-targets work.
HOST_ARCH="$(uname -m)"
if [[ "$HOST_ARCH" == "arm64" ]]; then
  RUSTUP_STABLE_BIN="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin"
else
  RUSTUP_STABLE_BIN="$HOME/.rustup/toolchains/stable-x86_64-apple-darwin/bin"
fi
if [[ -d "$RUSTUP_STABLE_BIN" ]]; then
  export PATH="$RUSTUP_STABLE_BIN:/opt/homebrew/bin:$PATH"
else
  export PATH="/opt/homebrew/bin:$PATH"
fi

log() {
  printf "\n==> %s\n" "$1"
}

fail() {
  printf "\n[ERROR] %s\n" "$1" >&2
  exit 1
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quickscreen-dmg.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Universal Rust Core (arm64 + x86_64)
# ---------------------------------------------------------------------------
if [[ "$SKIP_RUST" -eq 0 ]]; then
  log "Building Universal Rust core (aarch64-apple-darwin + x86_64-apple-darwin)"
  rustup target add --toolchain stable aarch64-apple-darwin x86_64-apple-darwin

  pushd "$CORE_DIR" >/dev/null
  export MACOSX_DEPLOYMENT_TARGET="14.2"
  cargo build --workspace --release --target aarch64-apple-darwin
  cargo build --workspace --release --target x86_64-apple-darwin

  mkdir -p target/release
  lipo -create \
    target/aarch64-apple-darwin/release/libquickscreen_core.a \
    target/x86_64-apple-darwin/release/libquickscreen_core.a \
    -output target/release/libquickscreen_core.a
  lipo -create \
    target/aarch64-apple-darwin/release/libquickscreen_core.dylib \
    target/x86_64-apple-darwin/release/libquickscreen_core.dylib \
    -output target/release/libquickscreen_core.dylib
  popd >/dev/null
fi

CORE_ARCHS="$(lipo -archs "$CORE_DIR/target/release/libquickscreen_core.a")"
echo "libquickscreen_core.a archs: $CORE_ARCHS"
[[ "$CORE_ARCHS" == *"arm64"* && "$CORE_ARCHS" == *"x86_64"* ]] || fail "libquickscreen_core.a is not Universal: $CORE_ARCHS"

# ---------------------------------------------------------------------------
# 2. Native macOS QuickScreenIcon.icns
# ---------------------------------------------------------------------------
ICON_PATH="$MACOS_DIR/Resources/QuickScreenIcon.icns"
ARTWORK_PATH="$MACOS_DIR/Resources/AppIconArtwork.png"
ICON_SCRIPT="$MACOS_DIR/Scripts/generate-app-icon.swift"
if [[ "$REGEN_ICON" -eq 1 || ! -s "$ICON_PATH" || "$ARTWORK_PATH" -nt "$ICON_PATH" || "$ICON_SCRIPT" -nt "$ICON_PATH" ]]; then
  log "Generating native macOS QuickScreenIcon.icns"
  ICONSET_DIR="$WORK_DIR/QuickScreenIcon.iconset"
  swift "$ICON_SCRIPT" "$ICONSET_DIR"
  iconutil -c icns "$ICONSET_DIR" -o "$ICON_PATH"
fi

# ---------------------------------------------------------------------------
# 3. Resolve Version, Generate Xcode Project & Build Universal Release QuickScreen.app
# ---------------------------------------------------------------------------
log "Building Universal AirPlay helper"
"$MACOS_DIR/AirPlayHelper/build-universal.sh" "$WORK_DIR"
VERSION="$("$BUMP_SCRIPT")"
log "Build version: ${VERSION}"

log "Generating Xcode project and building Universal Release QuickScreen.app"
pushd "$MACOS_DIR" >/dev/null
export MACOSX_DEPLOYMENT_TARGET="14.2"
xcodegen generate
DERIVED_DATA="$WORK_DIR/DerivedData"
xcodebuild \
  -project QuickScreen.xcodeproj \
  -scheme QuickScreen \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  MACOSX_DEPLOYMENT_TARGET=14.2 \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  build
popd >/dev/null

BUILT_APP="$DERIVED_DATA/Build/Products/Release/QuickScreen.app"
[[ -d "$BUILT_APP" ]] || fail "Built app not found at $BUILT_APP"
[[ "$(plutil -extract CFBundleIdentifier raw "$BUILT_APP/Contents/Info.plist")" == com.quickscreen.macos ]] \
  || fail "Unexpected release bundle ID"
touch "$BUILT_APP"

STAGE_DIR="$WORK_DIR/stage"
mkdir -p "$STAGE_DIR"
APP_PATH="$STAGE_DIR/QuickScreen.app"
ditto "$BUILT_APP" "$APP_PATH"
HELPER="$APP_PATH/Contents/Helpers/quickscreen-airplay"
"$MACOS_DIR/AirPlayHelper/stage.sh" "$APP_PATH" "$WORK_DIR/quickscreen-airplay"
python3 "$ROOT_DIR/scripts/verify-licenses.py" "$APP_PATH"
xattr -cr "$APP_PATH"
touch "$APP_PATH"

APP_ARCHS="$(lipo -archs "$APP_PATH/Contents/MacOS/QuickScreen")"
echo "QuickScreen.app archs: $APP_ARCHS"
[[ "$APP_ARCHS" == *"arm64"* && "$APP_ARCHS" == *"x86_64"* ]] || fail "QuickScreen binary is not Universal: $APP_ARCHS"

# Verify zero non-system dylib dependencies
if otool -L "$APP_PATH/Contents/MacOS/QuickScreen" "$APP_PATH/Contents/Frameworks/"*.framework/Versions/A/* 2>/dev/null \
    | grep -E "^\s*(/Users/|/opt/homebrew/|/usr/local/)"; then
  fail "Found non-portable dylib dependency inside QuickScreen.app"
fi

# ---------------------------------------------------------------------------
# 4. Inside-out Code Signing (Developer ID with safe ad-hoc fallback)
# ---------------------------------------------------------------------------
log "Signing QuickScreen.app inside-out"
ENTITLEMENTS="$MACOS_DIR/Resources/QuickScreen.entitlements"
SIGN_MODE="developer-id"

sign_helper() {
  local digest
  codesign --force "$@" "$HELPER" || return 1
  digest="$(shasum -a 256 "$HELPER" | awk '{print $1}')" || return 1
  plutil -replace QSAirPlayHelperSHA256 -string "$digest" "$APP_PATH/Contents/Info.plist"
}

sign_with_developer_id() {
  sign_helper --options runtime --timestamp --sign "$SIGN_IDENTITY" || return 1
  local fw
  for fw in "$APP_PATH/Contents/Frameworks"/*.framework; do
    [[ -d "$fw" ]] || continue
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$fw" || return 1
  done
  codesign --force --options runtime --timestamp \
    --entitlements "$ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" \
    "$APP_PATH"
}

sign_adhoc() {
  sign_helper --sign -
  local fw
  for fw in "$APP_PATH/Contents/Frameworks"/*.framework; do
    [[ -d "$fw" ]] || continue
    codesign --force --sign - "$fw"
  done
  codesign --force \
    --entitlements "$ENTITLEMENTS" \
    --sign - \
    "$APP_PATH"
}

if ! sign_with_developer_id; then
  if [[ "$STRICT_RELEASE" -eq 1 ]]; then
    fail "Developer ID signing failed under --strict-release (refusing ad-hoc fallback)."
  fi
  echo "[WARN] Developer ID signing failed (keychain locked or timestamp unreachable); falling back to ad-hoc '-' signing." >&2
  SIGN_MODE="ad-hoc"
  sign_adhoc
fi

log "Verifying QuickScreen.app signature (mode: $SIGN_MODE)"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign --verify --strict "$HELPER"
[[ "$(shasum -a 256 "$HELPER" | awk '{print $1}')" == \
   "$(plutil -extract QSAirPlayHelperSHA256 raw "$APP_PATH/Contents/Info.plist")" ]] ||
  fail "Signed AirPlay helper does not match the application manifest"

# ---------------------------------------------------------------------------
# 5. Package Compressed DMG + Sign + Optional Notarize + SHA-256
# ---------------------------------------------------------------------------
log "Creating compressed DMG"
mkdir -p "$DIST_DIR"
ln -s /Applications "$STAGE_DIR/Applications"

DMG_NAME="QuickScreen-macOS-${VERSION}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
rm -f "$DMG_PATH" "${DMG_PATH}.sha256"

hdiutil create \
  -volname "QuickScreen" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

if [[ "$SIGN_MODE" == "developer-id" ]]; then
  log "Signing DMG with Developer ID"
  if ! codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"; then
    if [[ "$STRICT_RELEASE" -eq 1 ]]; then
      fail "Developer ID signing of DMG failed under --strict-release (refusing ad-hoc fallback)."
    fi
    echo "[WARN] Developer ID signing of DMG failed; falling back to ad-hoc '-'." >&2
    SIGN_MODE="ad-hoc"
    codesign --force --sign - "$DMG_PATH"
  fi
else
  if [[ "$STRICT_RELEASE" -eq 1 ]]; then
    fail "Refusing to package ad-hoc signed DMG under --strict-release."
  fi
  codesign --force --sign - "$DMG_PATH"
fi

codesign --verify --verbose=2 "$DMG_PATH"
hdiutil verify "$DMG_PATH"

if [[ "$DO_NOTARIZE" -eq 1 ]]; then
  [[ "$SIGN_MODE" == "developer-id" ]] || fail "Cannot notarize an ad-hoc signed DMG"
  [[ -n "$NOTARY_PROFILE" ]] || fail "--notarize requires NOTARY_PROFILE environment variable"
  log "Submitting DMG for Apple notarization (profile: $NOTARY_PROFILE)"
  xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
  log "Stapling notarization ticket to DMG"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
fi

log "Generating SHA-256 checksum"
(
  cd "$DIST_DIR"
  shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256"
  shasum -a 256 -c "${DMG_NAME}.sha256"
)

log "Done"
ls -lh "$DMG_PATH" "${DMG_PATH}.sha256"
echo "Signing mode: $SIGN_MODE"
echo "Universal archs: $APP_ARCHS"
