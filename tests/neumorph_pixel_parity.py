#!/usr/bin/env python3
"""Compare installed hybrid PNG frames against the paired Xcursor pixels.

Development-only audit: requires Pillow and NumPy (already used by the
preserved source generator). Runtime installation never needs either.
Use --strict to make even the three known inverted 48px differences fatal.
"""
from pathlib import Path
import io
import re
import struct
import sys
import zipfile

import numpy as np
from PIL import Image

THEMES = (
    "phinger-cursors-neumorph-light",
    "phinger-cursors-neumorph-dark",
    "phinger-cursors-neumorph-light-left",
    "phinger-neumorph-dark-left-inverted-hybrid",
)
INVERTED = THEMES[-1]
# Existing physical-test package contains three mismatched nominal-48 frames.
# Keep this exception narrow and visible; do not broaden without qualification.
KNOWN_DIFFERENCES = {
    (INVERTED, "pointer", 48),
    (INVERTED, "zoom-in", 48),
    (INVERTED, "zoom-out", 48),
}


def xcursor_frames(data):
    magic, header, _, count = struct.unpack_from("<4I", data)
    assert magic == 0x72756358, "not an Xcursor file"
    for index in range(count):
        kind, nominal, offset = struct.unpack_from("<3I", data, header + index * 12)
        size, kind2, nominal2, _, width, height, x, y, delay = struct.unpack_from(
            "<9I", data, offset)
        assert kind == kind2 == 0xfffd0002 and nominal == nominal2
        argb = np.frombuffer(data, dtype="<u4", offset=offset + size,
                             count=width * height).reshape(height, width)
        yield nominal, width, height, x, y, delay, argb


def field(meta, name):
    match = re.search(r"(?m)^" + re.escape(name) + r"\s*=\s*([0-9.]+)", meta)
    assert match, name
    return float(match.group(1))


def check_shape(xcursor, hlc):
    with zipfile.ZipFile(hlc) as package:
        meta = package.read("meta.hl").decode()
        nominal_factor = field(meta, "nominal_size")
        hotspot_x = field(meta, "hotspot_x")
        hotspot_y = field(meta, "hotspot_y")
        definitions = [
            (int(size), png.strip(), int(delay) if delay else 0)
            for size, png, delay in re.findall(
                r"(?m)^define_size\s*=\s*(\d+)\s*,\s*([^,\n]+)(?:\s*,\s*(\d+))?",
                meta)
        ]
        frames = list(xcursor_frames(xcursor.read_bytes()))
        assert len(definitions) == len(frames), xcursor
        for (nominal, width, height, x, y, delay, argb), (size, png, interval) in zip(
                frames, definitions):
            assert nominal == round(size * nominal_factor), (xcursor, nominal, size)
            assert delay == interval, (xcursor, nominal, delay, interval)
            with Image.open(io.BytesIO(package.read(png))) as opened:
                rgba = np.asarray(opened.convert("RGBA"), dtype=np.int32)
            ph, pw = rgba.shape[:2]
            ox = round(pw * hotspot_x) - x
            oy = round(ph * hotspot_y) - y
            assert ox >= 0 and oy >= 0 and ox + width <= pw and oy + height <= ph, (
                xcursor, nominal, ox, oy)
            cropped = rgba[oy:oy + height, ox:ox + width, :]
            expected = np.stack((argb >> 16 & 255, argb >> 8 & 255,
                                 argb & 255, argb >> 24 & 255), axis=2).astype(np.int32)
            premultiplied = (cropped[:, :, :3] * cropped[:, :, 3:] + 127) // 255
            rgb_errors = np.any(np.abs(premultiplied - expected[:, :, :3]) > 1, axis=2)
            alpha_errors = np.abs(cropped[:, :, 3] - expected[:, :, 3]) > 1
            if np.any(rgb_errors | alpha_errors):
                yield nominal, int(np.count_nonzero(rgb_errors | alpha_errors))


def run(root, strict):
    differences = set()
    counts = {}
    for theme in THEMES:
        directory = root / theme
        assert directory.is_dir(), directory
        checked = 0
        for xcursor in sorted((directory / "cursors").iterdir()):
            if not xcursor.is_file() or xcursor.is_symlink():
                continue
            hlc = directory / "hyprcursors" / (xcursor.name + ".hlc")
            assert hlc.is_file(), hlc
            checked += 1
            for nominal, pixel_count in check_shape(xcursor, hlc):
                key = (theme, xcursor.name, nominal)
                differences.add(key)
                print(f"DIFFERENT: {theme}/{xcursor.name} nominal={nominal} "
                      f"pixels={pixel_count}")
        counts[theme] = checked
        assert checked == 44, (theme, checked)

    unexpected = differences - KNOWN_DIFFERENCES
    assert not unexpected, f"new pixel parity defects: {sorted(unexpected)}"
    if strict:
        assert not differences, f"pixel parity not exact: {sorted(differences)}"
    else:
        assert differences == KNOWN_DIFFERENCES, (
            f"known divergence inventory changed; investigate: {sorted(differences)}")
    print(f"PASS: {sum(counts.values())} native/Xcursor shapes audited"
          + (" (strict parity)" if strict else
             "; three explicitly documented differences remain"))


if __name__ == "__main__":
    args = sys.argv[1:]
    strict = "--strict" in args
    args = [arg for arg in args if arg != "--strict"]
    assert len(args) <= 1, "usage: neumorph_pixel_parity.py [root] [--strict]"
    run(Path(args[0]) if args else Path("zig-out/share/icons"), strict)
