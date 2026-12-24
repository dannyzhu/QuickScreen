#!/usr/bin/env python3
"""Exercise Web HDR off/on without remote input on an idle UHD TV.

Requires an active HDR wallpaper, a closed drawer, readable SurfaceFlinger
layers and a Web API without a password. Only patches hdr_enabled.
"""
import argparse
import json
import re
import subprocess
import time
import urllib.request

from check_tv_composition import UHD, inspect_layers


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-s", "--serial", required=True)
    parser.add_argument("--web-port", type=int, default=9980)
    args = parser.parse_args()

    def adb(*cmd):
        return subprocess.check_output(
            ["adb", "-s", args.serial, *cmd], timeout=10, text=True, errors="replace"
        ).strip()

    package = adb("shell", "dumpsys", "package", "com.quickscreen.tv")
    uid = re.search(r"\b(?:appId|userId)=(\d+)\b", package)
    if not uid:
        parser.error("QuickScreen UID unavailable")

    def layers():
        result = inspect_layers(adb("shell", "dumpsys", "SurfaceFlinger"), int(uid[1]))
        return {layer.number for layer in result.layers if layer.buffer == UHD}

    http = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    port = adb("forward", "tcp:0", f"tcp:{args.web_port}")

    def api(path, enabled=None):
        data = None if enabled is None else json.dumps({"wallpapers": {"hdr_enabled": enabled}}).encode()
        request = urllib.request.Request(
            f"http://127.0.0.1:{port}/api/v1/{path}", data=data,
            headers={"Content-Type": "application/json"}, method="GET" if data is None else "PATCH",
        )
        with http.open(request, timeout=5) as response:
            return json.load(response)

    def wait_for_layer(previous, label):
        start = time.monotonic()
        while time.monotonic() - start < 5:
            time.sleep(0.25)
            current = layers()
            if current and current.isdisjoint(previous):
                print(f"{label} UHD layer {current} after {time.monotonic() - start:.2f}s")
                return current
        raise RuntimeError(f"{label} UHD layer missing after 5 seconds")

    try:
        status = api("bootstrap")
        config = api("config")["config"]["wallpapers"]
        if status["cast_state"] != "IDLE" or not status["app_in_foreground"]:
            parser.error("QuickScreen must be in foreground and idle")
        original = layers()
        logs = adb("logcat", "-d", "--pid=" + adb("shell", "pidof", "com.quickscreen.tv"),
                   "-s", "QuickScreenDisplay")
        frames = [line for line in logs.splitlines() if "Wallpaper GLES" in line or "Standby frame" in line]
        if not config["hdr_enabled"] or not original or not frames or "3840x2160 HDR" not in frames[-1]:
            parser.error("Start with an active UHD HDR wallpaper")
        previous = original
        try:
            changed = api("config", False)["config"]["wallpapers"]
            if changed != dict(config, hdr_enabled=False):
                raise RuntimeError("Unexpected wallpaper settings after PATCH")
            previous = wait_for_layer(original, "SDR")
        finally:
            api("config", True)
            if api("config")["config"]["wallpapers"] != config:
                raise RuntimeError("Wallpaper settings were not restored")
            wait_for_layer(previous, "HDR restored")
    finally:
        adb("forward", "--remove", f"tcp:{port}")


if __name__ == "__main__":
    main()
