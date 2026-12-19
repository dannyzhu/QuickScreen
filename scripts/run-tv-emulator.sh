#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ANDROID_HOME="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
export ANDROID_HOME
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"

CURRENT_VER="1.0.0"
if [[ -f "$REPO_ROOT/VERSION" ]]; then
  CURRENT_VER="$(head -n 1 "$REPO_ROOT/VERSION" | tr -d '\r\n[:space:]')"
  CURRENT_VER="${CURRENT_VER:-1.0.0}"
fi

AVD_NAME="QuickScreen_TV_1080p"
APK_PATH="$REPO_ROOT/dist/QuickScreen-TV-${CURRENT_VER}-debug.apk"
LOG_FILE="/tmp/quickscreen-tv-emulator.log"
BOOT_TIMEOUT_SECONDS=180
SKIP_INSTALL=0

usage() {
  cat <<EOF
Usage: scripts/run-tv-emulator.sh [options]

Starts the visible GUI Android 14 TV emulator (QuickScreen_TV_1080p) in a detached
session if not already running, waits for boot completion, installs the QuickScreen TV
APK, forwards ports 9980 (Web Admin/API) and 9870 (receiver), and launches QuickScreen.

Options:
  --avd <name>       AVD name (default: QuickScreen_TV_1080p)
  --apk <path>       APK path to install (default: dist/QuickScreen-TV-${CURRENT_VER}-debug.apk)
  --skip-install     Skip \`adb install -r\` and launch existing installation
  --timeout <sec>    Boot wait timeout in seconds (default: 180)
  -h, --help         Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --avd)
      AVD_NAME="$2"
      shift 2
      ;;
    --apk)
      APK_PATH="$2"
      shift 2
      ;;
    --skip-install)
      SKIP_INSTALL=1
      shift
      ;;
    --timeout)
      BOOT_TIMEOUT_SECONDS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

ADB_BIN="${ADB_BIN:-}"
if [[ -z "$ADB_BIN" ]]; then
  if [[ -x "/opt/homebrew/bin/adb" ]]; then
    ADB_BIN="/opt/homebrew/bin/adb"
  elif [[ -x "$ANDROID_HOME/platform-tools/adb" ]]; then
    ADB_BIN="$ANDROID_HOME/platform-tools/adb"
  else
    ADB_BIN="$(command -v adb || true)"
  fi
fi

if [[ -z "$ADB_BIN" || ! -x "$ADB_BIN" ]]; then
  echo "ERROR: adb not found. Install android-platform-tools or set ADB_BIN." >&2
  exit 1
fi

EMULATOR_BIN="$ANDROID_HOME/emulator/emulator"
if [[ ! -x "$EMULATOR_BIN" ]]; then
  echo "ERROR: Android emulator binary not found at $EMULATOR_BIN" >&2
  exit 1
fi

find_running_emulator_serial() {
  local serial avd
  while IFS= read -r serial; do
    [[ -z "$serial" ]] && continue
    avd="$("$ADB_BIN" -s "$serial" emu avd name 2>/dev/null | head -n 1 | tr -d '\r\n' || true)"
    if [[ "$avd" == "$AVD_NAME" ]]; then
      echo "$serial"
      return 0
    fi
  done < <("$ADB_BIN" devices | awk '$1 ~ /^emulator-/ && $2 == "device" {print $1}')
  return 1
}

SERIAL="$(find_running_emulator_serial || true)"

if [[ -z "$SERIAL" ]]; then
  if ! "$EMULATOR_BIN" -list-avds | grep -Fxq "$AVD_NAME"; then
    echo "ERROR: AVD '$AVD_NAME' does not exist." >&2
    echo "Create it with:" >&2
    echo "  echo no | \"$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager\" create avd --force --name \"$AVD_NAME\" --package \"system-images;android-34;android-tv;arm64-v8a\" --device \"tv_1080p\"" >&2
    exit 1
  fi

  if pgrep -f "qemu-system.*-avd ${AVD_NAME}( |$)|emulator.*-avd ${AVD_NAME}( |$)" >/dev/null 2>&1; then
    echo "==> Emulator '$AVD_NAME' process is already starting; waiting for adb..."
  else
    echo "==> Launching visible GUI Android TV emulator '$AVD_NAME' (detached)..."
    python3 - "$EMULATOR_BIN" "$AVD_NAME" "$ANDROID_HOME" "$LOG_FILE" <<'PY'
import os
import subprocess
import sys

emulator_bin, avd_name, android_home, log_file = sys.argv[1:5]
env = os.environ.copy()
for k in ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "all_proxy"):
    env.pop(k, None)
env["ANDROID_HOME"] = android_home
env["ANDROID_SDK_ROOT"] = android_home

with open(log_file, "a") as log_handle:
    proc = subprocess.Popen(
        [
            emulator_bin,
            "-avd", avd_name,
            "-gpu", "host",
            "-no-boot-anim",
            "-no-snapshot-save",
        ],
        env=env,
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=log_handle,
        stderr=subprocess.STDOUT,
        close_fds=True,
    )
print(f"    Started detached emulator PID={proc.pid} (log: {log_file})")
PY
  fi

  echo "==> Waiting for emulator adb device..."
  "$ADB_BIN" wait-for-device

  deadline=$((SECONDS + BOOT_TIMEOUT_SECONDS))
  while [[ -z "$SERIAL" ]]; do
    SERIAL="$(find_running_emulator_serial || true)"
    if [[ -z "$SERIAL" ]]; then
      # Fallback to first online emulator if avd name query is still warming up
      SERIAL="$("$ADB_BIN" devices | awk '$1 ~ /^emulator-/ && $2 == "device" {print $1; exit}')"
    fi
    if [[ -n "$SERIAL" ]]; then
      break
    fi
    if (( SECONDS >= deadline )); then
      echo "ERROR: Timed out waiting for emulator '$AVD_NAME' to appear in adb." >&2
      exit 1
    fi
    sleep 2
  done
else
  echo "==> Reusing running emulator '$AVD_NAME' ($SERIAL)."
fi

echo "==> Waiting for Android TV boot completion on $SERIAL..."
deadline=$((SECONDS + BOOT_TIMEOUT_SECONDS))
while true; do
  boot="$("$ADB_BIN" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
  if [[ "$boot" == "1" ]]; then
    break
  fi
  if (( SECONDS >= deadline )); then
    echo "ERROR: Timed out waiting for sys.boot_completed=1 on $SERIAL." >&2
    exit 1
  fi
  sleep 2
done
echo "    Boot completed on $SERIAL."

if [[ "$SKIP_INSTALL" -eq 0 ]]; then
  if [[ ! -f "$APK_PATH" ]]; then
    echo "ERROR: APK not found at $APK_PATH" >&2
    echo "Build it first with: scripts/build-apk.sh" >&2
    exit 1
  fi
  echo "==> Installing $(basename "$APK_PATH") to $SERIAL..."
  "$ADB_BIN" -s "$SERIAL" install -r "$APK_PATH"
fi

echo "==> Exposing emulator ports tcp:9870, tcp:9980, udp:9871 on all Mac interfaces (0.0.0.0) -> $SERIAL..."
"$ADB_BIN" -s "$SERIAL" forward --remove tcp:8080 >/dev/null 2>&1 || true
ADB_BIN="$ADB_BIN" python3 "$SCRIPT_DIR/expose-tv-emulator.py" --serial "$SERIAL" --daemon

echo "==> Launching QuickScreen TV..."
"$ADB_BIN" -s "$SERIAL" shell am start -n com.quickscreen.tv/.MainActivity

echo "==> Waiting for QuickScreen Web Admin bootstrap API..."
api_ready=0
for _ in $(seq 1 15); do
  if curl -sf --noproxy '*' http://127.0.0.1:9980/api/v1/bootstrap >/dev/null 2>&1; then
    api_ready=1
    break
  fi
  sleep 1
done

echo ""
if [[ "$api_ready" -eq 1 ]]; then
  echo "QuickScreen TV is live on $SERIAL ($AVD_NAME) and exposed on 0.0.0.0!"
  echo "  Web Admin UI : http://127.0.0.1:9980 (and all host IPs :9980)"
  echo "  Bootstrap API: http://127.0.0.1:9980/api/v1/bootstrap"
  echo "  Receiver port: 0.0.0.0:9870 (TCP) / 0.0.0.0:9871 (UDP)"
else
  echo "WARNING: QuickScreen launched on $SERIAL, but http://127.0.0.1:9980/api/v1/bootstrap did not respond within 15s." >&2
  echo "Inspect logs with: $ADB_BIN -s $SERIAL logcat -d | grep -i quickscreen" >&2
  exit 1
fi
