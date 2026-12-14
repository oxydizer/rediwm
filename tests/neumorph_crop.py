#!/usr/bin/env python3
"""Derive cropped Xcursor files in a NEW development staging directory."""
import argparse
from pathlib import Path
import shutil
import struct

THEME = "phinger-neumorph-dark-left-inverted-hybrid"


def crop(data):
    magic, header, version, count = struct.unpack_from("<4I", data)
    if magic != 0x72756358 or header != 16 or version != 0x10000:
        raise ValueError("unsupported Xcursor header")
    toc = bytearray()
    chunks = bytearray()
    pos = header + count * 12
    expected = pos
    for i in range(count):
        kind, nominal, offset = struct.unpack_from("<3I", data, header + i*12)
        length, actual, subtype, ver, w, h, x, y, delay = struct.unpack_from("<9I", data, offset)
        end = offset + length + 4*w*h
        if (kind != 0xfffd0002 or actual != kind or subtype != nominal
                or length != 36 or ver != 1 or offset != expected
                or not w or not h or x >= w or y >= h or end > len(data)):
            raise ValueError("unsupported Xcursor chunk")
        expected = end
        pixels = memoryview(data)[offset+36:end]
        left = right = x
        top = bottom = y
        for j, (pixel,) in enumerate(struct.iter_unpack("<I", pixels)):
            if pixel:
                row, col = divmod(j, w)
                left, right = min(left,col), max(right,col)
                top, bottom = min(top,row), max(bottom,row)
        nw, nh = right-left+1, bottom-top+1
        payload = b"".join(pixels[4*(row*w+left):4*(row*w+right+1)]
                           for row in range(top,bottom+1))
        # Reconstruct the original canvas to verify exact pixel preservation.
        restored = bytearray(len(pixels))
        for row in range(nh):
            start = 4*((top+row)*w+left)
            restored[start:start+4*nw] = payload[row*4*nw:(row+1)*4*nw]
        if restored != pixels:
            raise ValueError("crop changed pixels")
        toc.extend(struct.pack("<3I", kind, nominal, pos+len(chunks)))
        chunks.extend(struct.pack("<9I", 36, kind, nominal, ver, nw, nh,
                                  x-left, y-top, delay))
        chunks.extend(payload)
    if expected != len(data):
        raise ValueError("unexpected trailing data")
    return data[:16] + toc + chunks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="baseline icons directory")
    parser.add_argument("destination", type=Path, help="new icons directory")
    args = parser.parse_args()
    source = args.source.resolve()
    destination = args.destination.resolve()
    if destination.exists() or source in destination.parents:
        parser.error("destination must be new and outside source")
    if not (source / THEME / "cursors").is_dir():
        parser.error("missing inverted theme")
    shutil.copytree(source, destination, symlinks=True)
    saved = 0
    for path in sorted((destination / THEME / "cursors").iterdir()):
        if path.is_symlink() or not path.is_file():
            continue
        original = path.read_bytes()
        optimized = crop(original)
        path.write_bytes(optimized)
        saved += len(original)-len(optimized)
    print(f"Saved {saved} bytes in inverted Xcursor theme")


if __name__ == "__main__":
    main()
