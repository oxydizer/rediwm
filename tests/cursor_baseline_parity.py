#!/usr/bin/env python3
"""Verify optimized themes against an independently built baseline."""
import argparse
from pathlib import Path
import struct
from cursor_storage_audit import THEMES


def frames(path):
    data = path.read_bytes()
    magic, header, _, count = struct.unpack_from("<4I", data)
    assert magic == 0x72756358, path
    for i in range(count):
        kind, nominal, offset = struct.unpack_from("<3I", data, header+12*i)
        length, actual, subtype, _, w, h, x, y, delay = struct.unpack_from("<9I", data, offset)
        assert kind == actual == 0xfffd0002 and subtype == nominal, path
        pixels = data[offset+length:offset+length+4*w*h]
        assert len(pixels) == 4*w*h and x < w and y < h, path
        # Coordinates relative to the hotspot; retain every nonzero word.
        yield nominal, delay, {
            (j % w-x, j // w-y): pixel
            for j, (pixel,) in enumerate(struct.iter_unpack("<I", pixels))
            if pixel
        }


def compare(old, new):
    count = 0
    for theme in THEMES:
        a, b = old / theme, new / theme
        paths = {p.relative_to(a) for p in a.rglob("*")}
        assert paths == {p.relative_to(b) for p in b.rglob("*")}, theme
        for relative in sorted(paths):
            p, q = a / relative, b / relative
            assert p.is_symlink() == q.is_symlink(), relative
            if p.is_symlink():
                assert p.readlink() == q.readlink(), relative
            elif p.is_dir():
                assert q.is_dir(), relative
            elif relative.parts[0] == "cursors":
                assert list(frames(p)) == list(frames(q)), (theme, relative)
                count += 1
            else:
                assert p.read_bytes() == q.read_bytes(), (theme, relative)
    print(f"PASS: {count} Xcursor shapes preserve hotspot-relative pixels, sizes and timing; other assets and aliases unchanged")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("optimized", type=Path)
    args = parser.parse_args()
    compare(args.baseline, args.optimized)
