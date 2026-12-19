"""Generate exact NSIS cleanup instructions from the staged Windows payload."""
import sys
from pathlib import Path

root, destination = map(Path, sys.argv[1:])
if not root.is_dir():
    raise SystemExit("Missing Windows payload")
entries = sorted(root.rglob("*"), key=lambda p: (-len(p.parts), str(p)))
with destination.open("w", encoding="utf-8-sig") as output:
    for path in entries:
        relative = str(path.relative_to(root)).replace("/", "\\")
        if path.is_symlink() or any(c in relative for c in '*?"$:\r\n'):
            raise SystemExit(f"Invalid Windows payload path {relative!r}")
        verb = "RMDir" if path.is_dir() else "Delete"
        print(f'{verb} "$INSTDIR\\{relative}"', file=output)
