#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -d "$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin" ]]; then
  export PATH="$HOME/.rustup/toolchains/stable-aarch64-apple-darwin/bin:/opt/homebrew/bin:$PATH"
fi
export NO_PROXY="${NO_PROXY:-127.0.0.1,localhost,::1,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12}"
export no_proxy="${NO_PROXY}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.2}"

if [[ -z "${ANDROID_HOME:-}" && -d "/opt/homebrew/share/android-commandlinetools" ]]; then
  export ANDROID_HOME="/opt/homebrew/share/android-commandlinetools"
  export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"
fi

RUN_CORE=0
RUN_ANDROID=0
RUN_MACOS=0
RUN_E2E=0
RUN_EMULATOR=0

if [[ $# -eq 0 ]]; then
  RUN_CORE=1
  RUN_ANDROID=1
  RUN_MACOS=1
  RUN_E2E=1
else
  for arg in "$@"; do
    case "$arg" in
      --core) RUN_CORE=1 ;;
      --android) RUN_ANDROID=1 ;;
      --macos) RUN_MACOS=1 ;;
      --e2e) RUN_E2E=1 ;;
      --emulator) RUN_EMULATOR=1 ;;
      --all)
        RUN_CORE=1
        RUN_ANDROID=1
        RUN_MACOS=1
        RUN_E2E=1
        ;;
      -h|--help)
        echo "Usage: $0 [--all | --core | --android | --macos | --e2e] [--emulator]"
        exit 0
        ;;
      *)
        echo "Unknown option: $arg" >&2
        exit 2
        ;;
    esac
  done
fi

CORE_TEST_COUNT="SKIPPED"
ANDROID_TEST_COUNT="SKIPPED"
ANDROID_RECHECK_COUNT="0"
WEB_ADMIN_TEST_COUNT="SKIPPED"
MACOS_TEST_COUNT="SKIPPED"
MACOS_REGRESSION_COUNT="0"
MACOS_RECHECK_COUNT="0"
PROTOCOL_LOOPBACK_STATUS="SKIPPED"
ANDROID_LINT_APK_STATUS="SKIPPED"
LIVE_EMULATOR_E2E_STATUS="NOT RUN (pass --emulator with running Android TV emulator)"
HARDWARE_CHECKLIST_STATUS="PENDING (see docs/review-v1/device-checklist.md)"

log_section() {
  printf "\n========================================================================\n"
  printf "  %s\n" "$1"
  printf "========================================================================\n"
}

fail() {
  printf "\n[FAIL] %s\n" "$1" >&2
  exit 1
}

require_file() {
  local path="$1"
  [[ -s "$path" ]] || fail "Required non-empty file missing: $path"
}

check_no_deployment_target_warning() {
  local label="$1"
  local text="$2"
  if printf "%s\n" "$text" | grep -Eq "was built for newer 'macOS' version|built for macOS .* which is newer|27\.3 > 14\.2"; then
    fail "Deployment-target linker warning detected during ${label} (expected 0 warnings with MACOSX_DEPLOYMENT_TARGET=14.2)"
  fi
}

verify_core() {
  log_section "1. Rust Shared Core (core/ — quickscreen-core)"
  export MACOSX_DEPLOYMENT_TARGET=14.2
  require_file "$ROOT_DIR/LICENSE-MIT"
  require_file "$ROOT_DIR/LICENSE-APACHE"
  require_file "$ROOT_DIR/core/Cargo.toml"

  pushd "$ROOT_DIR/core" >/dev/null
  cargo fmt --all -- --check || fail "cargo fmt --all -- --check failed in core/"
  cargo clippy --locked --all-targets --workspace -- -D warnings || fail "cargo clippy failed in core/"

  local test_out
  test_out="$(cargo test --locked --workspace 2>&1 | tee /dev/stderr)"
  check_no_deployment_target_warning "verify_core (cargo test)" "$test_out"
  CORE_TEST_COUNT="$(printf "%s\n" "$test_out" | awk '/test result: ok\./ { sum += $4 } END { print sum+0 }')"
  if [[ "$CORE_TEST_COUNT" -le 0 ]]; then
    fail "Expected >0 passing Rust tests in core/"
  fi

  # Run fault injection separately so other sessions never see the test switches.
  QS_REVIEW_FAIL_WELCOME=1 cargo test --locked --lib review_failed_welcome_releases_receiver -- --ignored
  QS_REVIEW_SLOW_WRITER=1 cargo test --locked --lib arc_sender_send_bye_and_shutdown_ends_session_immediately_without_grace

  local build_out
  if rustup target list --installed 2>/dev/null | grep -q '^aarch64-apple-darwin$' \
    && rustup target list --installed 2>/dev/null | grep -q '^x86_64-apple-darwin$'; then
    build_out="$(cargo build --workspace --release --target aarch64-apple-darwin --target x86_64-apple-darwin 2>&1 | tee /dev/stderr)"
    check_no_deployment_target_warning "verify_core (cargo build --release universal)" "$build_out"
    mkdir -p target/release
    lipo -create \
      target/aarch64-apple-darwin/release/libquickscreen_core.a \
      target/x86_64-apple-darwin/release/libquickscreen_core.a \
      -output target/release/libquickscreen_core.a
    lipo -create \
      target/aarch64-apple-darwin/release/libquickscreen_core.dylib \
      target/x86_64-apple-darwin/release/libquickscreen_core.dylib \
      -output target/release/libquickscreen_core.dylib
  else
    build_out="$(cargo build --workspace --release 2>&1 | tee /dev/stderr)"
    check_no_deployment_target_warning "verify_core (cargo build --release)" "$build_out"
  fi
  popd >/dev/null

  require_file "$ROOT_DIR/core/include/quickscreen_core.h"
  require_file "$ROOT_DIR/core/target/release/libquickscreen_core.a"
  require_file "$ROOT_DIR/core/target/release/libquickscreen_core.dylib"
  echo "[PASS] core/: ${CORE_TEST_COUNT} Rust tests passed; fmt, clippy (-D warnings), staticlib, dylib & C header verified (0 deployment-target warnings)."
}

