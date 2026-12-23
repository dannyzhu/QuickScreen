#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WIN_DIR="$ROOT_DIR/windows"
INSTALLER_DIR="$WIN_DIR/installer"
DIST_DIR="$ROOT_DIR/dist"
BUMP_SCRIPT="$ROOT_DIR/scripts/bump-version.sh"

SKIP_TESTS=0
ARCH=x64

usage() {
  cat <<EOF
Usage: $0 [options]

Builds and packages QuickScreen for Windows x64 or ARM64 (Portable ZIP + NSIS Setup.exe)
using 100% native MyGo UI + Rust native module (Qsengine.dll) with zero WebView2 dependency.

Each build increments VERSION once (PATCH+1, rollover after 99).

Options:
  --arch x64|arm64    Target architecture (ARM64 cross-build needs LLVM-MinGW on PATH)
  --skip-tests        Skip cargo test, mygo native check, mygo vet, and go test
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch)
      ARCH="${2:-}"
      case "$ARCH" in x64|arm64) ;; *) echo "Expected --arch x64 or arm64" >&2; exit 2;; esac
      shift 2
      ;;
    --skip-tests)
      SKIP_TESTS=1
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

# Prepend rustup stable toolchain + Homebrew bin ahead of system PATH.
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

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Required tool not found in PATH: $1"
}

require_cmd go
require_cmd cargo
require_cmd rustc
if [[ "$ARCH" == arm64 ]]; then
  GO_ARCH=arm64
  require_cmd aarch64-w64-mingw32-clang
  require_cmd aarch64-w64-mingw32-ar
  require_cmd llvm-readobj
  export CC_aarch64_pc_windows_gnullvm=aarch64-w64-mingw32-clang
  # opusic-sys disables the runtime probe here. Its NEON declarations
  # additionally require MAY_HAVE even for statically enabled NEON.
  export CFLAGS_aarch64_pc_windows_gnullvm="${CFLAGS_aarch64_pc_windows_gnullvm:-} -DOPUS_ARM_MAY_HAVE_NEON -DOPUS_ARM_MAY_HAVE_NEON_INTR"
  export AR_aarch64_pc_windows_gnullvm=aarch64-w64-mingw32-ar
  export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER=aarch64-w64-mingw32-clang
else
  GO_ARCH=amd64
  require_cmd x86_64-w64-mingw32-gcc
  require_cmd x86_64-w64-mingw32-objdump
fi
require_cmd makensis
require_cmd zip
require_cmd sips
require_cmd llvm-readobj
require_cmd curl
require_cmd perl
require_cmd make
require_cmd python3

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quickscreen-win-build.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Resolve & Synchronize Version
# ---------------------------------------------------------------------------
BUILD_VERSION="$("$BUMP_SCRIPT")"
log "QuickScreen Windows (MyGo Native) build version: ${BUILD_VERSION}"

# ---------------------------------------------------------------------------
# 2. Unit Tests & Static Checks (Rust Workspace + MyGo Native Module + UI)
# ---------------------------------------------------------------------------
if [[ "$SKIP_TESTS" -eq 0 ]]; then
  log "Running Windows Rust workspace unit tests"
  cargo test --locked --workspace --manifest-path "$WIN_DIR/Cargo.toml"
  cargo test --locked --manifest-path "$WIN_DIR/internal/qsengine/rust/Cargo.toml"

  log "Checking MyGo Rust native module (internal/qsengine)"
  (cd "$WIN_DIR" && go tool mygo native check ./internal/qsengine)

  log "Running MyGo UI lifetime vet & Go unit tests"
  (cd "$WIN_DIR" && go tool mygo vet . && CGO_ENABLED=0 go test ./...)
fi

# ---------------------------------------------------------------------------
# 3. Cross-Compile Native Windows x64 App (QuickScreen.exe + Qsengine.dll)
# ---------------------------------------------------------------------------
MYGO_OUT="$WORK_DIR/mygo-out"
log "Building native MyGo Windows $ARCH application via go tool mygo build"
(
  cd "$WIN_DIR"
  go tool mygo build -platform "windows/$GO_ARCH" -skip-installer -o "$MYGO_OUT"
)

WIN_OUT="$MYGO_OUT/windows-$GO_ARCH"
EXE_PATH="$WIN_OUT/QuickScreen.exe"
DLL_PATH="$WIN_OUT/Qsengine.dll"

[[ -f "$EXE_PATH" ]] || fail "Compiled MyGo binary not found at $EXE_PATH"
[[ -f "$DLL_PATH" ]] || fail "Compiled Rust native module DLL not found at $DLL_PATH"

# Guarantee zero WebView2 artifacts exist in MyGo output
if find "$WIN_OUT" -iname "*webview2*" | grep -q .; then
  fail "Unexpected WebView2 file found in native MyGo Windows output!"
fi

# ---------------------------------------------------------------------------
# 4. Inspect PE DLL Imports & Stage Portable / Installer Payload
# ---------------------------------------------------------------------------
STAGE_DIR="$WORK_DIR/QuickScreen-Windows-${BUILD_VERSION}-$ARCH"
mkdir -p "$STAGE_DIR/vdd"

