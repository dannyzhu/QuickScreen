#!/usr/bin/env python3
"""Exercise the desktop ABI and Web authorization in an isolated profile.

Build core first. With --lan, briefly start the diagnostic receiver and check
its real ports and shutdown. Never enables a LAN administration endpoint.
"""
import argparse
import ctypes
import http.client
import json
import os
from pathlib import Path
import re
import socket
import sys
from tempfile import TemporaryDirectory
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]


def run(lan):
    suffix = {"darwin": "libquickscreen_core.dylib", "win32": "quickscreen_core.dll"}
    library = ctypes.CDLL(str(ROOT / "core/target/release" / suffix.get(sys.platform, "libquickscreen_core.so")))
    call = library.qs_quality_run
    call.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint64,
                     ctypes.c_char_p, ctypes.c_size_t]
    call.restype = ctypes.c_int32

    def action(name):
        output = ctypes.create_string_buffer(8192)
        assert call(json.dumps({"action": name}).encode(), None, 0, 0, output, len(output)) == 0
        return json.loads(output.value)["summary"]

    def api(route, token=None, origin=None, status=200):
        headers = {
            "Authorization": "Bearer " + (url.fragment if token is None else token),
            "Origin": origin or "http://" + url.netloc,
        }
        conn = http.client.HTTPConnection(url.netloc, timeout=3)
        try:
            conn.request("POST", "/" + route, headers=headers)
            res = conn.getresponse()
            assert res.status == status, res.status
            if status == 200:
                return json.loads(res.read())
        finally:
            conn.close()

    def closed(host, port):
        with socket.socket() as s:
            s.settimeout(1)
            assert s.connect_ex((host, port)) != 0, "Listener still active"

    assert action("status") == "已关闭"
    try:
        url = urlsplit(action("settings"))
        assert url.hostname == "127.0.0.1" and len(url.fragment) == 64
        api("enable", token="", status=403)
        api("enable", origin="http://other.invalid", status=403)
        assert not api("status")["enabled"]
        assert api("enable")["enabled"] and action("status") == "已关闭"
        assert not api("disable")["enabled"]
        old = url
        url = urlsplit(action("settings"))
        api("enable", token=old.fragment, status=403)
        print("PASS  S01/S02  Cold start, loopback settings, origin and token isolation")
        if lan:
            state = action("start")
            assert state.startswith("运行中"), state
            assert state == action("start")
            host = re.search(r"\d+\.\d+\.\d+\.\d+", state)[0]
            base = int(state.split(host + ":")[1].split()[0])
            assert base in (9870, 9970)
            assert api("status")["status"] == state
            assert "暂停" in action("busy")
            assert action("idle") == state
            for port in (base, base + 110):
                with socket.create_connection((host, port), timeout=2):
                    pass
            assert action("stop") == "已关闭"
            for port in (base, base + 110):
                closed(host, port)
            print("PASS  S03  Start, busy, idle, stop, close both listeners")
    finally:
        assert action("stop") == action("stop") == "已关闭"
    closed("127.0.0.1", url.port)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--lan", action="store_true")
    args = parser.parse_args()
    with TemporaryDirectory() as home:
        os.environ.update(HOME=home, LOCALAPPDATA=home)
        run(args.lan)