verify_android() {
  log_section "2. Android TV & Embedded Ktor Web Admin (android-tv/)"
  "$ROOT_DIR/scripts/test-build-version.sh"
  require_file "$ROOT_DIR/android-tv/LICENSE-GPL3"
  [[ -x "$ROOT_DIR/android-tv/gradlew" ]] || fail "android-tv/gradlew missing or not executable"

  local has_android_sdk=0
  if [[ -n "${ANDROID_HOME:-}" || -f "$ROOT_DIR/android-tv/local.properties" ]]; then
    has_android_sdk=1
  fi

  pushd "$ROOT_DIR/android-tv" >/dev/null
  if [[ "$has_android_sdk" -eq 1 ]]; then
    ./gradlew :tv-core:test :tv-web:test :app:testDebugUnitTest --rerun-tasks --console=plain
  else
    ./gradlew :tv-core:test :tv-web:test --rerun-tasks --console=plain
  fi

  local android_counts
  android_counts="$(python3 - <<'PY'
import glob, xml.etree.ElementTree as ET
paths = sorted(set(
    glob.glob("**/build/test-results/test/TEST-*.xml", recursive=True)
    + glob.glob("**/build/test-results/testDebugUnitTest/TEST-*.xml", recursive=True)
))
total = 0
failed = 0
recheck_passed = set()
for path in paths:
    root = ET.parse(path).getroot()
    total += int(root.attrib.get("tests", 0))
    failed += int(root.attrib.get("failures", 0)) + int(root.attrib.get("errors", 0))
    for tc in root.findall("testcase"):
        name = tc.attrib.get("name", "")
        if name.startswith("testRecheck"):
            has_issue = (
                tc.find("failure") is not None
                or tc.find("error") is not None
                or tc.find("skipped") is not None
            )
            if not has_issue:
                recheck_passed.add(name)
print(f"{total}:{failed}:{len(recheck_passed)}")
PY
)"
  local a_total="${android_counts%%:*}"
  local a_rest="${android_counts#*:}"
  local a_failed="${a_rest%%:*}"
  ANDROID_RECHECK_COUNT="${a_rest##*:}"
  if [[ "$a_failed" -ne 0 || "$a_total" -le 0 ]]; then
    fail "Android Gradle tests failed or empty (total=${a_total}, failed=${a_failed})"
  fi
  if [[ "$ANDROID_RECHECK_COUNT" -lt 3 ]]; then
    fail "Expected >=3 passing Kotlin testRecheck* regression tests in android-tv/, observed ${ANDROID_RECHECK_COUNT}"
  fi
  ANDROID_TEST_COUNT="$a_total"

  if [[ -f "$ROOT_DIR/android-tv/web-admin/package.json" ]] && grep -q '"test"' "$ROOT_DIR/android-tv/web-admin/package.json"; then
    pushd "$ROOT_DIR/android-tv/web-admin" >/dev/null
    local node_out
    node_out="$(npm test 2>&1 | tee /dev/stderr)"
    WEB_ADMIN_TEST_COUNT="$(printf "%s\n" "$node_out" | awk '/pass [0-9]+/ { print $NF }' | tail -n 1)"
    if [[ -z "$WEB_ADMIN_TEST_COUNT" || "$WEB_ADMIN_TEST_COUNT" -le 0 ]]; then
      fail "Web Admin Node tests failed or produced 0 passing tests"
    fi
    popd >/dev/null
  else
    fail "android-tv/web-admin/package.json missing test script"
  fi

  if [[ "$has_android_sdk" -eq 1 ]]; then
    ./gradlew :app:lintDebug :app:assembleDebug --console=plain
    local lint_report="$ROOT_DIR/android-tv/app/build/reports/lint-results-debug.xml"
    if [[ -f "$lint_report" ]]; then
      if grep -q 'id="LeanbackUsesWifi"' "$lint_report"; then
        fail "Android lint still reports LeanbackUsesWifi in $lint_report"
      fi
    fi
    require_file "$ROOT_DIR/android-tv/app/build/outputs/apk/debug/app-debug.apk"
    ANDROID_LINT_APK_STATUS="PASSED (0 lint errors, no LeanbackUsesWifi, debug APK built)"
  else
    ANDROID_LINT_APK_STATUS="SKIPPED (ANDROID_HOME not configured)"
  fi
  popd >/dev/null

  require_file "$ROOT_DIR/android-tv/app/src/main/AndroidManifest.xml"
  echo "[PASS] android-tv/: ${ANDROID_TEST_COUNT} JVM/Ktor/App unit tests (incl. ${ANDROID_RECHECK_COUNT} testRecheck* regressions) + ${WEB_ADMIN_TEST_COUNT} Node web-admin tests passed; Lint & APK: ${ANDROID_LINT_APK_STATUS}."
}

