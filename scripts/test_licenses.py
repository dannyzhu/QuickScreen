import runpy
import tempfile
import unittest
import zipfile
from pathlib import Path

from license_inputs import digest

checks = runpy.run_path(str(Path(__file__).with_name("verify-licenses.py")))
root = checks['ROOT']


class LicenseTests(unittest.TestCase):
    def test_index(self):
        notice = checks['verify_source']()
        for token in (b'GPL-3.0-or-later', b'github.com/egoist/mygo', b'org.slf4j:slf4j-api',
                      b'MttVDD-LICENSE.txt', b'nefcon-LICENSE.txt', b'opusic-sys', b'libheif-js'):
            self.assertIn(token, notice)

    def test_legacy_and_missing_notice_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            apk = Path(tmp)/'candidate.apk'
            for legacy, version, text in [(True, b'3.5.10', b'expected'), (False, b'1.1.1q', b'expected'),
                                          (False, b'3.5.10', b'wrong')]:
                with zipfile.ZipFile(apk, 'w') as z:
                    if legacy:
                        z.writestr('lib/armeabi-v7a/libcrypto.so', b'')
                    for abi in ('arm64-v8a', 'armeabi-v7a'):
                        z.writestr(f'lib/{abi}/libquickscreen_jni.so', b'OpenSSL ' + version)
                    ndk = 'assets/licenses/NDK-libcxx.txt'
                    z.write(root/'android-tv/app/src/main'/ndk, ndk)
                    z.writestr('assets/OpenSource.txt', text)
                with self.assertRaises(SystemExit):
                    checks['verify'](apk, b'expected')

    def test_only_local_build_number_excluded(self):
        with tempfile.TemporaryDirectory() as tmp:
            lock = Path(tmp)/'Cargo.lock'

            def value(local, upstream):
                lock.write_text(f'name = "quickscreen-win-kit"\nversion = "{local}"\n'
                                f'name = "other"\nversion = "{upstream}"\n')
                return digest(lock)

            self.assertEqual(value('1.1.85', '1.2.3'), value('1.1.86', '1.2.3'))
            self.assertNotEqual(value('1.1.85', '1.2.3'), value('1.1.85', '1.2.4'))
