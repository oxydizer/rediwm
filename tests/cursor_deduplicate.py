#!/usr/bin/env python3
"""Deduplicate cursor assets in a new, private development staging tree."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import stat
from cursor_storage_audit import THEMES


def inventory(root):
    result = {}
    for theme in THEMES:
        directory = root / theme
        if not (directory / "cursors").is_dir():
            raise ValueError(f"missing theme: {directory}")
        for folder in ("cursors", "hyprcursors"):
            parent = directory / folder
            if parent.is_symlink():
                raise ValueError(f"unexpected directory symlink: {parent}")
            for path in sorted(parent.glob("*")):
                info = path.lstat()
                if stat.S_ISLNK(info.st_mode):
                    continue
                if not stat.S_ISREG(info.st_mode):
                    raise ValueError(f"unexpected asset: {path}")
                result[path.relative_to(root)] = (
                    folder, info.st_size, stat.S_IMODE(info.st_mode),
                    hashlib.sha256(path.read_bytes()).digest())
    return result


def unique_bytes(root, paths):
    seen = set()
    total = 0
    for relative in paths:
        info = (root / relative).stat()
        key = (info.st_dev, info.st_ino)
        if key not in seen:
            seen.add(key)
            total += info.st_size
    return total


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    source = args.source.resolve()
    destination = args.destination.resolve()
    if destination.exists() or source in destination.parents:
        parser.error("destination must be new and outside source")
    before = inventory(source)
    shutil.copytree(source, destination, symlinks=True)
    if inventory(destination) != before:
        raise ValueError("staging copy differs from source")
    initial = unique_bytes(destination, before)
    groups = {}
    linked = 0
    for relative, key in before.items():
        path = destination / relative
        canonical = groups.setdefault(key, path)
        if canonical == path:
            continue
        if canonical.read_bytes() != path.read_bytes():
            raise ValueError("hash collision")
        if os.path.samefile(canonical, path):
            continue
        # Create a temporary hardlink before replacing the private staged file.
        temporary = path.with_name(path.name + ".dedup-tmp")
        os.link(canonical, temporary)
        try:
            os.replace(temporary, path)
        finally:
            if temporary.exists():
                temporary.unlink()
        linked += 1
    if inventory(destination) != before:
        raise ValueError("deduplication changed asset contents or modes")
    final = unique_bytes(destination, before)
    print(f"PASS: {len(before)} regular cursor assets preserved")
    print(f"Hardlinks created: {linked}")
    print(f"Unique payload bytes: {initial} -> {final}")
    print(f"Saved {initial-final} bytes")


if __name__ == "__main__":
    main()