verify_macos() {
  log_section "3. macOS Native Swift 6 Client (macos/)"
  export MACOSX_DEPLOYMENT_TARGET=14.2
  require_file "$ROOT_DIR/macos/Package.swift"
  [[ -d "$ROOT_DIR/macos/QuickScreen.xcodeproj" ]] || fail "macos/QuickScreen.xcodeproj missing"

  pushd "$ROOT_DIR/macos" >/dev/null
  local swift_out
  swift_out="$(swift test 2>&1 | tee /dev/stderr)"
  check_no_deployment_target_warning "verify_macos (swift test)" "$swift_out"
  local macos_counts
  macos_counts="$(python3 -c '
import re, sys
text = sys.stdin.read()
total = 0
failed = 0
# XCTest prints per-class, per-bundle, and top-level "All tests" summaries.
# Count only top-level "Test Suite \x27All tests\x27" blocks so tests are not triple-counted.
for m in re.finditer(r"Test Suite '\''All tests'\'' (?:passed|failed)[^\n]*\n\s*Executed\s+(\d+)\s+tests?,\s+with\s+(\d+)\s+failures?", text):
    total += int(m.group(1))
    failed += int(m.group(2))
# Swift Testing format fallback
for m in re.finditer(r"Test run with\s+(\d+)\s+tests?.*passed", text):
    total += int(m.group(1))
review_passed = len(set(re.findall(r"Test Case '\''[^'\'']*\b(testReview[A-Za-z0-9_]+)\b[^'\'']*'\'' passed", text)))
recheck_passed = len(set(re.findall(r"Test Case '\''[^'\'']*\b(testRecheck[A-Za-z0-9_]+)\b[^'\'']*'\'' passed", text)))
print(f"{total}:{failed}:{review_passed}:{recheck_passed}")
' <<<"$swift_out")"
  IFS=':' read -r m_total m_failed MACOS_REGRESSION_COUNT MACOS_RECHECK_COUNT <<<"$macos_counts"
  if [[ "$m_failed" -ne 0 || "$m_total" -le 0 ]]; then
    fail "macOS Swift tests failed or empty (total=${m_total}, failed=${m_failed})"
  fi
  if [[ "$MACOS_REGRESSION_COUNT" -lt 4 ]]; then
    fail "Expected >=4 passing testReview* regression tests in macos/, observed ${MACOS_REGRESSION_COUNT}"
  fi
  if [[ "$MACOS_RECHECK_COUNT" -lt 4 ]]; then
    fail "Expected >=4 passing testRecheck* regression tests in macos/, observed ${MACOS_RECHECK_COUNT}"
  fi
  MACOS_TEST_COUNT="$m_total"

  local swift_build_out
  swift_build_out="$(swift build 2>&1 | tee /dev/stderr)"
  check_no_deployment_target_warning "verify_macos (swift build)" "$swift_build_out"

  local scheme
  scheme="$(xcodebuild -project QuickScreen.xcodeproj -list -json | python3 -c 'import json,sys; d=json.load(sys.stdin); schemes=d.get("project",{}).get("schemes",[]); print("QuickScreen" if "QuickScreen" in schemes else (schemes[0] if schemes else ""))')"
  [[ -n "$scheme" ]] || fail "No scheme found in macos/QuickScreen.xcodeproj"

  local xcode_out
  xcode_out="$(xcodebuild \
    -project QuickScreen.xcodeproj \
    -scheme "$scheme" \
    -configuration Debug \
    -destination "platform=macOS" \
    CODE_SIGNING_ALLOWED=NO \
    build 2>&1 | tee /dev/stderr)"
  check_no_deployment_target_warning "verify_macos (xcodebuild)" "$xcode_out"
  popd >/dev/null

  require_file "$ROOT_DIR/macos/Resources/Info.plist"
  for key in NSScreenCaptureUsageDescription NSAudioCaptureUsageDescription NSLocalNetworkUsageDescription NSBonjourServices _quickscreen._tcp; do
    grep -q "$key" "$ROOT_DIR/macos/Resources/Info.plist" || fail "macos/Resources/Info.plist missing required key/value: $key"
  done

  echo "[PASS] macos/: ${MACOS_TEST_COUNT} Swift tests passed (incl. ${MACOS_REGRESSION_COUNT} testReview* + ${MACOS_RECHECK_COUNT} testRecheck* regressions); swift build, xcodebuild (${scheme}) & Info.plist keys verified (0 deployment-target warnings)."
}

