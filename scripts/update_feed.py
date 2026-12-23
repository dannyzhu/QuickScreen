#!/usr/bin/env python3
"""Build a signed update catalog from a clean release directory (requires cryptography)."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urlsplit

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

ROOT = Path(__file__).resolve().parents[1]
CLIENTS = [
    ROOT / "macos/Sources/QuickScreenApp/SoftwareUpdate.swift",
    ROOT / "windows/internal/update/update.go",
    ROOT / "android-tv/tv-web/src/main/kotlin/com/quickscreen/tv/web/SignedUpdates.kt",
]
FEED_PATTERN = re.compile(r'https://[a-zA-Z0-9._:/~-]+/updates\.json')
KEY = Path.home() / ".config/quickscreen/update-signing.pem"
VERSION = r"((?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2})"
PACKAGES = {
    "macos": rf"macOS-{VERSION}\.dmg",
    "tv": rf"TV-{VERSION}-release\.apk",
    **{f"windows-{arch}-{kind.lower()}": rf"Windows-{VERSION}-{arch}-{kind}\.{ext}"
       for arch in ("x64", "arm64") for kind, ext in (("Portable", "zip"), ("Setup", "exe"))},
}


def keygen(path):
    path.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    key = ec.generate_private_key(ec.SECP256R1())
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as f:
        f.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                  serialization.NoEncryption()))
    return key


def public_key(key):
    return base64.b64encode(key.public_key().public_bytes(
        serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)).decode()


def configure(url, clients=CLIENTS):
    if not FEED_PATTERN.fullmatch(url) or not urlsplit(url).hostname:
        raise ValueError("use an HTTPS URL ending in /updates.json")
    edits = {}
    for path in clients:
        new, count = FEED_PATTERN.subn(url, path.read_text())
        if count != 1:
            raise ValueError(f"expected a single catalog URL in {path}")
        edits[path] = new
    for path, text in edits.items():
        path.write_text(text)


def build(directory, base, key):
    url = urlsplit(base)
    if not FEED_PATTERN.fullmatch(base.rstrip("/") + "/updates.json") or not url.hostname:
        raise ValueError("expected an HTTPS directory URL")
    packages = {}
    for item in sorted(directory.iterdir()):
        for target, pattern in PACKAGES.items():
            match = re.fullmatch("QuickScreen-" + pattern, item.name)
            if not match:
                continue
            limit = 150 if target == "tv" else 512
            if target in packages or item.is_symlink() or not item.is_file() or not 0 < item.stat().st_size <= limit * 1024**2:
                raise ValueError("duplicate or invalid package for " + target)
            with item.open("rb") as f:
                digest = hashlib.file_digest(f, "sha256").hexdigest()
            packages[target] = dict(version=match[1], size=item.stat().st_size, sha256=digest,
                                    url=base.rstrip("/") + "/" + item.name)
    if packages.keys() != PACKAGES.keys():
        raise ValueError(f"missing packages: {PACKAGES.keys() - packages.keys()}")
    payload = json.dumps(dict(schema=1, packages=packages), sort_keys=True, separators=(",", ":"))
    signature = key.sign(payload.encode(), ec.ECDSA(hashes.SHA256()))
    return dict(payload=payload, signature=base64.b64encode(signature).decode())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--key", type=Path, default=KEY)
    parser.add_argument("--init", action="store_true", help="create a new signing key (never overwrites)")
    parser.add_argument("--assets", type=Path)
    parser.add_argument("--base", help="HTTPS directory for the six release packages")
    parser.add_argument("--configure", help="set the fixed HTTPS catalog URL in all three clients before building")
    args = parser.parse_args()
    if args.configure:
        configure(args.configure)
    elif args.init:
        print(public_key(keygen(args.key)))
    else:
        if not args.assets or not args.base:
            parser.error("both --assets and --base are required")
        key = serialization.load_pem_private_key(args.key.read_bytes(), password=None)
        if not all(public_key(key) in client.read_text() for client in CLIENTS):
            parser.error("signing key does not match the public key pinned in every client")
        files = [path for path in args.assets.iterdir()
                 if any(re.fullmatch('QuickScreen-' + pattern, path.name) for pattern in PACKAGES.values())]
        if len(files) != len(PACKAGES) or any(f.is_symlink() or not f.is_file() for f in files):
            parser.error("expected six release files without symlinks")
        subprocess.run([sys.executable, ROOT / "scripts/verify-licenses.py", *sorted(files)], check=True)
        catalog = build(args.assets, args.base, key)
        output = args.assets / "updates.json"
        temporary = output.with_suffix(".tmp")
        temporary.write_text(json.dumps(catalog) + "\n")
        temporary.replace(output)
        print(output)