cp "$EXE_PATH" "$STAGE_DIR/QuickScreen.exe"
cp "$DLL_PATH" "$STAGE_DIR/Qsengine.dll"

log "Staging offline receiver, player and notices"
"$ROOT_DIR/scripts/prepare-win-player.sh" "$ARCH" "$STAGE_DIR"
"$ROOT_DIR/scripts/prepare-win-airplay.sh" "$ARCH" "$STAGE_DIR"
python3 "$ROOT_DIR/scripts/verify-win-receiver.py" "$ARCH" "$STAGE_DIR"
cp "$ROOT_DIR/android-tv/app/src/main/assets/licenses/Opus.txt" "$STAGE_DIR/Opus.txt"
if [[ -f "$WIN_OUT/icon.png" ]]; then
  cp "$WIN_OUT/icon.png" "$STAGE_DIR/icon.png"
elif [[ -f "$WIN_DIR/resources/icon.png" ]]; then
  cp "$WIN_DIR/resources/icon.png" "$STAGE_DIR/icon.png"
fi

# Copy VDD elevated helper scripts + bundled signed dual-arch (x64 + arm64) MttVDD IddCx drivers & nefconw.exe
cp -R "$INSTALLER_DIR/vdd/." "$STAGE_DIR/vdd/"
for vdd_arch in x64 arm64; do
  [[ -f "$STAGE_DIR/vdd/driver/$vdd_arch/MttVDD.inf" ]] || fail "Bundled IddCx driver missing: vdd/driver/$vdd_arch/MttVDD.inf"
  [[ -f "$STAGE_DIR/vdd/driver/$vdd_arch/MttVDD.dll" ]] || fail "Bundled IddCx driver missing: vdd/driver/$vdd_arch/MttVDD.dll"
  [[ -f "$STAGE_DIR/vdd/driver/$vdd_arch/MttVDD.cat" ]] || fail "Bundled IddCx driver missing: vdd/driver/$vdd_arch/MttVDD.cat"
  [[ -f "$STAGE_DIR/vdd/driver/$vdd_arch/nefconw.exe" ]] || fail "Bundled nefcon installer missing: vdd/driver/$vdd_arch/nefconw.exe"
done

cp "$ROOT_DIR/licenses/OpenSource.txt" "$STAGE_DIR/"
python3 "$ROOT_DIR/scripts/verify-licenses.py" "$STAGE_DIR"
log "Inspecting PE DLL imports on QuickScreen.exe and Qsengine.dll"
is_windows_system_dll() {
  local lower
  lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    api-ms-win-*.dll|ext-ms-win-*.dll) return 0 ;;
    advapi32.dll|bcrypt.dll|bcryptprimitives.dll|cfgmgr32.dll|combase.dll|comctl32.dll|\
    comdlg32.dll|crypt32.dll|d2d1.dll|d3d11.dll|dcomp.dll|dnsapi.dll|dwmapi.dll|dwrite.dll|\
    dxgi.dll|gdi32.dll|gdiplus.dll|imm32.dll|iphlpapi.dll|kernel32.dll|kernelbase.dll|\
    mf.dll|mfplat.dll|mfreadwrite.dll|mfuuid.dll|mmdevapi.dll|mpr.dll|msimg32.dll|msvcrt.dll|\
    ncrypt.dll|netapi32.dll|ntdll.dll|ole32.dll|oleaut32.dll|opengl32.dll|powrprof.dll|propsys.dll|\
    psapi.dll|rpcrt4.dll|secur32.dll|setupapi.dll|shcore.dll|shell32.dll|shlwapi.dll|\
    ucrtbase.dll|user32.dll|userenv.dll|uxtheme.dll|version.dll|winhttp.dll|wininet.dll|\
    winmm.dll|ws2_32.dll|wsock32.dll|wtsapi32.dll)
      return 0
      ;;
    *) return 1 ;;
  esac
}

find_mingw_dll() {
  local dll_name="$1"
  local found
  found="$(x86_64-w64-mingw32-gcc -print-file-name="$dll_name" 2>/dev/null || true)"
  if [[ -n "$found" && "$found" != "$dll_name" && -f "$found" ]]; then
    echo "$found"
    return 0
  fi
  for dir in \
    /opt/homebrew/opt/mingw-w64/toolchain-x86_64/x86_64-w64-mingw32/bin \
    /opt/homebrew/opt/mingw-w64/toolchain-x86_64/x86_64-w64-mingw32/lib \
    /usr/local/opt/mingw-w64/toolchain-x86_64/x86_64-w64-mingw32/bin \
    /usr/x86_64-w64-mingw32/bin; do
    if [[ -f "$dir/$dll_name" ]]; then
      echo "$dir/$dll_name"
      return 0
    fi
  done
  return 1
}

python3 - "$ARCH" "$STAGE_DIR/QuickScreen.exe" "$STAGE_DIR/Qsengine.dll" <<'PYARCH'
import struct, sys
for path in sys.argv[2:]:
    with open(path, 'rb') as f:
        f.seek(60)
        f.seek(struct.unpack('<I', f.read(4))[0])
        sig, machine = struct.unpack('<4sH', f.read(6))
        if sig != b'PE\0\0' or machine != {'x64': 0x8664, 'arm64': 0xaa64}[sys.argv[1]]:
            sys.exit('Wrong PE architecture: ' + path)
