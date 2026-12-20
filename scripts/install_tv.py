#!/usr/bin/env python3
"""Update an idle QuickScreen TV via ADB. Never open a TV installer dialog."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import urllib.request

PACKAGE = "com.quickscreen.tv"


def run(*args, timeout=8):
    return subprocess.run(args, text=True, capture_output=True, timeout=timeout,
                          check=True).stdout.strip()


def apk_version(apk):
    aapt = shutil.which("aapt")
    if not aapt:
        for base in (os.getenv("ANDROID_SDK_ROOT"), os.getenv("ANDROID_HOME"),
                     Path.home() / "Library/Android/sdk", "/opt/homebrew/share/android-commandlinetools"):
            if base:
                candidates = sorted(Path(base).glob("build-tools/*/aapt"))
                if candidates:
                    aapt = candidates[-1]
                    break
    if not aapt:
        raise RuntimeError("Android SDK 中未找到 aapt")
    line = run(aapt, "dump", "badging", apk).splitlines()[0]
    fields = dict(re.findall(r"(\w+)='([^']*)'", line))
    if fields.get("name") != PACKAGE:
        raise RuntimeError("APK 包名不匹配")
    return int(fields["versionCode"]), fields["versionName"]


def status(ip):
    request = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with request.open(f"http://{ip}:9980/api/v1/bootstrap", timeout=4) as response:
        info = json.load(response)
    if not info.get("device_id") or info.get("lan_ip") != ip:
        raise RuntimeError("设备标识或局域网地址不匹配")
    return info


def idle(info):
    return (info.get("cast_state") == "IDLE" and info.get("app_in_foreground") is True
            and info.get("has_first_frame") is False)


def connect(ip):
    devices = dict(re.findall(r"^(.+?)[ \t]+(device|offline|unauthorized)$", run("adb", "devices"), re.M))
    endpoint = re.escape(ip) + r":\d+"
    for serial, state in devices.items():
        if re.fullmatch(endpoint, serial) and state == "device":
            return serial
    ports = []
    try:
        ports = re.findall(r"_adb-tls-connect\._tcp\.?[ \t]+(" + endpoint + r")[ \t]*$",
                           run("adb", "mdns", "services"), re.M)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        pass
    # Live wireless transports can outlast their mDNS records. Match the actual
    # interface address, never the alias (which may also contain spaces).
    for serial, state in devices.items():
        if state != "device" or not serial.endswith("._adb-tls-connect._tcp"):
            continue
        try:
            addresses = run("adb", "-s", serial, "shell", "ip", "-o", "-4", "addr", "show")
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            continue
        if re.search(r"\binet\s+" + re.escape(ip) + r"/", addresses):
            return serial
    for serial in dict.fromkeys(ports + [ip + ":5555"]):
        if devices.get(serial) == "unauthorized":
            continue
        try:
            if devices.get(serial) == "offline":
                run("adb", "disconnect", serial)
            run("adb", "connect", serial)
            for _ in range(4):
                if re.search(r"^" + re.escape(serial) + r"\s+device$", run("adb", "devices"), re.M):
                    return serial
                time.sleep(0.35)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            continue
    return None


def update(ip, apk, version, check):
    code, name = version
    initial = status(ip)
    current = initial["app_version"]
    if not check and current == name:
        return f"{current} 已是目标版本，跳过"
    if not check and not idle(initial):
        raise RuntimeError("电视未在前台空闲，跳过")
    serial = connect(ip)
    if check:
        return f"{current}，{'可用 ADB' if serial else 'ADB 未就绪'}，{'空闲' if idle(initial) else '不可更新'}"
    if not serial:
        raise RuntimeError("ADB 未就绪，未启动交互式安装")
    adb = ("adb", "-s", serial)
    package = run(*adb, "shell", "dumpsys", "package", PACKAGE)
    installed = re.search(r"\bversionCode=(\d+)", package)
    if not installed or not re.search(r"\bversionName=" + re.escape(current) + r"\s*$", package, re.M):
        raise RuntimeError("ADB 与应用报告的版本不一致")
    if int(installed[1]) >= code:
        raise RuntimeError("已安装相同或更高版本，跳过")
    latest = status(ip)
    if (not idle(latest) or latest["device_id"] != initial["device_id"]
            or latest["app_version"] != current):
        raise RuntimeError("设备或投屏状态已改变，取消更新")
    if "Success" not in run(*adb, "install", "-r", apk, timeout=120):
        raise RuntimeError("安装未成功")
    run(*adb, "shell", "am", "start", "-n", PACKAGE + "/.MainActivity")
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            after = status(ip)
            if after["device_id"] == initial["device_id"] and after["app_version"] == name:
                return f"{current} → {name}，已验证"
        except (OSError, ValueError):
            pass
        time.sleep(1)
    raise RuntimeError("安装完成，未能核实重启后的版本")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="仅检查应用及 ADB 连接，不安装")
    parser.add_argument("apk", type=Path)
    parser.add_argument("hosts", nargs="+", type=ipaddress.IPv4Address)
    args = parser.parse_args()
    version = apk_version(args.apk)
    errors = 0
    for host in args.hosts:
        try:
            print(host, update(str(host), args.apk, version, args.check))
        except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as err:
            print(host, str(err), file=sys.stderr)
            errors += 1
    return int(errors > 0)


if __name__ == "__main__":
    sys.exit(main())