verify_e2e() {
  log_section "4. Protocol/TLS Loopback & Cross-Platform Consistency Checks"

  # Verify Quick-Connect Code vector "000-5CC" (192.168.1.88:9870) across all 3 platforms
  grep -rn "000-5CC" "$ROOT_DIR/core" >/dev/null || fail "Vector 000-5CC missing in core/"
  grep -rn "000-5CC" "$ROOT_DIR/android-tv" >/dev/null || fail "Vector 000-5CC missing in android-tv/"
  grep -rn "000-5CC" "$ROOT_DIR/macos" >/dev/null || fail "Vector 000-5CC missing in macos/"

  # Verify default port sync in protocol spec
  grep -q "9870" "$ROOT_DIR/docs/03-protocol-and-api-spec.md" || fail "Default port 9870 not synced in docs/03-protocol-and-api-spec.md"
  grep -q "9871" "$ROOT_DIR/docs/03-protocol-and-api-spec.md" || fail "Default port 9871 not synced in docs/03-protocol-and-api-spec.md"

  # Verify Swift -> Rust FFI linkage artifact references
  grep -rn "quickscreen_core" "$ROOT_DIR/macos" >/dev/null || fail "Swift <-> Rust quickscreen_core FFI reference missing in macos/"

  # Mandatory cross-process protocol/TLS loopback interop script — fail loudly if missing or non-executable
  local interop_script="$ROOT_DIR/scripts/e2e-interop.sh"
  if [[ ! -f "$interop_script" ]]; then
    fail "Required interop script missing: $interop_script"
  fi
  if [[ ! -x "$interop_script" ]]; then
    fail "Required interop script is not executable: $interop_script"
  fi

  "$interop_script"
  PROTOCOL_LOOPBACK_STATUS="PASSED (Rust dylib TLS/wire loopback + JNI C++ syntax)"
  echo "[PASS] Protocol/TLS loopback & cross-platform consistency checks passed."
}

