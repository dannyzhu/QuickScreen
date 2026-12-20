#!/usr/bin/env python3
"""Query live IPv4 DNS-SD responses from a separate LAN host, without using a Bonjour cache."""
import argparse
import ipaddress
import socket
import struct
import time

SERVICES = (b"_quickscreen", b"_airplay", b"_raop")
GROUP = ("224.0.0.251", 5353)


def question(service):
    return (struct.pack("!6H", 0, 0, 1, 0, 0, 0) + bytes([len(service)]) + service
            + b"\x04_tcp\x05local\0" + struct.pack("!HH", 12, 1))


def name(data, pos):
    labels, resume = [], None
    for _ in range(128):
        length = data[pos]
        pos += 1
        if not length:
            return labels, resume or pos
        if length >= 192:
            offset = ((length & 63) << 8) | data[pos]
            if not 12 <= offset < pos - 1:
                raise ValueError("invalid DNS pointer")
            resume = resume or pos + 1
            pos = offset
        elif length <= 63:
            labels.append(data[pos:pos + length].lower())
            pos += length
        else:
            raise ValueError("invalid DNS label")
    raise ValueError("excessive DNS name depth")


def records(data):
    _, flags, questions, answers, authority, extra = struct.unpack_from("!6H", data)
    if flags & 0xfa0f != 0x8000 or questions > 32 or answers + authority + extra > 512:
        return
    pos = 12
    for _ in range(questions):
        _, pos = name(data, pos)
        pos += 4
    for index in range(answers + authority + extra):
        owner, pos = name(data, pos)
        kind, klass, ttl, length = struct.unpack_from("!HHIH", data, pos)
        pos += 10
        end = pos + length
        if end > len(data):
            raise ValueError("truncated record")
        if klass & 0x7fff == 1 and not answers <= index < answers + authority:
            yield tuple(owner), kind, ttl, pos, end
        pos = end


def services(data):
    found = set()
    for owner, kind, ttl, pos, end in records(data):
        if kind == 12 and ttl and owner[1:] == (b"_tcp", b"local"):
            target, after = name(data, pos)
            if after == end and tuple(target[1:]) == owner and owner[0] in SERVICES:
                found.add(owner[0])
    return found


REQUIRED_KEYS = {
    b"_quickscreen": {b"cert", b"web_port"},
    b"_airplay": {b"features", b"deviceid"},
    b"_raop": {b"cn", b"tp"},
}


def resolved_services(data, host, cache):
    """Require the complete chain from one TV, even when split across packets."""
    updates = {}
    for owner, kind, ttl, pos, end in records(data):
        if kind in (12, 33):
            target, after = name(data, pos + (6 if kind == 33 else 0))
            if after != end:
                raise ValueError("bad target length")
            value = tuple(target)
            if kind == 33:
                value = struct.unpack_from("!H", data, pos + 4)[0], value
        elif kind == 16:
            value = set()
            while pos < end:
                length = data[pos]
                pos += 1
                if pos + length > end:
                    raise ValueError("truncated TXT field")
                key, _, field = data[pos:pos + length].partition(b"=")
                if field:
                    value.add(key.lower())
                pos += length
        elif kind == 1 and end - pos == 4:
            value = socket.inet_ntoa(data[pos:end])
        else:
            continue
        updates[owner, kind] = value if ttl else None
    cache.update(updates)
    found = set()
    for service, required in REQUIRED_KEYS.items():
        owner = service, b"_tcp", b"local"
        ptr = cache.get((owner, 12))
        if not ptr or not ptr[0] or ptr[1:] != owner:
            continue
        srv = cache.get((ptr, 33))
        keys = cache.get((ptr, 16))
        if srv and srv[0] and cache.get((srv[1], 1)) == host and keys and required <= keys:
            found.add(service)
    return found


def check(host, multicast, resolve=False):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as route:
        route.connect((host, GROUP[1]))
        local = socket.inet_aton(route.getsockname()[0])
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        if multicast:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "SO_REUSEPORT"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            sock.bind(("", GROUP[1]))
            sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton(GROUP[0]) + local)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, local)
        sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
        seen, cache = set(), {}
        for _ in range(2):
            for service in set(SERVICES) - seen:
                sock.sendto(question(service), GROUP)
            deadline = time.monotonic() + 2.5
            while len(seen) < len(SERVICES):
                left = deadline - time.monotonic()
                if left <= 0:
                    break
                sock.settimeout(left)
                try:
                    data, addr = sock.recvfrom(9000)
                except socket.timeout:
                    break
                if addr == (host, GROUP[1]):
                    try:
                        if resolve:
                            seen = resolved_services(data, host, cache)
                        else:
                            seen.update(services(data))
                    except (IndexError, ValueError, struct.error):
                        continue
        return seen


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("addresses", type=ipaddress.IPv4Address, nargs="+")
    parser.add_argument("--multicast", action="store_true", help="listen for multicast replies on UDP 5353")
    parser.add_argument("--resolve", action="store_true", help="require complete PTR/SRV/TXT/A responses")
    parser.add_argument("--rounds", type=int, default=1)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("--rounds must be positive")
    failed = False
    for index in range(args.rounds):
        for address in args.addresses:
            start = time.monotonic()
            seen = check(str(address), args.multicast, args.resolve)
            elapsed = time.monotonic() - start
            print(address, *(s.decode() + ("=OK" if s in seen else "=missing") for s in SERVICES),
                  f"round={index+1} time={elapsed:.3f}s", flush=True)
            failed |= len(seen) != len(SERVICES)
    raise SystemExit(int(failed))
