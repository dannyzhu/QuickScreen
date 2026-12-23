#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ANDROID_DIR="$REPO_ROOT/android-tv"
CORE_DIR="$REPO_ROOT/core"
DIST_DIR="$REPO_ROOT/dist"

SKIP_RUST=0
SKIP_TESTS=0
DEBUG_ONLY=0
REQUIRE_RELEASE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-rust)
      SKIP_RUST=1
      shift
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --debug-only)
      DEBUG_ONLY=1
      shift
      ;;
    --release)
      REQUIRE_RELEASE=1
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Usage: scripts/build-apk.sh [--skip-rust] [--skip-tests] [--debug-only] [--release]

Gradle increments VERSION once per build (PATCH+1, rollover after 99).
Builds libquickscreen_core.so for arm64-v8a and armeabi-v7a
(into core/target-android), runs Android TV unit tests, assembles & verifies the debug APK
(and release APK ONLY when a real release keystore is configured via QUICKSCREEN_KEYSTORE),
verifies packaged ABIs, UxPlay/OpenSSL native libraries, and web-admin assets, and outputs
artifacts + SHA-256 checksums to dist/.

Signing environment variables required for release builds:
  QUICKSCREEN_KEYSTORE           Path to release keystore (.jks/.keystore)
  QUICKSCREEN_KEYSTORE_PASSWORD  Keystore password
  QUICKSCREEN_KEY_ALIAS          Key alias (default: quickscreen)
  QUICKSCREEN_KEY_PASSWORD       Key password (defaults to keystore password)

Release builds NEVER silently fall back to the Android Debug certificate.
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

HAS_RELEASE_KEYSTORE=0
if [[ -n "${QUICKSCREEN_KEYSTORE:-}" ]]; then
  if [[ ! -f "$QUICKSCREEN_KEYSTORE" ]]; then
    echo "ERROR: QUICKSCREEN_KEYSTORE file not found: $QUICKSCREEN_KEYSTORE" >&2
    exit 1
  fi
  HAS_RELEASE_KEYSTORE=1
fi

if [[ "$REQUIRE_RELEASE" -eq 1 && "$HAS_RELEASE_KEYSTORE" -eq 0 ]]; then
  echo "ERROR: --release requested, but QUICKSCREEN_KEYSTORE is not set. Refusing to produce a debug-signed fake release APK." >&2
  exit 1
fi

BUILD_RELEASE=0
if [[ "$DEBUG_ONLY" -eq 0 && "$HAS_RELEASE_KEYSTORE" -eq 1 ]]; then
  BUILD_RELEASE=1
fi

export ANDROID_HOME="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"

if [[ ! -d "$ANDROID_HOME" ]]; then
  echo "ERROR: ANDROID_HOME directory not found: $ANDROID_HOME" >&2
  exit 1
fi

# Resolve NDK directory (prefer 27.2.12479018, otherwise newest installed NDK)
if [[ -n "${ANDROID_NDK_HOME:-}" && -d "$ANDROID_NDK_HOME" ]]; then
  NDK_DIR="$ANDROID_NDK_HOME"
elif [[ -d "$ANDROID_HOME/ndk/27.2.12479018" ]]; then
  NDK_DIR="$ANDROID_HOME/ndk/27.2.12479018"
else
  NDK_DIR="$(ls -1d "$ANDROID_HOME"/ndk/* 2>/dev/null | sort -V | tail -n 1 || true)"
fi

if [[ -z "${NDK_DIR:-}" || ! -d "$NDK_DIR" ]]; then
  echo "ERROR: Android NDK not found under $ANDROID_HOME/ndk" >&2
  exit 1
fi

HOST_OS="$(uname -s)"
case "$HOST_OS" in
  Darwin) PREBUILT_TAG="darwin-x86_64" ;;
  Linux)  PREBUILT_TAG="linux-x86_64" ;;
  *) echo "ERROR: Unsupported host OS: $HOST_OS" >&2; exit 1 ;;
esac
NDK_BIN="$NDK_DIR/toolchains/llvm/prebuilt/$PREBUILT_TAG/bin"
ANDROID_MIN_API=24

if [[ ! -x "$NDK_BIN/aarch64-linux-android${ANDROID_MIN_API}-clang" ]]; then
  echo "ERROR: NDK clang wrapper missing at $NDK_BIN/aarch64-linux-android${ANDROID_MIN_API}-clang" >&2
  exit 1
fi
if [[ ! -x "$NDK_BIN/armv7a-linux-androideabi${ANDROID_MIN_API}-clang" ]]; then
  echo "ERROR: NDK clang wrapper missing at $NDK_BIN/armv7a-linux-androideabi${ANDROID_MIN_API}-clang" >&2
  exit 1
