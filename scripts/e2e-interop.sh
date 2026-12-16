#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.2}"
export NO_PROXY="${NO_PROXY:-127.0.0.1,localhost,::1,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12}"
export no_proxy="${NO_PROXY}"

echo "--- E2E Check 1: Rust quickscreen-core dylib live TLS 1.3 wire-protocol & cross-platform vector parity ---"
python3 - "$ROOT_DIR" <<'PY'
import ctypes
import hashlib
import hmac
import json
import socket
import ssl
import struct
import sys

root = sys.argv[1]
lib_path = f"{root}/core/target/release/libquickscreen_core.dylib"
lib = ctypes.CDLL(lib_path)

class QsMediaFrame(ctypes.Structure):
    _fields_ = [
        ("pkt_type", ctypes.c_uint8),
        ("is_keyframe", ctypes.c_uint8),
        ("is_codec_config", ctypes.c_uint8),
        ("_reserved", ctypes.c_uint8),
        ("frame_id", ctypes.c_uint32),
        ("pts_ms", ctypes.c_uint32),
        ("data", ctypes.POINTER(ctypes.c_uint8)),
        ("data_len", ctypes.c_size_t),
    ]

lib.qs_quick_code_encode.argtypes = [ctypes.c_char_p, ctypes.c_uint16, ctypes.c_char_p, ctypes.c_size_t]
lib.qs_quick_code_encode.restype = ctypes.c_int32
lib.qs_quick_code_decode.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_uint16)]
lib.qs_quick_code_decode.restype = ctypes.c_int32
lib.qs_compute_pin_hmac.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t]
lib.qs_compute_pin_hmac.restype = ctypes.c_int32
lib.qs_receiver_start.argtypes = [
    ctypes.c_char_p, ctypes.c_uint16, ctypes.c_uint16, ctypes.c_char_p,
    ctypes.c_uint8, ctypes.POINTER(ctypes.c_uint16), ctypes.POINTER(ctypes.c_uint16)
]
lib.qs_receiver_start.restype = ctypes.c_void_p
lib.qs_receiver_get_cert_sha256.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
lib.qs_receiver_get_cert_sha256.restype = ctypes.c_int32
lib.qs_receiver_poll_event.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t]
lib.qs_receiver_poll_event.restype = ctypes.c_int32
lib.qs_receiver_poll_video_frame.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(QsMediaFrame)]
lib.qs_receiver_poll_video_frame.restype = ctypes.c_int32
lib.qs_receiver_force_disconnect.argtypes = [ctypes.c_void_p]
lib.qs_receiver_force_disconnect.restype = ctypes.c_int32
lib.qs_receiver_stop.argtypes = [ctypes.c_void_p]
lib.qs_bytes_free.argtypes = [ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t]

# 1. Cross-platform Quick-Connect Code parity ("000-5CC" <-> 192.168.1.88:9870)
code_buf = ctypes.create_string_buffer(16)
assert lib.qs_quick_code_encode(b"192.168.1.88", 9870, code_buf, 16) == 0
assert code_buf.value == b"000-5CC", f"Unexpected code: {code_buf.value}"

ip_buf = ctypes.create_string_buffer(32)
out_port = ctypes.c_uint16(0)
assert lib.qs_quick_code_decode(b"000-5CC", ip_buf, 32, ctypes.byref(out_port)) == 0
assert ip_buf.value == b"192.168.1.88" and out_port.value == 9870

# 2. Cross-platform PIN HMAC-SHA256 parity across Rust, Kotlin (nonce-test-001) & Swift (nonce-test-123)
hex_buf = ctypes.create_string_buffer(128)
assert lib.qs_compute_pin_hmac(b"nonce-test-001", b"4829", hex_buf, 128) == 0
assert hex_buf.value.decode() == "49ef219c67cbb4a8284804fe9f0f407d8a5ea3b301b6cc02007b2131a319ca0b"
assert lib.qs_compute_pin_hmac(b"nonce-test-123", b"4829", hex_buf, 128) == 0
assert hex_buf.value.decode() == "9c63fb3bf70e89a0e47f70b25bbb907a3db6476ce5e787b1ae7fd50f4de49673"

