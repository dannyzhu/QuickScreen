"""Verify the complete offline receiver payload and every dynamically bound symbol."""
from pathlib import Path
import re
import struct
import subprocess
import sys

arch, stage = sys.argv[1], Path(sys.argv[2])
source = Path(__file__).resolve().parents[1]/'windows/internal'

for name in ('quickscreen-airplay.exe','libmpv-2.dll','vulkan-1.dll','Qsengine.dll'):
    with (stage/name).open('rb') as pe:
        pe.seek(60)
        pe.seek(struct.unpack('<I', pe.read(4))[0])
        sig, cpu = struct.unpack('<4sH', pe.read(6))
        if sig != b'PE\0\0' or cpu != {'x64':0x8664,'arm64':0xaa64}[arch]:
            raise SystemExit('Unexpected receiver architecture: ' + name)
for name in ('AirPlayLicenses/UxPlay.txt','AirPlayLicenses/FFmpeg.txt',
             'player-licenses/LICENSE.LGPL','player-licenses/Vulkan.txt'):
    if (stage/name).stat().st_size == 0:
        raise SystemExit('Empty notice: ' + name)

def verify(name, required):
    if not required:
        raise SystemExit('Missing required API declarations for ' + name)
    table = subprocess.check_output(['llvm-readobj','--coff-exports',str(stage/name)])
    symbols = set(re.findall(r'^\s*Name: (\w+)',table.decode('utf-8','replace'),re.M))
    missing = sorted(set(required) - symbols)
    if missing:
        raise SystemExit(name + ' missing ' + ', '.join(missing))
    print(f'{name}: {len(required)} required exports present')

native = (source/'direct/native.go').read_text(encoding='utf-8')
verify('Qsengine.dll',re.findall(r'"(qs_\w+)"\s*:',native))
bindings = (source/'player/mpv.go').read_text(encoding='utf-8')
block = re.search(r'var mpvSymbols\s*=\s*\[\]string\{([^}]+)\}',bindings)
verify('libmpv-2.dll',['mpv_'+n for n in re.findall(r'"(\w+)"',block[1])])
verify('vulkan-1.dll',['vkGetInstanceProcAddr'])
