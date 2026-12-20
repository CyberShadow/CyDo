import os
import sys
from pathlib import Path

root = Path(sys.argv[1])
for directory, dirs, files in os.walk(root):
    seen = {}
    for name in dirs + files:
        path = Path(directory) / name
        if path.is_symlink():
            sys.exit(f"Windows input contains a symlink: {path.relative_to(root)}")
        key = name.casefold()
        if key in seen:
            sys.exit(f"Windows input contains a case collision: {seen[key]} and {path}")
        seen[key] = path