fi

# Ensure rustup stable toolchain takes precedence over Homebrew rustc
for toolchain_dir in \
  "$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin" \
  "$HOME/.rustup/toolchains/stable-x86_64-apple-darwin/bin" \
  "$HOME/.rustup/toolchains/stable-x86_64-unknown-linux-gnu/bin" \
  "$HOME/.cargo/bin"; do
  if [[ -d "$toolchain_dir" ]]; then
    export PATH="$toolchain_dir:$PATH"
  fi
done
export PATH="$PATH:/opt/homebrew/bin"

if [[ "$SKIP_RUST" -eq 0 ]]; then
  echo "==> Cross-compiling Rust quickscreen-core for arm64-v8a and armeabi-v7a..."
  rustup target add --toolchain stable aarch64-linux-android armv7-linux-androideabi >/dev/null

  export CARGO_TARGET_DIR="$CORE_DIR/target-android"

  export ANDROID_NDK_HOME="$NDK_DIR" ANDROID_PLATFORM="android-$ANDROID_MIN_API"
  export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$NDK_BIN/aarch64-linux-android${ANDROID_MIN_API}-clang"
  export CARGO_TARGET_AARCH64_LINUX_ANDROID_AR="$NDK_BIN/llvm-ar"
  export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="-C link-arg=-Wl,-soname,libquickscreen_core.so -C link-arg=-Wl,-z,max-page-size=16384"
  export CC_aarch64_linux_android="$NDK_BIN/aarch64-linux-android${ANDROID_MIN_API}-clang"
  export AR_aarch64_linux_android="$NDK_BIN/llvm-ar"

  export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_LINKER="$NDK_BIN/armv7a-linux-androideabi${ANDROID_MIN_API}-clang"
  export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_AR="$NDK_BIN/llvm-ar"
  export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_RUSTFLAGS="-C link-arg=-Wl,-soname,libquickscreen_core.so"
  export CC_armv7_linux_androideabi="$NDK_BIN/armv7a-linux-androideabi${ANDROID_MIN_API}-clang"
  export AR_armv7_linux_androideabi="$NDK_BIN/llvm-ar"

  cargo build --release --manifest-path "$CORE_DIR/Cargo.toml" --target aarch64-linux-android
  cargo build --release --manifest-path "$CORE_DIR/Cargo.toml" --target armv7-linux-androideabi

  mkdir -p "$ANDROID_DIR/app/src/main/jniLibs/arm64-v8a"
  mkdir -p "$ANDROID_DIR/app/src/main/jniLibs/armeabi-v7a"
  cp "$CARGO_TARGET_DIR/aarch64-linux-android/release/libquickscreen_core.so" \
     "$ANDROID_DIR/app/src/main/jniLibs/arm64-v8a/libquickscreen_core.so"
  cp "$CARGO_TARGET_DIR/armv7-linux-androideabi/release/libquickscreen_core.so" \
     "$ANDROID_DIR/app/src/main/jniLibs/armeabi-v7a/libquickscreen_core.so"
fi

# Keep Android app web-admin assets synchronized with tv-web bundle if present
if [[ -d "$ANDROID_DIR/tv-web/src/main/resources/web-admin" ]]; then
  mkdir -p "$ANDROID_DIR/app/src/main/assets/web-admin"
  # libheif and its license ship once via the tv-web classpath resources.
  for asset in "$ANDROID_DIR/tv-web/src/main/resources/web-admin/"*; do
    case "${asset##*/}" in libheif.mjs|libheif-license.txt) continue ;; esac
    cp -R "$asset" "$ANDROID_DIR/app/src/main/assets/web-admin/"
  done
fi

# Ensure local.properties points to ANDROID_HOME
if [[ ! -f "$ANDROID_DIR/local.properties" ]]; then
  echo "sdk.dir=$ANDROID_HOME" > "$ANDROID_DIR/local.properties"
fi

# Forward HTTP(S)_PROXY to Gradle JVM properties if set
GRADLE_PROXY_ARGS=()
parse_proxy() {
  local url="$1"
  local scheme="$2"
  if [[ -n "$url" ]]; then
    local stripped="${url#http://}"
    stripped="${stripped#https://}"
    stripped="${stripped%%/*}"
    local host="${stripped%%:*}"
    local port="${stripped##*:}"
    if [[ -n "$host" && -n "$port" && "$host" != "$port" ]]; then
      GRADLE_PROXY_ARGS+=("-D${scheme}.proxyHost=${host}" "-D${scheme}.proxyPort=${port}")
    fi
  fi
}
parse_proxy "${HTTP_PROXY:-${http_proxy:-}}" "http"
parse_proxy "${HTTPS_PROXY:-${https_proxy:-}}" "https"

