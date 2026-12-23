#!/usr/bin/env python3
"""Assemble verified supplemental source archives for the matching QuickScreen tag."""
from pathlib import Path
import hashlib
import io
import sys
import tarfile
import urllib.request

root = Path(__file__).resolve().parents[1]
version = (root/'VERSION').read_text().strip()
cache, output = map(Path, sys.argv[1:])
cache.mkdir(parents=True, exist_ok=True)
output.mkdir(parents=True, exist_ok=True)
manifest = (root/'compliance/upstream.txt').read_bytes()
for part in ('android', 'desktop', 'media'):
    with tarfile.open(output/f'QuickScreen-Upstream-{version}-{part}.tar', 'w') as tar:
        for line in manifest.decode().splitlines():
            category, sha, name, url = line.split()
            if category != part:
                continue
            file = cache/name
            if not file.exists():
                with urllib.request.urlopen(url, timeout=180) as r:
                    file.write_bytes(r.read())
            if hashlib.sha256(file.read_bytes()).hexdigest() != sha:
                raise SystemExit('Source checksum mismatch: ' + name)
            with tarfile.open(file) as source:
                if not source.next():
                    raise SystemExit('Empty source: ' + name)
            info = tarfile.TarInfo(name)
            info.size = file.stat().st_size
            with file.open('rb') as f:
                tar.addfile(info, f)
        info = tarfile.TarInfo('upstream.txt')
        info.size = len(manifest)
        tar.addfile(info, io.BytesIO(manifest))