PYARCH

if [[ "$ARCH" == arm64 ]]; then
  IMPORTED_DLLS="$(llvm-readobj --coff-imports "$STAGE_DIR/QuickScreen.exe" "$STAGE_DIR/Qsengine.dll" |
    awk '/^  Name:/ { print $2 }' | sort -u)"
else
  IMPORTED_DLLS="$(
    {
      x86_64-w64-mingw32-objdump -p "$STAGE_DIR/QuickScreen.exe"
      x86_64-w64-mingw32-objdump -p "$STAGE_DIR/Qsengine.dll"
    } | awk '/DLL Name:/ { print $3 }' | sort -u
  )"
fi
[[ -n "$IMPORTED_DLLS" ]] || fail "No PE import table found"

while IFS= read -r dll; do
  [[ -z "$dll" ]] && continue
  dll_lower="$(printf '%s' "$dll" | tr '[:upper:]' '[:lower:]')"
  if [[ "$dll_lower" == *webview2* ]]; then
    fail "Forbidden WebView2 DLL import detected: $dll"
  fi
  if is_windows_system_dll "$dll"; then
    continue
  fi
  if [[ "$dll_lower" == "qsengine.dll" ]]; then
    echo "  [OK] Native Rust engine DLL bundled: $dll"
    continue
  fi
  [[ "$ARCH" == x64 ]] || fail "Unbundled ARM64 dependency: $dll"
  mingw_dll_path="$(find_mingw_dll "$dll")" || fail "Unbundled non-system DLL dependency required: $dll"
  cp "$mingw_dll_path" "$STAGE_DIR/$dll"
  echo "  [BUNDLED] MinGW runtime DLL: $dll <- $mingw_dll_path"
done <<< "$IMPORTED_DLLS"

echo "Staged Windows payload contents:"
ls -lh "$STAGE_DIR" "$STAGE_DIR/vdd"

# ---------------------------------------------------------------------------
# 5. Generate 256x256 PNG-in-ICO Icon & Package Portable ZIP + NSIS Setup.exe
# ---------------------------------------------------------------------------
ICON_PNG="$WIN_DIR/resources/icon.png"
ICON_ICO="$WORK_DIR/quickscreen.ico"
sips -z 256 256 "$ICON_PNG" --out "$WORK_DIR/icon256.png" >/dev/null
python3 - "$WORK_DIR/icon256.png" "$ICON_ICO" <<'PY'
import struct, sys
png = open(sys.argv[1], "rb").read()
header = struct.pack("<HHH", 0, 1, 1)
entry = struct.pack("<BBBBHHII", 0, 0, 0, 0, 1, 32, len(png), 6 + 16)
with open(sys.argv[2], "wb") as f:
    f.write(header + entry + png)
PY

mkdir -p "$DIST_DIR"

ZIP_NAME="QuickScreen-Windows-${BUILD_VERSION}-$ARCH-Portable.zip"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
SETUP_NAME="QuickScreen-Windows-${BUILD_VERSION}-$ARCH-Setup.exe"
SETUP_PATH="$DIST_DIR/$SETUP_NAME"

rm -f "$ZIP_PATH" "${ZIP_PATH}.sha256" "$SETUP_PATH" "${SETUP_PATH}.sha256"

log "Creating Portable ZIP: $ZIP_NAME"
(
  cd "$WORK_DIR"
  zip -r -9 "$ZIP_PATH" "QuickScreen-Windows-${BUILD_VERSION}-$ARCH" >/dev/null
)

log "Creating NSIS Setup installer: $SETUP_NAME"
python3 "$ROOT_DIR/scripts/nsis-cleanup.py" "$STAGE_DIR" "$WORK_DIR/cleanup.nsh"
makensis \
  -DPAYLOAD_CLEANUP="$WORK_DIR/cleanup.nsh" \
  -DAPP_ARCH="$ARCH" \
  -DAPP_VERSION="$BUILD_VERSION" \
  -DSTAGE_DIR="$STAGE_DIR" \
  -DOUT_FILE="$SETUP_PATH" \
  -DICON_FILE="$ICON_ICO" \
  "$INSTALLER_DIR/QuickScreen.nsi"

[[ -s "$ZIP_PATH" ]] || fail "Portable ZIP was not created"
[[ -s "$SETUP_PATH" ]] || fail "NSIS Setup.exe was not created"

log "Generating SHA-256 checksums"
(
  cd "$DIST_DIR"
  shasum -a 256 "$ZIP_NAME" > "${ZIP_NAME}.sha256"
  shasum -a 256 "$SETUP_NAME" > "${SETUP_NAME}.sha256"
  shasum -a 256 -c "${ZIP_NAME}.sha256"
  shasum -a 256 -c "${SETUP_NAME}.sha256"
)

log "Done"
ls -lh "$ZIP_PATH" "${ZIP_PATH}.sha256" "$SETUP_PATH" "${SETUP_PATH}.sha256"
