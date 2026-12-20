import runpy
import struct
import unittest
from pathlib import Path

mdns = runpy.run_path(str(Path(__file__).with_name("check-tv-mdns.py")))


def record(owner, kind, data, ttl=120):
    return owner + struct.pack("!HHIH", kind, 0x8001, ttl, len(data)) + data


def packet(*records):
    return struct.pack("!6H", 0, 0x8400, 0, 1, 0, len(records) - 1) + b"".join(records)


class ResolveTest(unittest.TestCase):
    def test_resolves_compressed_records_across_packets(self):
        service = b"_airplay"
        owner = mdns["question"](service)[12:-4]
        instance = b"\x02tv" + owner
        host = b"\x02tv\x05local\0"
        ptr = record(owner, 12, b"\x02tv\xc0\x0c")
        srv = record(instance, 33, struct.pack("!HHH", 0, 0, 5000) + host)
        txt = record(instance, 16, b"\x0afeatures=1\x0adeviceid=x")
        address = record(host, 1, b"\xc0\x00\x02\x01")
        ip = "192.0.2.1"
        self.assertEqual({service}, mdns["services"](packet(ptr)))
        resolve = mdns["resolved_services"]
        cache = {}
        self.assertFalse(resolve(packet(ptr, srv, txt), ip, cache))
        self.assertEqual({service}, resolve(packet(address), ip, cache))
        self.assertFalse(resolve(packet(ptr, srv, txt, address), "192.0.2.2", {}))
        self.assertFalse(resolve(packet(ptr, address, srv), ip, {}))
        self.assertFalse(resolve(packet(ptr, address, srv, record(instance, 16, b"\x03x=y")), ip, {}))
        self.assertFalse(resolve(packet(record(owner, 12, b"\x02tv\xc0\x0c", ttl=0)), ip, cache))

    def test_malformed_additional_data_cannot_populate_cache(self):
        cache = {}
        with self.assertRaises(ValueError):
            mdns["resolved_services"](packet(record(b"\x01x\0", 16, b"\xffx")), "192.0.2.1", cache)
        self.assertFalse(cache)
