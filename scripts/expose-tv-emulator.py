#!/usr/bin/env python3
"""
Expose Android TV emulator QuickScreen ports on ALL Mac network interfaces (0.0.0.0)
so local VMs (Parallels / VMware / UTM / Windows 11 VM) and LAN clients can connect:

  - TCP 0.0.0.0:9870 -> 127.0.0.1:19870 -> emulator tcp:9870 (TLS control + TCP media fallback)
  - TCP 0.0.0.0:9980 -> 127.0.0.1:19980 -> emulator tcp:9980 (Web Admin & /api/v1/bootstrap)
  - UDP 0.0.0.0:9871 <-> 127.0.0.1:19871 <-> emulator udp:9871 (Low-latency UDP media)
  - mDNS _quickscreen._tcp advertisement via macOS dns-sd (best effort)
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

PID_FILE = Path("/tmp/quickscreen-tv-relay.pid")
LOG_FILE = Path("/tmp/quickscreen-tv-relay.log")

TCP_MAPPINGS = [
    (9870, 19870, 9870),
    (9980, 19980, 9980),
]
UDP_PUBLIC_PORT = 9871
UDP_BACKEND_PORT = 19871
UDP_EMU_PORT = 9871


def find_adb() -> str:
    for candidate in (
        os.environ.get("ADB_BIN", ""),
        "/opt/homebrew/bin/adb",
        os.path.expanduser("~/Library/Android/sdk/platform-tools/adb"),
        "/opt/homebrew/share/android-commandlinetools/platform-tools/adb",
        shutil.which("adb") or "",
    ):
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    raise RuntimeError("adb binary not found")


def stop_existing_relay() -> None:
    if not PID_FILE.exists():
        return
    try:
        old_pid = int(PID_FILE.read_text().strip())
        if old_pid > 1 and old_pid != os.getpid():
            try:
                os.killpg(old_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except PermissionError:
                try:
                    os.kill(old_pid, signal.SIGTERM)
                except OSError:
                    pass
            # Wait up to 2s for old sockets to close cleanly
            for _ in range(20):
                try:
                    os.kill(old_pid, 0)
                    time.sleep(0.1)
                except ProcessLookupError:
                    break
    except Exception:
        pass
    try:
        PID_FILE.unlink(missing_ok=True)
    except OSError:
        pass


def configure_adb_and_emu_forwards(adb: str, serial: str) -> None:
    # Remove any 127.0.0.1-only forwards occupying 9870 / 9980 so 0.0.0.0 relay can bind them.
    for public_port, backend_port, emu_port in TCP_MAPPINGS:
        subprocess.run(
            [adb, "-s", serial, "forward", "--remove", f"tcp:{public_port}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        subprocess.run(
            [adb, "-s", serial, "forward", f"tcp:{backend_port}", f"tcp:{emu_port}"],
            check=True,
        )

    # Register QEMU emulator console UDP redirect for low-latency media port 9871.
    subprocess.run(
        [adb, "-s", serial, "emu", "redir", "del", f"udp:{UDP_BACKEND_PORT}"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    res = subprocess.run(
        [adb, "-s", serial, "emu", "redir", "add", f"udp:{UDP_BACKEND_PORT}:{UDP_EMU_PORT}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        print(f"[relay] warning: emu udp redir add returned {res.returncode}: {res.stderr.strip()}", flush=True)


def fetch_bootstrap_txt(port: int) -> list[str]:
    defaults = [
        "id=emulator-5554",
        "room=QuickScreen TV",
        "max_res=1920x1080@60",
        "codecs=h265,h264",
        "ver=1.0.25",
    ]
    try:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(f"http://127.0.0.1:{port}/api/v1/bootstrap", timeout=2.0) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        dev_id = str(data.get("device_id") or data.get("deviceId") or data.get("id") or "emulator-5554")
        room = str(data.get("room_name") or data.get("roomName") or data.get("room") or "QuickScreen TV")
        org = str(data.get("organization_name") or data.get("organizationName") or data.get("org") or "")
        max_res = str(data.get("max_resolution") or data.get("maxResolution") or data.get("max_res") or "1920x1080@60")
        codec_caps = str(data.get("codec_caps") or data.get("codecCapabilities") or "")
        ver = str(data.get("app_version") or data.get("appVersion") or data.get("ver") or "1.0.25")
        txt = [
            f"id={dev_id}",
            f"room={room}",
            f"max_res={max_res}",
            "codecs=h265,h264",
            f"ver={ver}",
        ]
        if org:
            txt.append(f"org={org}")
        if codec_caps:
            txt.append(f"codec_caps={codec_caps}")
        return txt
    except Exception:
        return defaults


async def pipe_stream(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while True:
            chunk = await reader.read(65536)
            if not chunk:
                break
            writer.write(chunk)
            await writer.drain()
    except (ConnectionError, asyncio.CancelledError, OSError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def handle_tcp_client(
    backend_port: int,
    client_reader: asyncio.StreamReader,
    client_writer: asyncio.StreamWriter,
) -> None:
    client_sock = client_writer.get_extra_info("socket")
    if client_sock is not None:
        try:
            client_sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
    try:
        upstream_reader, upstream_writer = await asyncio.open_connection("127.0.0.1", backend_port)
    except OSError:
        client_writer.close()
        return

    up_sock = upstream_writer.get_extra_info("socket")
    if up_sock is not None:
        try:
            up_sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass

    t1 = asyncio.create_task(pipe_stream(client_reader, upstream_writer))
    t2 = asyncio.create_task(pipe_stream(upstream_reader, client_writer))
    await asyncio.wait({t1, t2}, return_when=asyncio.FIRST_COMPLETED)
    for t in (t1, t2):
        t.cancel()
    await asyncio.gather(t1, t2, return_exceptions=True)


class UdpUpstreamProtocol(asyncio.DatagramProtocol):
    def __init__(self, front_transport: asyncio.DatagramTransport, client_addr: tuple[str, int]) -> None:
        self.front_transport = front_transport
        self.client_addr = client_addr
        self.last_active = time.monotonic()

    def datagram_received(self, data: bytes, addr: tuple[str, int]) -> None:
        self.last_active = time.monotonic()
        self.front_transport.sendto(data, self.client_addr)


class UdpRelayProtocol(asyncio.DatagramProtocol):
    def __init__(self, loop: asyncio.AbstractEventLoop, backend_port: int) -> None:
        self.loop = loop
        self.backend_port = backend_port
        self.transport: asyncio.DatagramTransport | None = None
        self.sessions: dict[tuple[str, int], tuple[socket.socket, asyncio.DatagramTransport | None, UdpUpstreamProtocol]] = {}

    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        self.transport = transport  # type: ignore[assignment]
        sock = transport.get_extra_info("socket")
        if sock is not None:
            for opt in (socket.SO_RCVBUF, socket.SO_SNDBUF):
                try:
                    sock.setsockopt(socket.SOL_SOCKET, opt, 4 * 1024 * 1024)
                except OSError:
                    pass

    def datagram_received(self, data: bytes, addr: tuple[str, int]) -> None:
        if self.transport is None:
            return
        entry = self.sessions.get(addr)
        if entry is not None:
            up_sock, up_transport, proto = entry
            proto.last_active = time.monotonic()
            if up_transport is not None:
                up_transport.sendto(data)
            else:
                try:
                    up_sock.send(data)
                except OSError:
                    pass
            return

        # Synchronously create & connect the upstream socket so burst packets
        # immediately reuse the exact same source port and ordering.
        up_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        up_sock.setblocking(False)
        for opt in (socket.SO_RCVBUF, socket.SO_SNDBUF):
            try:
                up_sock.setsockopt(socket.SOL_SOCKET, opt, 4 * 1024 * 1024)
            except OSError:
                pass
        try:
            up_sock.connect(("127.0.0.1", self.backend_port))
            up_sock.send(data)
        except OSError:
            up_sock.close()
            return

        proto = UdpUpstreamProtocol(self.transport, addr)
        self.sessions[addr] = (up_sock, None, proto)
        self.loop.create_task(self._attach_upstream(addr, up_sock, proto))

    async def _attach_upstream(
        self,
        addr: tuple[str, int],
        up_sock: socket.socket,
        proto: UdpUpstreamProtocol,
    ) -> None:
        try:
            up_t, _ = await self.loop.create_datagram_endpoint(
                lambda: proto,
                sock=up_sock,
            )
            if addr in self.sessions and self.sessions[addr][0] is up_sock:
                self.sessions[addr] = (up_sock, up_t, proto)
            else:
                up_t.close()
        except OSError:
            if addr in self.sessions and self.sessions[addr][0] is up_sock:
                self.sessions.pop(addr, None)
            try:
                up_sock.close()
            except OSError:
                pass

    def prune_stale(self, max_idle: float = 60.0) -> None:
        now = time.monotonic()
        stale = [k for k, (_, _, p) in self.sessions.items() if now - p.last_active > max_idle]
        for k in stale:
            up_sock, up_t, _ = self.sessions.pop(k)
            if up_t is not None:
                up_t.close()
            else:
                try:
                    up_sock.close()
                except OSError:
                    pass


async def serve(serial: str, advertise_mdns: bool) -> None:
    loop = asyncio.get_running_loop()
    stop_event = asyncio.Event()

    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop_event.set)

    servers: list[asyncio.AbstractServer] = []
    for public_port, backend_port, _ in TCP_MAPPINGS:
        srv = await asyncio.start_server(
            lambda r, w, bp=backend_port: handle_tcp_client(bp, r, w),
            host="0.0.0.0",
            port=public_port,
            reuse_address=True,
        )
        servers.append(srv)
        print(f"[relay] TCP 0.0.0.0:{public_port} -> 127.0.0.1:{backend_port} ({serial})", flush=True)

    udp_transport = None
    udp_proto = UdpRelayProtocol(loop, UDP_BACKEND_PORT)
    try:
        udp_transport, _ = await loop.create_datagram_endpoint(
            lambda: udp_proto,
            local_addr=("0.0.0.0", UDP_PUBLIC_PORT),
            allow_broadcast=False,
        )
        print(f"[relay] UDP 0.0.0.0:{UDP_PUBLIC_PORT} <-> 127.0.0.1:{UDP_BACKEND_PORT} ({serial})", flush=True)
    except OSError as exc:
        print(f"[relay] warning: could not bind UDP 0.0.0.0:{UDP_PUBLIC_PORT}: {exc}", flush=True)

    dnssd_proc: subprocess.Popen[bytes] | None = None
    if advertise_mdns and shutil.which("dns-sd"):
        txt = fetch_bootstrap_txt(19980)
        cmd = ["dns-sd", "-R", "QuickScreen TV (Emulator)", "_quickscreen._tcp", "local", "9870", *txt]
        try:
            dnssd_proc = subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            print(f"[relay] mDNS advertising _quickscreen._tcp :9870 (PID={dnssd_proc.pid})", flush=True)
        except OSError as exc:
            print(f"[relay] warning: dns-sd advertise failed: {exc}", flush=True)

    PID_FILE.write_text(f"{os.getpid()}\n")

    async def reaper() -> None:
        while not stop_event.is_set():
            await asyncio.sleep(20)
            udp_proto.prune_stale()

    reaper_task = asyncio.create_task(reaper())
    await stop_event.wait()
    reaper_task.cancel()

    if dnssd_proc is not None:
        dnssd_proc.terminate()
    if udp_transport is not None:
        udp_transport.close()
    for srv in servers:
        srv.close()
        await srv.wait_closed()
    try:
        PID_FILE.unlink(missing_ok=True)
    except OSError:
        pass


def main() -> int:
    parser = argparse.ArgumentParser(description="Expose Android TV emulator ports on 0.0.0.0")
    parser.add_argument("--serial", default="emulator-5554", help="ADB emulator serial")
    parser.add_argument("--daemon", action="store_true", help="Detach and run in background")
    parser.add_argument("--no-mdns", action="store_true", help="Disable macOS dns-sd mDNS advertisement")
    parser.add_argument("--stop", action="store_true", help="Stop any running relay daemon and exit")
    parser.add_argument("--_worker", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.stop:
        stop_existing_relay()
        print("Stopped QuickScreen TV emulator relay.")
        return 0

    if not args._worker:
        adb = find_adb()
        stop_existing_relay()
        configure_adb_and_emu_forwards(adb, args.serial)

    if args.daemon and not args._worker:
        cmd = [sys.executable, str(Path(__file__).resolve()), "--serial", args.serial, "--_worker"]
        if args.no_mdns:
            cmd.append("--no-mdns")
        with LOG_FILE.open("w") as logf:
            proc = subprocess.Popen(
                cmd,
                start_new_session=True,
                stdin=subprocess.DEVNULL,
                stdout=logf,
                stderr=subprocess.STDOUT,
                close_fds=True,
            )
        # Wait briefly until sockets are bound
        for _ in range(30):
            if PID_FILE.exists():
                try:
                    if int(PID_FILE.read_text().strip()) == proc.pid:
                        break
                except Exception:
                    pass
            time.sleep(0.1)
        print(f"Started QuickScreen TV emulator 0.0.0.0 relay (PID={proc.pid}, log={LOG_FILE})")
        return 0

    asyncio.run(serve(args.serial, advertise_mdns=not args.no_mdns))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
