#!/usr/bin/env python3
"""Regenerate offline notices from locked local caches after :app:releaseLicenseInventory."""
import io
import json
import os
import re
import subprocess
import zipfile
from pathlib import Path

from license_inputs import digest

os.chdir(Path(__file__).resolve().parents[1])
sections = {}


def include(name, data):
    body = data.decode('utf-8-sig').replace('\r\n', '\n').strip()
    if body:
        sections.setdefault(body, set()).add(name)


for file in [
    'LICENSE', 'THIRD_PARTY_NOTICES.md', 'LICENSE-MIT', 'LICENSE-APACHE', 'android-tv/LICENSE-GPL3',
    'android-tv/app/src/main/cpp/third_party/libplist/COPYING.LESSER',
    'android-tv/app/src/main/cpp/third_party/uxplay/lib/llhttp/LICENSE-MIT',
    'android-tv/app/src/main/cpp/third_party/uxplay/lib/playfair/LICENSE.md',
    'licenses/OpenSSL-Android.txt', 'macos/AirPlayHelper/OpenSSL-LICENSE.txt',
    'android-tv/app/src/main/assets/licenses/Opus.txt', 'android-tv/app/src/main/assets/licenses/Symphonia.txt',
    'android-tv/tv-web/src/main/resources/web-admin/libheif-license.txt',
    'windows/installer/vdd/driver/THIRD_PARTY_NOTICES.txt',
    'windows/installer/vdd/driver/MttVDD-LICENSE.txt', 'windows/installer/vdd/driver/nefcon-LICENSE.txt',
    'compliance/Copyright', 'compliance/LICENSE.LGPL', 'compliance/Vulkan.txt',
]:
    include(file, Path(file).read_bytes())


def collect(name, root):
    files = [p for p in sorted(root.iterdir()) if p.is_file() and
             re.match(r'^(copying|licen[sc]e|notice)([-._]|$)', p.name, re.I)]
    if not files and not name.startswith('yasna '):
        raise RuntimeError(f'Check missing license: {name}')
    for f in files:
        include(name + ' / ' + f.name, f.read_bytes())


def cmd(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


rust = {}
for manifest, platform in [
    ('core/Cargo.toml', 'aarch64-linux-android'), ('core/Cargo.toml', 'aarch64-apple-darwin'),
    ('core/Cargo.toml', 'x86_64-apple-darwin'), ('core/Cargo.toml', 'armv7-linux-androideabi'),
    ('windows/internal/qsengine/rust/Cargo.toml', 'x86_64-pc-windows-gnu'),
    ('windows/internal/qsengine/rust/Cargo.toml', 'aarch64-pc-windows-gnullvm'),
]:
    data = json.loads(cmd('cargo', 'metadata', '--format-version', '1', '--locked', '--offline',
                          '--manifest-path', manifest, '--filter-platform', platform))
    for p in data['packages']:
        if p['source']:
            rust[f"{p['name']} {p['version']} ({p['license']})"] = Path(p['manifest_path']).parent
include('Rust · Cargo dependencies', '\n'.join(sorted(rust)).encode())
for name in sorted(rust):
    collect(name, rust[name])

go_root = Path(cmd("go", "env", "GOROOT", cwd="windows"))
collect("Go runtime", go_root if (go_root/"LICENSE").is_file() else go_root.parent)
modules = set()
for arch in ['amd64', 'arm64']:
    modules.update(cmd('go', 'list', '-deps', '-f',
                       '{{if .Module}}{{.Module.Path}} {{.Module.Version}} {{.Module.Dir}}{{end}}', '.',
                       cwd='windows', env=dict(os.environ, GOARCH=arch, GOOS='windows', CGO_ENABLED='0')).splitlines())
for line in sorted(modules):
    if line and not line.startswith('quickscreen '):
        name, version, root = line.split(' ', 2)
        collect(name + ' ' + version, Path(root))


def jar_notices(name, archive):
    for f in sorted(archive.namelist()):
        if re.search(r'(^|/)(license|notice|copying)([-.][^/]*)?$', f, re.I) and not f.endswith('.class'):
            include(name + ' / ' + f, archive.read(f))
        if f == 'classes.jar':
            jar_notices(name, zipfile.ZipFile(io.BytesIO(archive.read(f))))


deps = Path('android-tv/app/build/release-dependencies.txt').read_bytes()
Path('compliance/android-dependencies.txt').write_bytes(deps)
include('Android · Maven dependencies (Apache-2.0, SLF4J: MIT)', deps)
for name in deps.decode().splitlines():
    group, artifact, version = name.split(':')
    cache = Path(os.environ.get('GRADLE_USER_HOME', Path.home()/'.gradle'))/'caches/modules-2/files-2.1'/group/artifact/version
    for path in sorted(cache.glob('*/*')):
        if path.suffix in ('.jar', '.aar') and not path.name.endswith(('-sources.jar', '-javadoc.jar')):
            with zipfile.ZipFile(path) as archive:
                jar_notices(name, archive)

out = Path('licenses/OpenSource.txt')
with out.open('w', encoding='utf-8') as f:
    for i, (body, names) in enumerate(sections.items()):
        if i:
            f.write('\n========== ')
        f.write('\n'.join(sorted(names)) + '\n\n' + body + '\n')
print(out, len(sections), 'distinct texts')
inputs = [out, Path('compliance/upstream.txt'), Path('android-tv/app/src/main/assets/licenses/NDK-libcxx.txt'), Path('windows/go.mod'), Path('windows/Cargo.lock'), Path('windows/go.sum'), Path('core/Cargo.lock'), Path('windows/internal/qsengine/rust/Cargo.lock'),
          Path('compliance/android-dependencies.txt'), Path('scripts/prepare-win-player.sh'),
          Path('scripts/prepare-win-airplay.sh'), Path('scripts/prepare-android-openssl.sh'),
          Path('macos/AirPlayHelper/build-universal.sh'), Path('android-tv/tv-web/src/main/resources/web-admin/libheif.mjs')]
inputs += [Path(name) for names in sections.values() for name in names if Path(name).is_file()]
with Path('compliance/inputs.sha256').open('w') as f:
    for path in sorted(set(inputs)):
        print(digest(path), path, sep='  ', file=f)
