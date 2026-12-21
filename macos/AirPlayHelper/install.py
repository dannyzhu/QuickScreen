"""Install the locally built helper without replacing an existing program."""
import os
import shutil
import stat
import tempfile
from pathlib import Path

def install():
    base = Path.home()
    folder = base
    for part in ("Library", "Application Support", "QuickScreen", "AirPlay"):
        folder /= part
        folder.mkdir(mode=0o700, exist_ok=True)
        entry = folder.lstat()
        if not stat.S_ISDIR(entry.st_mode) or entry.st_uid != os.getuid() or entry.st_mode & 0o022:
            raise SystemExit(f"Unsafe directory ownership or permissions: {folder}")

    source = Path(__file__).parent / "build" / "quickscreen-airplay"
    target = folder / source.name
    if target.is_symlink() or target.exists():
        raise SystemExit(f"Already exists, leaving untouched: {target}")

    # Same-volume hard link gives atomic create-if-absent semantics.
    with tempfile.TemporaryDirectory(dir=folder) as work:
        staged = Path(work) / source.name
        shutil.copyfile(source, staged)
        staged.chmod(0o700)
        os.link(staged, target)
    print(f"Installed {target}")

if __name__ == "__main__":
    install()
