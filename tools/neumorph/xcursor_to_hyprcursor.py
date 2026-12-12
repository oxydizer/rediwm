#!/usr/bin/env python3
"""Build native .hlc files from an already-qualified Xcursor raster baseline.

This does not recreate Neumorph from SVG or recover the inverted dark-left
editable artwork. Reference metadata is required. Generate into a separate
directory; never overwrite the owner-approved hybrid archive.
"""
from pathlib import Path
import argparse
import re
import struct
import zlib
import zipfile


def frames(data):
    magic, header, _, count = struct.unpack_from("<4I", data)
    if magic != 0x72756358:
        raise ValueError("not an Xcursor file")
    for i in range(count):
        kind, nominal, offset = struct.unpack_from("<3I", data, header + i * 12)
        size, kind2, nominal2, _, width, height, hot_x, hot_y, delay = struct.unpack_from(
            "<9I", data, offset)
        if kind != kind2 or nominal != nominal2 or kind != 0xfffd0002:
            raise ValueError("invalid Xcursor frame header")
        if not (0 <= hot_x < width and 0 <= hot_y < height):
            raise ValueError("invalid Xcursor hotspot")
        pixels = struct.unpack_from(f"<{width * height}I", data, offset + size)
        yield nominal, width, height, hot_x, hot_y, delay, pixels


def png_chunk(name, payload):
    return (struct.pack(">I", len(payload)) + name + payload +
            struct.pack(">I", zlib.crc32(name + payload)))


def encode_png(canvas_size, offset_x, offset_y, width, height, pixels):
    # Xcursor ARGB is premultiplied; PNG RGBA has straight color channels.
    stride = canvas_size * 4
    rgba = bytearray(stride * canvas_size)
    for y in range(height):
        for x in range(width):
            argb = pixels[y * width + x]
            alpha = argb >> 24
            if not alpha:
                continue
            red = (argb >> 16) & 255
            green = (argb >> 8) & 255
            blue = argb & 255
            index = (y + offset_y) * stride + (x + offset_x) * 4
            rgba[index:index + 4] = bytes((
                min(255, round(red * 255 / alpha)),
                min(255, round(green * 255 / alpha)),
                min(255, round(blue * 255 / alpha)), alpha,
            ))
    scanlines = b"".join(b"\x00" + rgba[y * stride:(y + 1) * stride]
                         for y in range(canvas_size))
    header = struct.pack(">2I5B", canvas_size, canvas_size, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", header) +
            png_chunk(b"IDAT", zlib.compress(scanlines, 9)) +
            png_chunk(b"IEND", b""))


def get_number(metadata, key):
    match = re.search(r"(?m)^" + re.escape(key) + r"\s*=\s*([0-9.]+)", metadata)
    if match is None:
        raise ValueError(f"missing {key} in Hyprcursor metadata")
    return float(match.group(1))


def rebuild_shape(xcursor, reference, destination):
    with zipfile.ZipFile(reference) as original:
        metadata = original.read("meta.hl")
    text = metadata.decode("utf-8")
    factor = get_number(text, "nominal_size")
    hotspot_x = get_number(text, "hotspot_x")
    hotspot_y = get_number(text, "hotspot_y")
    sizes = [(int(size), name.strip(), int(delay) if delay else 0)
             for size, name, delay in re.findall(
                 r"(?m)^define_size\s*=\s*(\d+)\s*,\s*([^,\n]+)(?:\s*,\s*(\d+))?", text)]
    source = list(frames(xcursor.read_bytes()))
    if len(sizes) != len(source):
        raise ValueError(f"frame count mismatch: {xcursor}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(destination, "w") as output:
        for (size, png_name, interval), (nominal, width, height, x, y, delay, pixels) in zip(sizes, source):
            if nominal != round(size * factor) or delay != interval:
                raise ValueError(f"size or delay mismatch: {xcursor} nominal {nominal}")
            ox = round(size * hotspot_x) - x
            oy = round(size * hotspot_y) - y
            if ox < 0 or oy < 0 or ox + width > size or oy + height > size:
                raise ValueError(f"out-of-bounds hotspot: {xcursor} nominal {nominal}")
            info = zipfile.ZipInfo(png_name, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            output.writestr(info, encode_png(size, ox, oy, width, height, pixels), compresslevel=9)
        info = zipfile.ZipInfo("meta.hl", date_time=(1980, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        output.writestr(info, metadata, compresslevel=9)


def run(theme, destination):
    if theme.resolve() == destination.resolve() or theme.resolve() in destination.resolve().parents:
        raise ValueError("destination must be outside the reference theme")
    count = 0
    for xcursor in sorted((theme / "cursors").iterdir()):
        if not xcursor.is_file() or xcursor.is_symlink():
            continue
        reference = theme / "hyprcursors" / f"{xcursor.name}.hlc"
        if not reference.is_file():
            raise FileNotFoundError(reference)
        rebuild_shape(xcursor, reference, destination / f"{xcursor.name}.hlc")
        count += 1
    if count != 44:
        raise ValueError(f"expected 44 shapes, got {count}")
    print(f"Wrote {count} Hyprcursor archives into {destination}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("theme", type=Path, help="installed hybrid theme directory")
    parser.add_argument("destination", type=Path, help="new output directory (never in theme)")
    options = parser.parse_args()
    run(options.theme, options.destination)
