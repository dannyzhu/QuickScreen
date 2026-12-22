"""Generate offline Windows resources from the Mac receiver's settings UI."""
from pathlib import Path
import textwrap
import sys

here = Path(__file__).resolve().parent
src = here.parents[2] / "macos/Sources/QuickScreenSystem"

def read(part):
    swift = (src / f"ReceiverSettings{part}.swift").read_text()
    return textwrap.dedent(swift.split('#"""\n')[1].split('"""#')[0]).rstrip()

def emit(path, data):
    if "--check" in sys.argv:
        if path.read_bytes() != data:
            raise SystemExit(f"Stale receiver resource: {path.name}. Run python3 {Path(__file__).name}")
    else:
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(data)

html = read("Page").replace(r"\#(receiverStyle)", read("Style")).replace(r"\#(receiverPageLogic)", read("Logic"))
for a,b in [("QuickScreen Mac","QuickScreen Windows"),("Mac receiver","Windows receiver"),
            ("Mac 接收服务","Windows 接收服务"),("this Mac","this PC"),("这台 Mac","这台电脑"),
            ("本机 Mac","本机"),("⌘K","Ctrl+K"), ("macOS · QuickScreen Direct","Windows · QuickScreen Direct"),
            ("HEIC / HEIF，","HEIC / HEIF（需系统支持 HEIF，转换为 SDR），"),
            ("HEIC/HEIF up to","HEIC/HEIF (requires system HEIF support, saved as SDR) up to")]:
    html = html.replace(a,b)
emit(here/"settings.html", (html+"\n").encode())
for photo in (src/"StandbyAssets/wallpapers").glob("*.jpg"):
    emit(here/"wallpapers"/photo.name, photo.read_bytes())