GRADLE_TASKS=()
if [[ "$SKIP_TESTS" -eq 0 ]]; then
  GRADLE_TASKS+=(":tv-core:test" ":tv-web:test" ":app:testDebugUnitTest")
fi
GRADLE_TASKS+=(":app:assembleDebug")
if [[ "$BUILD_RELEASE" -eq 1 ]]; then
  GRADLE_TASKS+=(":app:releaseLicenseInventory" ":app:assembleRelease")
fi

echo "==> Running Gradle tasks: ${GRADLE_TASKS[*]}..."
(
  cd "$ANDROID_DIR"
  ./gradlew --no-daemon ${GRADLE_PROXY_ARGS[@]+"${GRADLE_PROXY_ARGS[@]}"} "${GRADLE_TASKS[@]}"
)

DEBUG_SRC="$ANDROID_DIR/app/build/outputs/apk/debug/app-debug.apk"
RELEASE_SRC="$ANDROID_DIR/app/build/outputs/apk/release/app-release.apk"

# Use the version embedded by Gradle, even if another platform has since bumped VERSION.
VERSION="$(python3 -c '
import json, sys
with open(sys.argv[1]) as metadata:
    print(json.load(metadata)["elements"][0]["versionName"].removesuffix("-debug"))
' "${DEBUG_SRC%/*}/output-metadata.json")"

mkdir -p "$DIST_DIR"
DEBUG_DST="$DIST_DIR/QuickScreen-TV-${VERSION}-debug.apk"
RELEASE_DST="$DIST_DIR/QuickScreen-TV-${VERSION}-release.apk"

cp "$DEBUG_SRC" "$DEBUG_DST"
BUILT_APKS=("$DEBUG_DST")

if [[ "$BUILD_RELEASE" -eq 1 ]]; then
  cmp "$REPO_ROOT/compliance/android-dependencies.txt" "$ANDROID_DIR/app/build/release-dependencies.txt"
  python3 "$REPO_ROOT/scripts/verify-licenses.py" "$RELEASE_SRC"
  cp "$RELEASE_SRC" "$RELEASE_DST"
  BUILT_APKS+=("$RELEASE_DST")
else
  # Remove any stale debug-signed fake release APK so dist/ never misleads reviewers
  rm -f "$RELEASE_DST" "$RELEASE_DST.sha256"
  echo "==> Skipping release APK (QUICKSCREEN_KEYSTORE not set or --debug-only passed)."
fi

(
  cd "$DIST_DIR"
  for apk in "${BUILT_APKS[@]}"; do
    shasum -a 256 "$(basename "$apk")" > "$(basename "$apk").sha256"
  done
)

APKSIGNER="$ANDROID_HOME/build-tools/35.0.0/apksigner"
if [[ ! -x "$APKSIGNER" ]]; then
  APKSIGNER="$(ls -1 "$ANDROID_HOME"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -n 1 || true)"
fi

echo "==> Verifying APK signatures and packaged contents..."
for apk in "${BUILT_APKS[@]}"; do
  echo "--- Verifying $(basename "$apk") ---"
  CERT_OUT="$("$APKSIGNER" verify --print-certs "$apk")"
  echo "$CERT_OUT"
  if [[ "$apk" == "$RELEASE_DST" ]] && grep -Fq "CN=Android Debug" <<< "$CERT_OUT"; then
    echo "ERROR: Release APK is signed with Android Debug certificate! Aborting." >&2
    exit 1
  fi
  CONTENTS="$(unzip -l "$apk")"
  for required in \
    "lib/arm64-v8a/libquickscreen_core.so" \
    "lib/arm64-v8a/libquickscreen_jni.so" \
    "lib/arm64-v8a/libc++_shared.so" \
    "lib/armeabi-v7a/libquickscreen_core.so" \
    "lib/armeabi-v7a/libquickscreen_jni.so" \
    "lib/armeabi-v7a/libc++_shared.so" \
    "web-admin/libheif.mjs" \
    "assets/web-admin/heic.mjs" \
    "assets/web-admin/index.html"; do
    if ! grep -Fq "$required" <<< "$CONTENTS"; then
      echo "ERROR: Missing required entry '$required' in $apk" >&2
      exit 1
    fi
  done
  echo "Verified all required ABIs, OpenSSL/UxPlay libs, and assets in $(basename "$apk")."
done

echo "==> Build complete:"
for apk in "${BUILT_APKS[@]}"; do
  ls -lh "$apk" "$apk.sha256"
done
