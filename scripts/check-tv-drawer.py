#!/usr/bin/env python3
"""D-pad regression on an idle TV emulator with QuickScreen in front and the drawer closed."""
import argparse
import re
import struct
import subprocess
import time
import xml.etree.ElementTree as ET

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("serial", help="emulator-NNNN")
args = parser.parse_args()
if not re.fullmatch(r"emulator-\d+", args.serial):
    parser.error("Use a TV emulator to avoid sending keys to a physical TV")


def adb(*cmd):
    return subprocess.check_output(["adb", "-s", args.serial, *cmd], timeout=18)


def keys(*codes):
    assert b"com.quickscreen.tv" in adb("shell", "dumpsys window | grep mCurrentFocus")
    adb("shell", "input", "keyevent", *map(str, codes))
    time.sleep(.85)


def bounds(node):
    return tuple(map(int, re.findall(r"-?\d+", node.get("bounds"))))


def check(label, top=False):
    raw = adb("exec-out", "uiautomator", "dump", "/dev/tty")
    nodes = list(ET.fromstring(raw[:raw.index(b"</hierarchy>") + 12]).iter("node"))
    focused = [n for n in nodes if n.get("focused") == "true"]
    assert len(focused) == 1, "Expected exactly one focused row"
    assert label in "".join(n.get("text") for n in focused[0].iter("node")), label
    screen = adb("exec-out", "screencap")
    width, height, fmt = struct.unpack_from("<III", screen)
    header = len(screen) - width * height * 4
    assert header in (12, 16) and fmt in (1, 2)
    left, y, right, bottom = bounds(focused[0])
    assert .25 < (right - left) / width < .37 and 0 < y < bottom < height, "Row size or clipping"
    assert any("运维面板" in n.get("text") and bounds(n)[1] >= height * .025 for n in nodes), "Title clipped"
    if top:
        assert any("局域网 IP" in n.get("text") for n in nodes), "Network details hidden"
    # Sample the middle of each row, ignoring isolated bright glyphs, borders and switches.
    for n in nodes:
        x1, y1, x2, y2 = bounds(n)
        if n.get("focusable") != "true" or x1 != left or x2 != right or y2 - y1 < 30:
            continue
        offset = header + 4 * (width * ((y1 + y2) // 2) + x1)
        pixels = [screen[offset + 4*x:offset + 4*x + 3] for x in range(12, x2 - x1 - 12, 5)]
        blue = sum(b > 165 and b - r > 85 and g > 60 for r, g, b in pixels) / len(pixels)
        assert (blue > .48) == (n is focused[0]), "Focus highlight missing or ambiguous"
    print("PASS", label, bounds(focused[0]), flush=True)


keys(82)
try:
    check("二维码", top=True)
    keys(20)
    check("重置")
    keys(20)
    check("开机自动启动")
    keys(*([20] * 15))
    check("关闭面板")
    keys(*([19] * 15))
    check("二维码", top=True)
    keys(4)
    keys(82)
    check("二维码", top=True)
finally:
    keys(4)