verify_emulator() {
  log_section "5. Live Android TV Emulator Multi-Stage E2E Check"
  local adb_bin
  adb_bin="$(command -v adb || echo "/opt/homebrew/bin/adb")"
  [[ -x "$adb_bin" ]] || fail "adb not found for --emulator verification"

  local serial
  if "$adb_bin" devices | grep -qE '^emulator-5554[[:space:]]+device$'; then
    serial="emulator-5554"
  else
    serial="$("$adb_bin" devices | awk '$1 ~ /^emulator-[0-9]+$/ && $2 == "device" { print $1; exit }')"
  fi
  [[ -n "$serial" ]] || fail "No running Android TV emulator detected via adb devices"

  local ffmpeg_bin
  ffmpeg_bin="$(command -v ffmpeg || echo "/opt/homebrew/bin/ffmpeg")"
  [[ -x "$ffmpeg_bin" ]] || fail "ffmpeg not found for live emulator H.264/HEVC E2E verification"

  local dylib_path="$ROOT_DIR/core/target/release/libquickscreen_core.dylib"
  require_file "$dylib_path"

  # Request separate loopback ports so a local relay or a second emulator can keep running.
  local web_forward control_forward airplay_forward
  airplay_forward="$("$adb_bin" -s "$serial" forward tcp:0 tcp:5000)"
  web_forward="$("$adb_bin" -s "$serial" forward tcp:0 tcp:9980)"
  control_forward="$("$adb_bin" -s "$serial" forward tcp:0 tcp:9870)"
  python3 - "$adb_bin" "$serial" "$ffmpeg_bin" "$dylib_path" "$web_forward" "$control_forward" "$airplay_forward" "$ROOT_DIR/scripts/test-airplay-discovery.py" <<'PY'
import base64
import ctypes
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request

adb_bin, serial, ffmpeg_bin, dylib_path = sys.argv[1:5]
import atexit
web_forward, control_forward, airplay_forward = map(int, sys.argv[5:8])
for local_port in (web_forward, control_forward, airplay_forward):
    atexit.register(subprocess.run, [adb_bin, "-s", serial, "forward", "--remove", f"tcp:{local_port}"])
BASE_URL = f"http://127.0.0.1:{web_forward}"
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def adb(*args, input_bytes=None, check=True):
    return subprocess.run(
        [adb_bin, "-s", serial, *args],
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=check,
    )


def http_json(method, path, body=None, headers=None, timeout=5.0):
    req_headers = dict(headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        req_headers["Content-Type"] = "application/json"
    req = urllib.request.Request(BASE_URL + path, data=data, headers=req_headers, method=method)
    try:
        with OPENER.open(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, (json.loads(raw) if raw.strip() else {})
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw) if raw.strip() else {}
        except Exception:
            parsed = {"raw": raw}
        return e.code, parsed


def wait_for_bootstrap(predicate, timeout_sec=15.0, desc="bootstrap condition"):
    deadline = time.monotonic() + timeout_sec
    last = None
    while time.monotonic() < deadline:
        try:
            code, data = http_json("GET", "/api/v1/bootstrap", timeout=2.0)
            if code == 200:
                last = {k: data.get(k) for k in ("cast_state", "app_in_foreground", "has_first_frame")}
                if predicate(data):
                    return data
        except Exception as exc:
            last = str(exc)
        time.sleep(0.25)
    raise AssertionError(f"Timed out waiting for {desc}; last={last}")


# Load Rust libquickscreen_core.dylib FFI bindings
class QsSenderConnectParams(ctypes.Structure):
    _fields_ = [
        ("host_ip", ctypes.c_char_p),
        ("tcp_port", ctypes.c_uint16),
        ("_pad0", ctypes.c_uint16),
        ("client_id", ctypes.c_char_p),
        ("client_name", ctypes.c_char_p),
        ("desired_mode", ctypes.c_char_p),
        ("width", ctypes.c_uint32),
        ("height", ctypes.c_uint32),
        ("fps", ctypes.c_uint32),
        ("audio_enabled", ctypes.c_uint8),
        ("force_tcp_fallback", ctypes.c_uint8),
        ("_pad1", ctypes.c_uint16),
        ("supported_codecs_csv", ctypes.c_char_p),
        ("pin_or_null", ctypes.c_char_p),
        ("expected_cert_sha256_or_null", ctypes.c_char_p),
        ("connect_timeout_ms", ctypes.c_uint32),
    ]


class QsConnectResult(ctypes.Structure):
    _fields_ = [
        ("status", ctypes.c_int32),
        ("transport_mode", ctypes.c_uint32),
        ("udp_media_port", ctypes.c_uint16),
        ("_pad0", ctypes.c_uint16),
        ("initial_bitrate_kbps", ctypes.c_uint32),
        ("grace_period_sec", ctypes.c_uint32),
        ("selected_codec", ctypes.c_char * 32),
        ("session_id", ctypes.c_char * 64),
        ("session_token", ctypes.c_char * 128),
        ("challenge_nonce", ctypes.c_char * 64),
        ("current_caster", ctypes.c_char * 128),
        ("server_cert_sha256", ctypes.c_char * 80),
    ]


lib = ctypes.CDLL(dylib_path)
lib.qs_sender_connect_ex.argtypes = [ctypes.POINTER(QsSenderConnectParams), ctypes.POINTER(QsConnectResult)]
lib.qs_sender_connect_ex.restype = ctypes.c_void_p
lib.qs_sender_send_video.argtypes = [
    ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32,
    ctypes.c_uint8, ctypes.c_uint8, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t,
]
lib.qs_sender_send_video.restype = ctypes.c_int32
lib.qs_sender_poll_event.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t]
lib.qs_sender_poll_event.restype = ctypes.c_int32
lib.qs_sender_drop_abruptly.argtypes = [ctypes.c_void_p]
lib.qs_sender_drop_abruptly.restype = None
lib.qs_sender_disconnect.argtypes = [ctypes.c_void_p]
lib.qs_sender_disconnect.restype = None


def split_annex_b_nals(bitstream: bytes):
    nals = []
    n = len(bitstream)
    i = 0
    starts = []
    while i < n - 3:
        if bitstream[i] == 0 and bitstream[i + 1] == 0:
            if bitstream[i + 2] == 1:
                starts.append((i, 3))
                i += 3
                continue
            if i + 3 < n and bitstream[i + 2] == 0 and bitstream[i + 3] == 1:
                starts.append((i, 4))
                i += 4
                continue
        i += 1
    for idx, (pos, sc_len) in enumerate(starts):
        end = starts[idx + 1][0] if idx + 1 < len(starts) else n
        nal_body = bitstream[pos + sc_len : end]
        if nal_body:
            nals.append(b"\x00\x00\x00\x01" + nal_body)
    return nals


def build_synthetic_stream(codec: str):
    if codec == "h264":
        cmd = [
            ffmpeg_bin, "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=1",
            "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency",
            "-profile:v", "baseline", "-g", "15", "-bf", "0",
            "-f", "h264", "pipe:1",
        ]
    elif codec == "h265":
        cmd = [
            ffmpeg_bin, "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30:duration=1",
            "-c:v", "libx265", "-preset", "ultrafast",
            "-x265-params", "keyint=15:min-keyint=15:bframes=0:repeat-headers=1:log-level=none",
            "-f", "hevc", "pipe:1",
        ]
    else:
        raise ValueError(codec)

    raw = subprocess.check_output(cmd)
    nals = split_annex_b_nals(raw)
    csd_chunks = []
    frames = []  # list of (is_keyframe, payload_bytes)
    for nal in nals:
        hdr_byte = nal[4]
        if codec == "h264":
            nal_type = hdr_byte & 0x1F
            if nal_type in (7, 8):
                csd_chunks.append(nal)
            elif nal_type == 5:
                frames.append((True, nal))
            elif nal_type == 1:
                frames.append((False, nal))
        else:
            nal_type = (hdr_byte >> 1) & 0x3F
            if nal_type in (32, 33, 34):
                csd_chunks.append(nal)
            elif 16 <= nal_type <= 21:
                frames.append((True, nal))
            elif 0 <= nal_type <= 9:
                frames.append((False, nal))

    # Deduplicate initial CSD set preserving order (SPS+PPS or VPS+SPS+PPS)
    unique_csd = []
    for chunk in csd_chunks:
        if chunk not in unique_csd:
            unique_csd.append(chunk)
    csd = b"".join(unique_csd)
    assert csd and frames, f"Failed to synthesize {codec} stream (csd={len(csd)}, frames={len(frames)})"
    return csd, frames


def send_video_buf(sender, frame_id, pts_ms, is_key, is_csd, payload: bytes):
    arr = (ctypes.c_uint8 * len(payload)).from_buffer_copy(payload)
    rc = lib.qs_sender_send_video(sender, frame_id, pts_ms, 1 if is_key else 0, 1 if is_csd else 0, arr, len(payload))
    assert rc == 0, f"qs_sender_send_video failed with rc={rc}"


def connect_sender(client_name: str, codecs_csv: str, retries: int = 8):
    params = QsSenderConnectParams(
        host_ip=b"127.0.0.1",
        tcp_port=control_forward,
        _pad0=0,
        client_id=b"verify-e2e-sender",
        client_name=client_name.encode("utf-8"),
        desired_mode=b"mirror",
        width=1280,
        height=720,
        fps=30,
        audio_enabled=0,
        force_tcp_fallback=1,
        _pad1=0,
        supported_codecs_csv=codecs_csv.encode("utf-8"),
        pin_or_null=None,
        expected_cert_sha256_or_null=None,
        connect_timeout_ms=5000,
    )
    last_res = None
    for attempt in range(retries):
        res = QsConnectResult()
        sender = lib.qs_sender_connect_ex(ctypes.byref(params), ctypes.byref(res))
        if sender and res.status == 0:
            return sender, res
        last_res = res
        if res.status in (-8, -9) and attempt + 1 < retries:
            time.sleep(0.5)
            continue
        break
    raise AssertionError(f"qs_sender_connect_ex failed: status={last_res.status}, codec={last_res.selected_codec}")


def stream_until_first_frame(sender, csd: bytes, frames, max_frames=150):
    frame_id = 1
    pts_ms = 0
    send_video_buf(sender, frame_id, pts_ms, False, True, csd)
    frame_id += 1

    ev_buf = ctypes.create_string_buffer(2048)
    first_frame_seen = False
    for idx in range(max_frames):
        is_key, payload = frames[idx % len(frames)]
        if is_key and idx > 0:
            send_video_buf(sender, frame_id, pts_ms, False, True, csd)
            frame_id += 1
        send_video_buf(sender, frame_id, pts_ms, is_key, False, payload)
        frame_id += 1
        pts_ms += 33

        # Drain force_idr requests without blocking
        while lib.qs_sender_poll_event(sender, 0, ev_buf, 2048) == 1:
            ev = json.loads(ev_buf.value.decode("utf-8"))
            if ev.get("type") == "force_idr":
                send_video_buf(sender, frame_id, pts_ms, False, True, csd)
                frame_id += 1
                key_payload = next(p for k, p in frames if k)
                send_video_buf(sender, frame_id, pts_ms, True, False, key_payload)
                frame_id += 1

        if idx >= 4 and idx % 3 == 0:
            code, boot = http_json("GET", "/api/v1/bootstrap", timeout=2.0)
            if code == 200 and boot.get("cast_state") == "CASTING_QSD" and boot.get("has_first_frame") is True:
                first_frame_seen = True
                break
        time.sleep(0.03)

    code, boot = http_json("GET", "/api/v1/bootstrap", timeout=2.0)
    assert not boot.get("active_caster"), "public bootstrap exposed a sender identity"
    assert code == 200 and first_frame_seen, (
        f"Expected cast_state=='CASTING_QSD' and has_first_frame==True, got state={boot.get('cast_state')}"
    )
    return boot


def write_app_file(rel_path: str, content: bytes):
    b64 = base64.b64encode(content).decode("ascii")
    remote_cmd = f"run-as com.quickscreen.tv sh -c 'printf %s \"{b64}\" | base64 -d > {rel_path}'"
    adb("shell", remote_cmd)


# --- Stage 1: Foreground MainActivity & Bootstrap Check ---
print("[Stage 1] Ensuring MainActivity is foregrounded & bootstrap reports app_in_foreground == true...")
adb("shell", "input", "keyevent", "KEYCODE_WAKEUP", check=False)
adb("shell", "am", "start", "-n", "com.quickscreen.tv/.MainActivity", check=False)
boot = wait_for_bootstrap(lambda b: b.get("app_in_foreground") is True, timeout_sec=15.0, desc="app_in_foreground==true")
if boot.get("cast_state") != "IDLE":
    http_json("POST", "/api/v1/session/disconnect")
    boot = wait_for_bootstrap(lambda b: b.get("cast_state") == "IDLE" and b.get("app_in_foreground") is True, timeout_sec=8.0, desc="IDLE")
assert boot.get("app_in_foreground") is True, f"Expected app_in_foreground==True"
print(f"  OK: state={boot.get('cast_state')} app_in_foreground={boot.get('app_in_foreground')}")

# --- Stage 2: Managed Pairing Enforcement (403 without approval) + Guaranteed Clean Restore ---
print("[Stage 2] Verifying Managed Pairing enforcement (HTTP 403 unapproved) + clean config restore...")
orig_cfg = adb("shell", "run-as", "com.quickscreen.tv", "cat", "files/config.json").stdout
assert orig_cfg.strip(), "Failed to back up files/config.json via adb run-as"
orig_bak_proc = adb("shell", "run-as", "com.quickscreen.tv", "cat", "files/config.json.bak", check=False)
orig_bak = orig_bak_proc.stdout if orig_bak_proc.returncode == 0 and orig_bak_proc.stdout.strip() else None

# Ensure backup itself has managed_pairing_required == false so restore never leaves TV locked
parsed_orig = json.loads(orig_cfg.decode("utf-8"))
if parsed_orig.get("security", {}).get("managed_pairing_required"):
    parsed_orig["security"]["managed_pairing_required"] = False
    orig_cfg = json.dumps(parsed_orig, indent=4, ensure_ascii=False).encode("utf-8")
    # If TV was already left locked from an interrupted run, reset to family mode first
    write_app_file("files/config.json", orig_cfg)
    write_app_file("files/config.json.bak", orig_cfg)
    adb("shell", "am", "force-stop", "com.quickscreen.tv", check=False)
    time.sleep(0.5)
    adb("shell", "am", "start", "-n", "com.quickscreen.tv/.MainActivity", check=False)
    boot = wait_for_bootstrap(
        lambda b: b.get("managed_pairing_required") is False and b.get("app_in_foreground") is True and b.get("cast_state") == "IDLE",
        timeout_sec=15.0,
        desc="pre-Stage-2 clean family mode",
    )

orig_room_name = boot.get("room_name")
try:
    code, patched = http_json("PATCH", "/api/v1/config", body={"security": {"managed_pairing_required": True}})
    assert code == 200, f"Failed to enable managed_pairing_required: HTTP {code} {patched}"
    wait_for_bootstrap(lambda b: b.get("managed_pairing_required") is True, timeout_sec=5.0, desc="managed_pairing_required==true")

    code403, err_body = http_json("PATCH", "/api/v1/config", body={"room": {"room_name": "Should-Fail-Unapproved"}})
    assert code403 == 403, f"Expected HTTP 403 for unapproved PATCH in managed mode, got HTTP {code403}: {err_body}"

    _, boot_after_403 = http_json("GET", "/api/v1/bootstrap")
    assert boot_after_403.get("room_name") == orig_room_name, (
        f"Unapproved PATCH mutated room_name"
    )
    print(f"  OK: unapproved PATCH returned HTTP 403; room_name preserved.")
finally:
    # Always restore original config.json and restart app cleanly
    write_app_file("files/config.json", orig_cfg)
    if orig_bak is not None:
        parsed_bak = json.loads(orig_bak.decode("utf-8"))
        if parsed_bak.get("security", {}).get("managed_pairing_required"):
            write_app_file("files/config.json.bak", orig_cfg)
        else:
            write_app_file("files/config.json.bak", orig_bak)
    else:
        write_app_file("files/config.json.bak", orig_cfg)
    adb("shell", "am", "force-stop", "com.quickscreen.tv", check=False)
    time.sleep(0.5)
    adb("shell", "am", "start", "-n", "com.quickscreen.tv/.MainActivity", check=False)
    restored = wait_for_bootstrap(
        lambda b: b.get("managed_pairing_required") is False and b.get("app_in_foreground") is True and b.get("cast_state") == "IDLE",
        timeout_sec=15.0,
        desc="restored family mode & foreground IDLE",
    )
    time.sleep(1.0)
    print(f"  OK: restored config cleanly (managed_pairing_required={restored.get('managed_pairing_required')}, app_in_foreground={restored.get('app_in_foreground')}).")

subprocess.run([sys.executable, sys.argv[8], "127.0.0.1", str(airplay_forward)], check=True)

# Validate actual negotiation against the advertised hardware capabilities.
h264_csd, h264_frames = build_synthetic_stream("h264")
codecs = restored.get("supported_codecs", [])
assert "h264" in codecs, f"Expected H.264 support, got {codecs}"

# --- Stage 3 & 4: H.264 Stream -> first frame -> Admin Disconnect -> terminated_by_host (NOT connection_lost) ---
print("[Stage 3a & 4] Streaming synthetic H.264 Annex B -> verifying has_first_frame & admin disconnect terminated_by_host...")
sender_h264, res_h264 = connect_sender("Verifier-H264", "h264")
try:
    assert res_h264.selected_codec.decode() == "h264", f"Expected h264, got {res_h264.selected_codec}"
    boot_h264 = stream_until_first_frame(sender_h264, h264_csd, h264_frames)
    print(f"  OK (H.264): cast_state={boot_h264.get('cast_state')} has_first_frame={boot_h264.get('has_first_frame')}")

    code, disc = http_json("POST", "/api/v1/session/disconnect")
    assert code == 200, f"POST /api/v1/session/disconnect failed: HTTP {code} {disc}"

    ev_buf = ctypes.create_string_buffer(2048)
    saw_terminated = False
    saw_connection_lost = False
    deadline = time.monotonic() + 4.0
    while time.monotonic() < deadline:
        rc = lib.qs_sender_poll_event(sender_h264, 500, ev_buf, 2048)
        if rc == 1:
            ev = json.loads(ev_buf.value.decode("utf-8"))
            ev_type = ev.get("type")
            if ev_type == "terminated_by_host":
                saw_terminated = True
                # Give a short window to ensure connection_lost does NOT follow
                rc2 = lib.qs_sender_poll_event(sender_h264, 300, ev_buf, 2048)
                if rc2 == 1:
                    ev2 = json.loads(ev_buf.value.decode("utf-8"))
                    if ev2.get("type") == "connection_lost":
                        saw_connection_lost = True
                break
            if ev_type == "connection_lost":
                saw_connection_lost = True
                break
    assert saw_terminated and not saw_connection_lost, (
        f"Expected terminated_by_host without connection_lost, got saw_terminated={saw_terminated}, saw_connection_lost={saw_connection_lost}"
    )
    boot_idle = wait_for_bootstrap(lambda b: b.get("cast_state") == "IDLE", timeout_sec=5.0, desc="IDLE after admin disconnect")
    print(f"  OK (Stage 4): sender received terminated_by_host (0 connection_lost); TV state={boot_idle.get('cast_state')}")
finally:
    lib.qs_sender_disconnect(sender_h264)

# --- Stage 3b: HEVC Stream -> CASTING_QSD + has_first_frame == true ---
expected_codec = "h265" if "h265" in codecs else "h264"
print(f"[Stage 3b] Offering HEVC/H.264. Advertised codecs={codecs}, expecting {expected_codec}.")
csd, frames = build_synthetic_stream(expected_codec)
sender_hevc, res_hevc = connect_sender("Verifier-HEVC", "h265,h264")
try:
    assert res_hevc.selected_codec.decode() == expected_codec, f"Expected {expected_codec}, got {res_hevc.selected_codec}"
    boot_hevc = stream_until_first_frame(sender_hevc, csd, frames)
    print(f"  OK ({expected_codec}): cast_state={boot_hevc.get('cast_state')} has_first_frame={boot_hevc.get('has_first_frame')}")
finally:
    lib.qs_sender_disconnect(sender_hevc)
wait_for_bootstrap(lambda b: b.get("cast_state") == "IDLE", timeout_sec=5.0, desc="IDLE after HEVC disconnect")

# --- Stage 5: Abrupt Drop -> RECONNECT_GRACE Countdown Strictly Decreases -> Clean Up ---
print("[Stage 5] Starting H.264 session -> qs_sender_drop_abruptly -> verifying RECONNECT_GRACE countdown decreases...")
sender_grace, _ = connect_sender("Verifier-Grace", "h264")
dropped = False
try:
    stream_until_first_frame(sender_grace, h264_csd, h264_frames)
    lib.qs_sender_drop_abruptly(sender_grace)
    dropped = True

    grace_samples = []
    start_t = time.monotonic()
    while time.monotonic() - start_t < 4.5:
        code, b = http_json("GET", "/api/v1/bootstrap", timeout=2.0)
        if code == 200 and b.get("cast_state") == "RECONNECT_GRACE":
            rem = b.get("grace_remaining_sec")
            if isinstance(rem, int):
                grace_samples.append((round(time.monotonic() - start_t, 2), rem))
        time.sleep(0.5)

    assert len(grace_samples) >= 2, f"Expected >=2 RECONNECT_GRACE samples, got {grace_samples}"
    first_rem = grace_samples[0][1]
    last_rem = grace_samples[-1][1]
    assert first_rem <= 15 and last_rem <= 12 and last_rem < first_rem, (
        f"Expected grace_remaining_sec to strictly decrease from <=15 to <=12, got samples={grace_samples}"
    )
    print(f"  OK (Stage 5): RECONNECT_GRACE countdown progressed: {grace_samples[0]} -> {grace_samples[-1]}")
finally:
    if not dropped:
        lib.qs_sender_disconnect(sender_grace)
    http_json("POST", "/api/v1/session/disconnect")
    wait_for_bootstrap(lambda b: b.get("cast_state") == "IDLE", timeout_sec=5.0, desc="IDLE cleanup after grace check")

print("[PASS] All 5 live emulator E2E stages passed cleanly.")
PY

  LIVE_EMULATOR_E2E_STATUS="PASSED (5-stage live E2E: foreground, managed-pairing 403, AirPlay probes, negotiated codec first-frame, terminated_by_host, RECONNECT_GRACE countdown)"
}

