#!/usr/bin/env python3
"""Fail closed on missing notices, changed inventory, and legacy OpenSSL."""
import hashlib
from license_inputs import digest
import sys
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def check(ok, message):
    if not ok:
        raise SystemExit('License check: ' + message)


def verify_source():
    for path, expected in [
        ('LICENSE-APACHE', 'cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30'),
        ('android-tv/LICENSE-GPL3', '3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986'),
    ]:
        check(hashlib.sha256((ROOT/path).read_bytes()).hexdigest() == expected, path)
    for row in (ROOT/'compliance/inputs.sha256').read_text().splitlines():
        expected, file = row.split('  ', 1)
        check(digest(ROOT/file) == expected, 'refresh notices for ' + file)
    return (ROOT/'licenses/OpenSource.txt').read_bytes()


def desktop(read, mac, notice):
    check(read('OpenSource.txt') == notice, 'OpenSource.txt mismatch')
    for path in ['Opus.txt', 'AirPlayLicenses/UxPlay.txt', 'AirPlayLicenses/OpenSSL.txt',
                 'AirPlayLicenses/libplist.txt', 'AirPlayLicenses/llhttp.txt', 'AirPlayLicenses/playfair.md']:
        check(read(path), path)
    if not mac:
        for path in ['player-licenses/Copyright', 'player-licenses/LICENSE.LGPL',
                     'player-licenses/Source.txt', 'player-licenses/Vulkan.txt', 'AirPlayLicenses/FFmpeg.txt',
                     'vdd/driver/MttVDD-LICENSE.txt', 'vdd/driver/nefcon-LICENSE.txt']:
            check(read(path), path)


def verify(path, notice):
    if path.is_dir():
        mac = path.suffix == '.app'
        base = path/'Contents/Resources' if mac else path
        desktop(lambda p: (base/p).read_bytes(), mac, notice)
    elif path.suffix == '.apk':
        with zipfile.ZipFile(path) as z:
            check(not any(Path(p).name.startswith(('libssl.', 'libcrypto.')) for p in z.namelist()), 'unexpected SSL library')
            for abi in ['arm64-v8a', 'armeabi-v7a']:
                jni = z.read(f'lib/{abi}/libquickscreen_jni.so')
                check(b'OpenSSL 3.5.10' in jni and b'OpenSSL 1.' not in jni and b'libcrypto.so' not in jni, abi)
            ndk = 'assets/licenses/NDK-libcxx.txt'
            check(z.read(ndk) == (ROOT/'android-tv/app/src/main'/ndk).read_bytes(), 'NDK notice')
            check(z.read('assets/OpenSource.txt') == notice, 'Android notices')
    elif path.suffix == '.zip':
        with zipfile.ZipFile(path) as z:
            prefix = path.name.removesuffix('-Portable.zip') + '/'
            desktop(lambda p: z.read(prefix + p), False, notice)
    elif path.suffix == '.exe':
        tool = shutil.which('7zz') or shutil.which('7z')
        check(tool, '7-Zip is required to verify NSIS installers')
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run([tool, 'x', '-y', '-o' + tmp, str(path), 'OpenSource.txt', 'Opus.txt',
                            'AirPlayLicenses/*', 'player-licenses/*', 'vdd/driver/*.txt'],
                           stdout=subprocess.DEVNULL, check=True)
            desktop(lambda p: (Path(tmp)/p).read_bytes(), False, notice)
    elif path.suffix == '.dmg':
        with tempfile.TemporaryDirectory() as tmp:
            mount = Path(tmp)/'image'
            subprocess.run(['hdiutil', 'attach', '-readonly', '-nobrowse', '-noautoopen',
                            '-mountpoint', mount, path], check=True, stdout=subprocess.DEVNULL)
            try:
                verify(mount/'QuickScreen.app', notice)
            finally:
                subprocess.run(['hdiutil', 'detach', mount], check=True)
    else:
        raise SystemExit('Unexpected package: ' + str(path))
    print('License inventory OK:', path.name)


if __name__ == '__main__':
    notice = verify_source()
    for name in sys.argv[1:]:
        verify(Path(name), notice)
