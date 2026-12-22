#!/usr/bin/env python3
"""Replay one synthetic mirror GOP over the helper pipe, without a second IDR."""
import pathlib
import struct
import sys
import time


def event(kind, payload):
    sys.stdout.buffer.write(struct.pack(">cI", kind, len(payload)) + payload)
    sys.stdout.buffer.flush()


frames = pathlib.Path("probe.h264").read_bytes().split(b"\0\0\0\1\x09")[1:]
assert len(frames) == 30
event(b"N", b"\x03a=b")
event(b"D", b"\x03c=d")
event(b"R", b"50005")
assert sys.stdin.buffer.readline().strip() == b"Q"
event(b"K", b"")
for i, frame in enumerate(frames):
    # AirPlay delivers complete access units without the optional leading AUD.
    event(b"V", struct.pack(">IB", i * 1000 // 30, i == 0) + frame[1:])
    if i == 19:
        time.sleep(0.25)
    elif i > 19:
        time.sleep(1 / 30)
sys.stdin.buffer.read()
