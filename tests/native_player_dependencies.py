#!/usr/bin/env python3
"""Check that programs without GIO or GLib do not link them again."""
import re
import subprocess
import sys
from pathlib import Path


def needed(binary):
    output = subprocess.check_output(["readelf", "-d", str(binary)], text=True)
    return re.findall(r"\(NEEDED\).*?\[([^\]]+)\]", output)


def main():
    prefix = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin")
    cases = {
        "rediwm": ("libgio-", "libglib-", "libgobject-"),
        "rediwm-player": ("libgio-", "libglib-", "libgobject-"),
        "rediwm-transfers": ("libgio-", "libglib-", "libgobject-", "libjson-glib-"),
        "rediwm-files": ("libgio-", "libglib-", "libgobject-", "libgdk_pixbuf-"),
        "rediwm-images": ("libgio-", "libglib-", "libgobject-", "libgdk_pixbuf-"),
        # Poppler's own interface is GLib's.
        "rediwm-pdf": ("libgio-",),
    }
    for program, prohibited in cases.items():
        libs = needed(prefix / program)
        assert libs, f"{program}: no DT_NEEDED records (wrong binary?)"
        unexpected = [lib for lib in libs if lib.startswith(prohibited)]
        assert not unexpected, f"{program}: unwanted direct dependencies: {unexpected}"
        print(f"PASS: {program}: no direct {' / '.join(prohibited)} dependencies")
    print("Transitive libraries and optional helper executables are outside this check.")


if __name__ == "__main__":
    main()
