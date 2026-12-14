#!/usr/bin/env python3
"""Compare installed bundled Xcursor variants at every size and frame."""
from pathlib import Path
import struct
import sys


def frames(path):
    data = path.read_bytes()
    magic, header, version, count = struct.unpack_from("<4I", data)
    assert magic == 0x72756358, path
    result = []
    for i in range(count):
        kind, nominal, offset = struct.unpack_from("<3I", data, header + i * 12)
        assert kind == 0xfffd0002, path
        size, kind2, subtype, ver, w, h, x, y, delay = struct.unpack_from("<9I", data, offset)
        assert kind2 == kind and subtype == nominal, path
        assert x < w and y < h, path
        pixels = struct.unpack_from(f"<{w*h}I", data, offset + size)
        result.append((nominal, w, h, x, y, delay, pixels))
    return result


def run(root):
    for appearance in ("light", "dark"):
        right = root / f"phinger-cursors-{appearance}" / "cursors"
        left = root / f"phinger-cursors-{appearance}-left" / "cursors"
        names = {p.name for p in right.iterdir()}
        assert names == {p.name for p in left.iterdir()}
        assert {"default", "wait", "ne-resize", "nwse-resize"} <= names
        for name in sorted(names):
            r, l = right / name, left / name
            assert r.is_symlink() == l.is_symlink(), name
            if r.is_symlink():
                assert r.readlink() == l.readlink(), name
                assert r.exists() and l.exists(), name
                continue
            rf, lf = frames(r), frames(l)
            assert len(rf) == len(lf) and rf, name
            preserve = name.endswith("-resize") or name in ("up", "down", "left", "right")
            for original, actual in zip(rf, lf):
                n, w, h, x, y, delay, pixels = original
                if preserve:
                    expected = original
                else:
                    mirrored = tuple(p for row in range(h)
                                     for p in reversed(pixels[row*w:(row+1)*w]))
                    expected = (n, w, h, w-1-x, y, delay, mirrored)
                assert actual == expected, (appearance, name, n)
    print("PASS: bundled cursor handedness, direction, hotspots, frames and aliases")


if __name__ == "__main__":
    run(Path(sys.argv[1]) if len(sys.argv) > 1 else Path("zig-out/share/icons"))
