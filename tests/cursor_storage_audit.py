#!/usr/bin/env python3
"""Read-only cursor storage audit. No third-party Python dependencies."""
import argparse
from collections import defaultdict
import hashlib
from pathlib import Path
import struct

THEMES = (
    "phinger-cursors-dark", "phinger-cursors-dark-left",
    "phinger-cursors-light", "phinger-cursors-light-left",
    "phinger-cursors-neumorph-dark", "phinger-cursors-neumorph-light",
    "phinger-cursors-neumorph-light-left",
    "phinger-neumorph-dark-left-inverted-hybrid",
)


def audit_xcursor(data):
    magic, header, _, count = struct.unpack_from("<4I", data)
    if magic != 0x72756358 or header < 16 or header + count * 12 > len(data):
        raise ValueError("invalid Xcursor header")
    crop = repeats = 0
    previous = {}
    seen_offsets = set()
    for i in range(count):
        kind, nominal, offset = struct.unpack_from("<3I", data, header + i * 12)
        if kind != 0xfffd0002:
            continue
        length, actual, subtype, _, w, h, x, y, delay = struct.unpack_from(
            "<9I", data, offset)
        end = offset + length + 4 * w * h
        if (actual != kind or subtype != nominal or length < 36
                or not w or not h or x >= w or y >= h or end > len(data)):
            raise ValueError("invalid Xcursor image")
        pixels = memoryview(data)[offset + length:end]
        # Keep the hotspot and every nonzero pixel, including RGB under alpha=0.
        left = right = x
        top = bottom = y
        for j, (pixel,) in enumerate(struct.iter_unpack("<I", pixels)):
            if pixel:
                row, col = divmod(j, w)
                left, right = min(left, col), max(right, col)
                top, bottom = min(top, row), max(bottom, row)
        if offset not in seen_offsets:
            crop += 4 * (w * h - (right-left+1) * (bottom-top+1))
            seen_offsets.add(offset)
        key = (w, h, x, y, hashlib.sha256(pixels).digest())
        prior = previous.get(nominal)
        # Independent estimate; do not add to crop savings.
        if prior and prior[0] == key and prior[1] and delay and prior[1]+delay <= 0xffffffff:
            if offset != prior[2]:
                repeats += 48 + len(pixels)
            previous[nominal] = (key, prior[1]+delay, offset)
        else:
            previous[nominal] = (key, delay, offset)
    return crop, repeats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, nargs="?", default=Path("zig-out/share/icons"))
    args = parser.parse_args()
    groups = defaultdict(list)
    total = [0, 0, 0, 0]
    for theme in THEMES:
        directory = args.root / theme
        if not (directory / "cursors").is_dir():
            raise FileNotFoundError(directory)
        sizes = [0, 0, 0, 0]
        for folder in ("cursors", "hyprcursors"):
            for path in sorted((directory / folder).glob("*")):
                if path.is_symlink() or not path.is_file():
                    continue
                data = path.read_bytes()
                groups[(folder, len(data), hashlib.sha256(data).digest())].append(path)
                if folder == "cursors":
                    sizes[0] += len(data)
                    crop, repeats = audit_xcursor(data)
                    sizes[2] += crop
                    sizes[3] += repeats
                else:
                    sizes[1] += len(data)
        total = [a+b for a,b in zip(total, sizes)]
        print(theme, *sizes, sep="\t")
    print("TOTAL (Xcursor, Hyprcursor, crop, adjacent repeat estimate):", *total)
    duplicate = defaultdict(int)
    for (folder, size, _), paths in groups.items():
        if len(paths) > 1:
            duplicate[folder] += size * (len(paths)-1)
            print("IDENTICAL", size, *(str(p.relative_to(args.root)) for p in paths))
    print("DUPLICATE BYTES (logical, before accounting for existing hardlinks):", dict(duplicate))
    print("Savings estimates overlap; do not sum them.")


if __name__ == "__main__":
    main()