[[ "$RUN_CORE" -eq 1 ]] && verify_core
[[ "$RUN_ANDROID" -eq 1 ]] && verify_android
[[ "$RUN_MACOS" -eq 1 ]] && verify_macos
[[ "$RUN_E2E" -eq 1 ]] && verify_e2e
[[ "$RUN_EMULATOR" -eq 1 ]] && verify_emulator

log_section "QuickScreen Verification Summary"
printf "  %-36s : %s\n" "Protocol/TLS Loopback" "$PROTOCOL_LOOPBACK_STATUS"
printf "  %-36s : Rust=%s, Android=%s (recheck=%s), WebAdmin=%s, macOS=%s (review=%s, recheck=%s)\n" \
  "Unit & Regression Tests" \
  "$CORE_TEST_COUNT" "$ANDROID_TEST_COUNT" "$ANDROID_RECHECK_COUNT" "$WEB_ADMIN_TEST_COUNT" "$MACOS_TEST_COUNT" "$MACOS_REGRESSION_COUNT" "$MACOS_RECHECK_COUNT"
printf "  %-36s : %s\n" "Android Lint & APK" "$ANDROID_LINT_APK_STATUS"
printf "  %-36s : %s\n" "Live Emulator E2E" "$LIVE_EMULATOR_E2E_STATUS"
printf "  %-36s : %s\n" "Pending Physical Hardware Checklist" "$HARDWARE_CHECKLIST_STATUS"
printf "========================================================================\n"
