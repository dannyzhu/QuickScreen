#!/usr/bin/env python3
"""Regression for parallel RTSP capability queries against a test receiver."""
import argparse
import plistlib
import socket
import uuid


def request(stream, command, sequence):
    cseq = f"CSeq: {sequence}\r\n" if sequence is not None else ""
    wire = f"{command} RTSP/1.0\r\n{cseq}User-Agent: AirPlay/550.10\r\n\r\n"
    stream.sendall(wire.encode("ascii"))
    with stream.makefile("rb") as response:
        if not response.readline().startswith(b"RTSP/1.0 200"):
            raise RuntimeError(f"{command} sequence {sequence} failed or connection closed")
        length = 0
        for line in response:
            if line == b"\r\n":
                break
            if line.lower().startswith(b"content-length:"):
                length = int(line.split(b":", 1)[1])
        if not 0 <= length <= 1024 * 1024:
            raise ValueError("Unexpected response size")
        body = response.read(length)
        if command == "GET /info" and not isinstance(plistlib.loads(body), dict):
            raise ValueError("Missing receiver information")
        return body


def check_identity(info):
    # The old shared pi is now only the namespace, never a receiver identity.
    namespace = uuid.UUID("2e388006-13ba-4041-9a67-25dd4a43d536")
    if uuid.uuid5(namespace, info["deviceID"]) != uuid.UUID(info["pi"]):
        raise ValueError("Expected a stable per-receiver AirPlay pairing ID")
    txt = info["txtAirPlay"]
    entries = {}
    while txt:
        size = txt[0]
        if size >= len(txt):
            raise ValueError("Truncated TXT data")
        key, _, value = txt[1:1 + size].partition(b"=")
        entries[key] = value
        txt = txt[1 + size:]
    if entries.get(b"pi") != info["pi"].encode() or entries.get(b"pk", b"").lower() != info["pk"].hex().encode():
        raise ValueError("AirPlay TXT identity differs from receiver information")


def check(endpoint):
    with socket.create_connection(endpoint, timeout=3) as first:
        request(first, "OPTIONS *", 1)
        with socket.create_connection(endpoint, timeout=3) as second:
            info = plistlib.loads(request(second, "GET /info", 1))
            other = plistlib.loads(request(first, "GET /info", 2))
            if info["pi"] != other["pi"]:
                raise ValueError("Receiver identity changed between sockets")
            request(second, "OPTIONS *", 2)
    with socket.create_connection(endpoint, timeout=3) as third:
        details = plistlib.loads(request(third, "GET /info?txtAirPlay", None))
        if details["pi"] != info["pi"]:
            raise ValueError("Receiver identity changed on reconnect")
        check_identity(details)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host")
    parser.add_argument("port", type=int)
    args = parser.parse_args()
    check((args.host, args.port))
    print("PASS: concurrent AirPlay queries and receiver identity")
