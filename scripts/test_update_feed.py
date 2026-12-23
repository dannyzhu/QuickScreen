import base64
import json
import tempfile
import unittest
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from update_feed import build, configure, CLIENTS, FEED_PATTERN, KEY, keygen


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)
        self.key = keygen(self.dir / KEY.name)
        self.base = "https://example.org/releases/v1.1.82"
        fixture = json.loads((Path(__file__).parent / "fixtures/update-test.json").read_text())
        self.catalog = json.loads(fixture["payload"])
        for asset in self.catalog["packages"].values():
            (self.dir / asset["url"].split("/")[-1]).write_bytes(b"abc")

    def test_independent_versions(self):
        result = build(self.dir, self.base, self.key)
        self.key.public_key().verify(base64.b64decode(result["signature"]), result["payload"].encode(),
                                     ec.ECDSA(hashes.SHA256()))
        packages = json.loads(result["payload"])["packages"]
        for target, expected in self.catalog["packages"].items():
            self.assertEqual(packages[target], {**expected, "url": self.base + "/" + expected["url"].split("/")[-1]})
        with self.assertRaises(FileExistsError):
            keygen(self.dir / KEY.name)

    def test_reject_missing_duplicate_and_untrusted_paths(self):
        for url in ("http://example.org", "https://user:password@example.org", "https://example.org/?token"):
            with self.assertRaises(ValueError):
                build(self.dir, url, self.key)
        (self.dir / "QuickScreen-TV-1.1.80-release.apk").write_bytes(b"abc")
        with self.assertRaises(ValueError):
            build(self.dir, self.base, self.key)
        for apk in self.dir.glob("*.apk"):
            apk.unlink()
        with self.assertRaises(ValueError):
            build(self.dir, self.base, self.key)

    def test_single_feed(self):
        feeds = [FEED_PATTERN.findall(path.read_text()) for path in CLIENTS]
        self.assertEqual(len(set(sum(feeds, []))), 1)
        self.assertTrue(all(len(entries) == 1 for entries in feeds))
        copies = [self.dir / path.name for path in CLIENTS]
        for src, dst in zip(CLIENTS, copies):
            dst.write_text(src.read_text())
        configure("https://test.example.org/app/updates.json", copies)
        self.assertTrue(all("https://test.example.org/app/updates.json" in dst.read_text() for dst in copies))