# 3. Live localhost TLS 1.3 socket wire-protocol interop: raw external TLS 1.3 client <-> Rust ReceiverServer
tcp_port = ctypes.c_uint16(0)
udp_port = ctypes.c_uint16(0)
receiver = lib.qs_receiver_start(b"127.0.0.1", 0, 0, b"4829", 0, ctypes.byref(tcp_port), ctypes.byref(udp_port))
assert receiver, "qs_receiver_start failed"
assert tcp_port.value > 0 and udp_port.value > 0

cert_sha_buf = ctypes.create_string_buffer(128)
assert lib.qs_receiver_get_cert_sha256(receiver, cert_sha_buf, 128) == 0
expected_sha256 = cert_sha_buf.value.decode().lower()
assert len(expected_sha256) == 64, f"Unexpected cert sha256: {expected_sha256}"

def send_frame(sock, channel, payload):
    sock.sendall(struct.pack("!BBI", 0x24, channel, len(payload)) + payload)

def recv_exact(sock, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        assert chunk, "unexpected EOF"
        buf.extend(chunk)
    return bytes(buf)

def recv_frame(sock):
    hdr = recv_exact(sock, 6)
    magic, ch, length = struct.unpack("!BBI", hdr)
    assert magic == 0x24, f"bad magic {magic:#x}"
    return ch, recv_exact(sock, length)

tls_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
tls_ctx.minimum_version = ssl.TLSVersion.TLSv1_3
tls_ctx.maximum_version = ssl.TLSVersion.TLSv1_3
tls_ctx.check_hostname = False
tls_ctx.verify_mode = ssl.CERT_NONE

try:
    with socket.create_connection(("127.0.0.1", tcp_port.value), timeout=3.0) as raw_sock:
        with tls_ctx.wrap_socket(raw_sock, server_hostname="quickscreen.local") as sock:
            assert sock.version() == "TLSv1.3", f"Expected TLSv1.3, got {sock.version()}"
            der = sock.getpeercert(binary_form=True)
            assert der, "Missing server certificate DER"
            peer_sha256 = hashlib.sha256(der).hexdigest().lower()
            assert peer_sha256 == expected_sha256, f"TOFU fingerprint mismatch: {peer_sha256} != {expected_sha256}"

            hello = json.dumps({
                "type": "HELLO",
                "protocol_version": 1,
                "client_id": "e2e-wire-client",
                "client_name": "E2E Cross-Platform Verifier",
                "platform": "macos",
                "supported_codecs": ["h265", "h264"],
                "desired_mode": "extend",
                "width": 1920,
                "height": 1080,
                "fps": 60,
                "audio_enabled": True,
            }).encode()
            send_frame(sock, 0, hello)

            ch, raw = recv_frame(sock)
            assert ch == 0
            challenge = json.loads(raw.decode())
            assert challenge["type"] == "CHALLENGE" and challenge["pin_required"] is True

            pin_hmac = hmac.new(challenge["nonce"].encode(), b"4829", hashlib.sha256).hexdigest()
            send_frame(sock, 0, json.dumps({"type": "AUTH", "pin_hmac": pin_hmac}).encode())

            ch, raw = recv_frame(sock)
            welcome = json.loads(raw.decode())
            assert welcome["type"] == "WELCOME" and welcome["grace_period_sec"] == 15

            # Verify receiver lifecycle event queue delivers session_started
            ev_buf = ctypes.create_string_buffer(2048)
            assert lib.qs_receiver_poll_event(receiver, 2000, ev_buf, 2048) == 1
            ev = json.loads(ev_buf.value.decode())
            assert ev["type"] == "session_started"
            assert ev["client_name"] == "E2E Cross-Platform Verifier"
            assert ev["mode"] == "extend" and ev["width"] == 1920 and ev["height"] == 1080

            send_frame(sock, 0, json.dumps({"type": "START_STREAM", "transport": "tcp_fallback"}).encode())

            # Send a 16-byte Big-Endian 0xA1 video packet over TLS TCP fallback channel 1
            annex_b = b"\x00\x00\x00\x01\x65QuickScreenE2EFrame!"
            media_hdr = struct.pack("!BBBBHIIBB", 0xA1, 0x01, 0x01, 0x00, 1, 777, 1234, 0, 1)
            send_frame(sock, 1, media_hdr + annex_b)

            frame = QsMediaFrame()
            rc = lib.qs_receiver_poll_video_frame(receiver, 2000, ctypes.byref(frame))
            assert rc == 1, f"expected rc=1, got {rc}"
            assert frame.frame_id == 777 and frame.pts_ms == 1234 and frame.is_keyframe == 1 and frame.is_codec_config == 0
            got = bytes(ctypes.string_at(frame.data, frame.data_len))
            lib.qs_bytes_free(frame.data, frame.data_len)
            assert got == annex_b, f"payload mismatch: {got!r}"

            # Send a 306,001-byte (>255 fragments, 12-bit frag_hi) large 4K keyframe over channel 1
            big_payload = b"\x00\x00\x00\x01\x65" + (b"Q" * (306001 - 5))
            assert len(big_payload) == 306001
            frag_total = (len(big_payload) + 1200 - 1) // 1200
            assert frag_total == 256
            seq = 2
            for frag_idx in range(frag_total):
                chunk = big_payload[frag_idx * 1200 : (frag_idx + 1) * 1200]
                frag_hi = (((frag_idx >> 8) & 0x0F) << 4) | ((frag_total >> 8) & 0x0F)
                hdr = struct.pack("!BBBBHIIBB", 0xA1, 0x01, 0x01, frag_hi, seq & 0xFFFF, 778, 1250, frag_idx & 0xFF, frag_total & 0xFF)
                send_frame(sock, 1, hdr + chunk)
                seq += 1

            big_frame = QsMediaFrame()
            rc = lib.qs_receiver_poll_video_frame(receiver, 3000, ctypes.byref(big_frame))
            assert rc == 1, f"expected big frame rc=1, got {rc}"
            assert big_frame.frame_id == 778 and big_frame.data_len == 306001
            got_big = bytes(ctypes.string_at(big_frame.data, big_frame.data_len))
            lib.qs_bytes_free(big_frame.data, big_frame.data_len)
            assert got_big == big_payload, "306,001-byte reassembled payload mismatch"

            # Trigger force disconnect from receiver side and confirm BYE reaches sender
            assert lib.qs_receiver_force_disconnect(receiver) == 0
            ch, raw = recv_frame(sock)
            assert ch == 0
            bye = json.loads(raw.decode())
            assert bye["type"] == "BYE", f"Expected BYE on force_disconnect, got {bye}"
finally:
    lib.qs_receiver_stop(receiver)

print("[PASS] Rust dylib live TLS 1.3 TOFU handshake, PIN HMAC parity, receiver events, 306,001B 12-bit keyframe reassembly & force_disconnect verified.")
PY

echo "--- E2E Check 2: Android JNI C++ compilation check against core/include/quickscreen_core.h ---"
JAVA_HOME_DIR="$(/usr/libexec/java_home 2>/dev/null || true)"
if [[ -n "$JAVA_HOME_DIR" && -d "$JAVA_HOME_DIR/include" ]]; then
  clang++ -std=c++17 -Wall -Wextra -Werror \
    -DHAVE_QUICKSCREEN_CORE=1 \
    -I"$JAVA_HOME_DIR/include" \
    -I"$JAVA_HOME_DIR/include/darwin" \
    -I"$ROOT_DIR/core/include" \
    -include cstdio \
    -D'ANDROID_LOG_INFO=4' \
    -D'ANDROID_LOG_ERROR=6' \
    -D'__android_log_print(prio, tag, ...)=((void)(prio), (void)(tag), 0)' \
    -fsyntax-only \
    -x c++ - <<EOF
#define _ANDROID_LOG_H
$(sed '/#include <android\/log.h>/d' "$ROOT_DIR/android-tv/app/src/main/cpp/quickscreen_core_jni.cpp")
EOF
  echo "[PASS] android-tv quickscreen_core_jni.cpp compiles cleanly with -Wall -Wextra -Werror against core/include/quickscreen_core.h."
else
  echo "[SKIP] JAVA_HOME include headers not found; skipped JNI C++ syntax check."
fi
