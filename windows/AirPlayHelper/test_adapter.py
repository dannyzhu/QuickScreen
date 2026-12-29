"""Exercise the portable Windows adapter with the same synthetic AirPlay clients as Mac."""
import pathlib
import sys
import subprocess
import struct
import unittest
import threading

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / "macos/AirPlayHelper"))
import test_receiver

test_receiver.HELPER = pathlib.Path(sys.argv.pop(1)).resolve()


class WindowsServiceTests(test_receiver.ServiceTests):
    def assert_resume(self, url):
        self.assertEqual(self.event(), (b"J", b"2.5\n" + url.encode()))

    def test_control_pipe_stays_open_after_ready(self):
        for part in (b"Q", b"\r\nP 0 10 1 1 0\nQ\n"):
            self.service.stdin.write(part)
            self.service.stdin.flush()
        for _ in range(2):
            self.assertEqual(self.event(), (b"K", b""))
        self.test_screen_sender_can_read_device_info()
        self.assertIsNone(self.service.poll())

    def event(self):
        # Anonymous Windows pipes cannot be watched with select(). Time out
        # by terminating just this test's child process, never a live receiver.
        def read(n):
            out = bytearray()
            while len(out)<n:
                chunk = self.service.stdout.read(n-len(out))
                self.assertTrue(chunk, "Missing receiver event")
                out.extend(chunk)
            return bytes(out)
        timeout = threading.Timer(5, self.service.kill)
        timeout.start()
        try:
            kind, size = struct.unpack(">cI", read(5))
            self.assertLessEqual(size, 16*1024*1024)
            data = read(size)
        finally:
            timeout.cancel()
        if kind == b"D" and data[:1].isdigit() and data.count(b" ") == 2:
            return kind, data
        if kind in (b"D", b"N"):
            self.assertIn(b"features=" if kind == b"D" else b"ch=", data)
            return self.event()
        return kind, data


class MediaTests(unittest.TestCase):
    def test_alac_and_mirror_callbacks(self):
        helper = test_receiver.HELPER.with_name("test-feed")
        wire = subprocess.check_output([helper, "Synthetic"], stdin=subprocess.DEVNULL, timeout=3)
        frames = []
        while wire:
            kind, size = struct.unpack(">cI", wire[:5])
            self.assertGreaterEqual(len(wire), size + 5)
            frames.append((kind,wire[5:5+size]))
            wire = wire[5+size:]
        self.assertEqual([k for k,_ in frames],[b"R",b"V",b"V",b"A",b"B"])
        self.assertEqual(struct.unpack(">IB",frames[1][1][:5]),(1000,1))
        self.assertEqual(struct.unpack(">IB",frames[2][1][:5]),(1033,0))
        self.assertEqual(len(frames[3][1]),352 * 4)
        self.assertEqual(struct.unpack("<hhhh",frames[3][1][:8]),(-1760,3000,-1750,2985))


if __name__ == "__main__":
    unittest.main()
