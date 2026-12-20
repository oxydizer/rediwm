#!/usr/bin/env python3
"""Generate raster migration fixtures and optionally record this host's GdkPixbuf behavior."""
import argparse
import binascii
import csv
import ctypes as C
import ctypes.util
import json
from io import BytesIO
import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import zlib

from PIL import Image, PngImagePlugin, TiffImagePlugin


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", binascii.crc32(kind + data))


def adam7(path, image):
    passes = ((0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4),
              (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2))
    rows = bytearray()
    for x0, y0, dx, dy in passes:
        for y in range(y0, image.height, dy):
            rows.append(0)
            for x in range(x0, image.width, dx):
                rows.extend(image.getpixel((x, y)))
    header = struct.pack(">IIBBBBB", image.width, image.height, 8, 6, 0, 0, 1)
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", header)
                     + png_chunk(b"IDAT", zlib.compress(rows)) + png_chunk(b"IEND", b""))


def offset_gif(path, later):
    """Write a valid animation whose first frame occupies only part of the canvas."""
    buffer = BytesIO()
    first = Image.new("RGBA", (48, 32), (220, 30, 40, 255))
    first.paste((0, 0, 0, 0), (0, 0, 8, 8))
    first.save(buffer, "GIF", duration=500, disposal=2)
    data = bytearray(buffer.getvalue())
    colors = 3 * (2 << (data[10] & 7)) if data[10] & 0x80 else 0
    def image_descriptor(gif, start):
        # Pillow writes an ordinary Graphic Control Extension before this frame.
        while gif[start] == 0x21:
            cursor = start + 2
            while gif[cursor]:
                cursor += gif[cursor] + 1
            start = cursor + 1
        return start

    descriptor = image_descriptor(data, 13 + colors)
    if data[descriptor] != 0x2C or data[-1] != 0x3B:
        raise ValueError("unexpected GIF frame layout")
    struct.pack_into("<HH", data, 6, later.width, later.height)
    struct.pack_into("<HH", data, descriptor + 1, 32, 24)

    buffer = BytesIO()
    later.save(buffer, "GIF", duration=700, disposal=2, include_color_table=True)
    last = bytearray(buffer.getvalue())
    color_bytes = 3 * (2 << (last[10] & 7)) if last[10] & 0x80 else 0
    start = 13 + color_bytes
    second = image_descriptor(last, start)
    if last[second] != 0x2C:
        raise ValueError("unexpected GIF image descriptor")
    if not last[second + 9] & 0x80:
        # The standalone encoder used a global table. Carry it with the appended frame.
        if not color_bytes:
            raise ValueError("GIF frame has no color table")
        last[second + 9] = (last[second + 9] & 0x78) | 0x80 | (last[10] & 7)
        last[second + 10:second + 10] = last[13:start]
    path.write_bytes(data[:-1] + last[start:])


def is_heic(path):
    if not path.is_file():
        return False
    with path.open("rb") as file:
        header = file.read(4096)
    if len(header) < 16 or header[4:8] != b"ftyp":
        return False
    length = int.from_bytes(header[0:4], "big")
    if length < 16 or length > len(header):
        return False
    brands = [header[8:12], *(header[i:i + 4] for i in range(16, length, 4))]
    return any(brand in (b"heic", b"heix", b"hevc", b"hevx") for brand in brands)


def generate(directory):
    rgba = Image.new("RGBA", (320, 160))
    for box, color in (
        ((0, 0, 160, 80), (240, 30, 20, 255)),
        ((160, 0, 320, 80), (20, 210, 40, 128)),
        ((0, 80, 160, 160), (20, 60, 230, 0)),
        ((160, 80, 320, 160), (245, 190, 30, 255)),
    ):
        rgba.paste(color, box)
    rgb = rgba.convert("RGB")
    cases = []

    def note(name, purpose, status="fixture"):
        cases.append(dict(file=name, purpose=purpose, status=status))

    def save(image, name, purpose, **kwargs):
        image.save(directory / name, **kwargs)
        note(name, purpose)

    save(rgb, "opaque.png", "simple viewer native PNG")
    save(rgba, "alpha.png", "premultiplied alpha, including fully transparent colored pixels")
    save(rgb, "color-key.png", "RGB PNG tRNS transparency", transparency=(20, 60, 230))
    palette = rgb.quantize(colors=4)
    save(palette, "palette.png", "indexed PNG with transparent palette entry", transparency=palette.getpixel((1, 100)))
    adam7(directory / "adam7.png", rgba)
    note("adam7.png", "interlaced RGBA PNG")
    exif = Image.Exif()
    exif[274] = 6
    save(rgb, "oriented.png", "PNG eXIf quarter turn", exif=exif)
    save(rgb, "baseline.jpg", "RGB JPEG, check color blocks with tolerance", quality=94)
    save(rgb, "progressive.jpg", "progressive JPEG", quality=94, progressive=True)
    save(rgb, "oriented.jpg", "JPEG EXIF quarter turn", quality=94, exif=exif)
    exif[274] = 2
    save(rgb, "mirrored.jpg", "JPEG EXIF mirror", quality=94, exif=exif)
    save(rgb.convert("CMYK"), "cmyk.jpg", "CMYK JPEG")
    cache_meta = PngImagePlugin.PngInfo()
    cache_meta.add_text("Thumb::URI", "file:///rediwm-raster-fixtures/alpha.png")
    cache_meta.add_text("Thumb::MTime", "1700000000")
    cache_meta.add_text("Thumb::Size", "1234")
    save(rgba.resize((128, 64)), "cache-metadata.png", "freedesktop cache PNG text fields", pnginfo=cache_meta)
    save(rgb, "legacy.bmp", "legacy RGB bitmap")
    save(rgba, "alpha.tiff", "TIFF with alpha")
    tiff_orientation = TiffImagePlugin.ImageFileDirectory_v2()
    tiff_orientation[274] = 6
    save(rgb, "oriented.tiff", "TIFF orientation swaps dimensions", tiffinfo=tiff_orientation)
    page_two = Image.new("RGBA", (75, 53), (120, 20, 140, 255))
    save(rgba, "multi-page.tiff", "TIFF preview shows page one, not the added page",
         save_all=True, append_images=[page_two], compression="tiff_deflate")
    icon = rgba.crop((0, 0, 160, 160))
    save(icon, "multi-size.ico", "PNG-backed ICO with several embedded dimensions", sizes=[(16, 16), (32, 32), (48, 48)])
    save(icon, "dib.ico", "bitmap-backed ICO", sizes=[(32, 32)], bitmap_format="bmp")
    save(rgb, "legacy.ppm", "binary P6 RGB PNM")
    save(rgb.convert("L"), "gray.pgm", "binary P5 grayscale PNM")
    (directory / "ascii.pnm").write_bytes(b"P3\n2 1\n255\n255 0 0 0 0 255\n")
    note("ascii.pnm", "ASCII P3 RGB PNM")
    later = Image.new("RGBA", rgba.size, (110, 20, 130, 255))
    save(rgba, "animated.gif", "static preview of an animated GIF", save_all=True,
         append_images=[later], duration=[500, 700], loop=0, disposal=2)
    offset_gif(directory / "offset-first.gif", later)
    note("offset-first.gif", "animated GIF first frame has transparent pixels and a nonzero canvas offset")
    exif[274] = 6
    for name, image, kwargs, purpose in (
        ("alpha.webp", rgba, {"lossless": True}, "lossless WebP with alpha"),
        ("animated.webp", rgba, {"lossless": True, "save_all": True, "append_images": [later],
                                "duration": [500, 700], "loop": 0}, "static preview of animated WebP"),
        ("alpha.avif", rgba, {}, "optional AVIF loader with alpha"),
        ("oriented.avif", rgba, {"exif": exif}, "AVIF with EXIF orientation metadata"),
        ("animated.avif", rgba, {"save_all": True, "append_images": [later],
                                 "duration": [500, 700]}, "AVIF sequence for legacy fallback"),
    ):
        try:
            save(image, name, purpose, **kwargs)
        except (KeyError, OSError, ValueError):
            (directory / name).unlink(missing_ok=True)
            note(name, purpose, "encoder-unavailable")
    magick = shutil.which("magick") or shutil.which("convert")
    heif_enc = shutil.which("heif-enc")
    heic = directory / "still.heic"
    png = str(directory / "opaque.png")
    encoders = []
    if heif_enc:
        encoders.append([heif_enc, png, "-o", str(heic)])
    if magick:
        encoders.append([magick, png, "HEIC:" + str(heic)])
    for encoder in encoders:
        code = subprocess.run(encoder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode
        if code == 0 and is_heic(heic):
            break
        # Some decode-only builds return success and write PNG instead.
        heic.unlink(missing_ok=True)
    if is_heic(heic):
        note("still.heic", "optional HEIC loader")
        shutil.copyfile(heic, directory / "still.heif")
        note("still.heif", "same HEIC container with .heif suffix")
    else:
        note("still.heic", "optional HEIC loader", "encoder-unavailable")
        note("still.heif", "same container with .heif suffix", "encoder-unavailable")
    # A valid, highly compressed 18 Mi-pixel image crosses the Files PNG source
    # budget but stays below Images' 32 Mi-pixel budget.
    save(Image.new("RGB", (4608, 4096), (71, 130, 216)), "large.png", "Files and Images differ at the source pixel limit")
    save(Image.new("RGB", (4608, 4096), (71, 130, 216)), "large.jpg", "Files permits a scaled large JPEG")
    data = (directory / "alpha.png").read_bytes()
    (directory / "truncated.png").write_bytes(data[:len(data) // 2])
    note("truncated.png", "ordinary truncated download; record whether this loader accepts partial input")
    (directory / "invalid.png").write_bytes(b"not an image\n")
    note("invalid.png", "incorrect file contents must fail without losing the worker")
    return cases


class GdkProbe:
    """Observe the installed library, not a substitute for RediWM native tests."""

    def __init__(self):
        def lib(name):
            return C.CDLL(C.util.find_library(name) or ("lib" + name + ".so"))

        def bind(dll, name, result, *args):
            fn = getattr(dll, name)
            fn.restype, fn.argtypes = result, args
            return fn

        gdk, glib, obj = lib("gdk_pixbuf-2.0"), lib("glib-2.0"), lib("gobject-2.0")
        ptr, integer, string = C.c_void_p, C.c_int, C.c_char_p
        err = C.POINTER(ptr)
        self.size_cb = C.CFUNCTYPE(None, ptr, integer, integer, ptr)
        self.new = bind(gdk, "gdk_pixbuf_loader_new", ptr)
        self.write = bind(gdk, "gdk_pixbuf_loader_write", integer, ptr, string, C.c_size_t, err)
        self.close = bind(gdk, "gdk_pixbuf_loader_close", integer, ptr, err)
        self.pixbuf = bind(gdk, "gdk_pixbuf_loader_get_pixbuf", ptr, ptr)
        self.set_size = bind(gdk, "gdk_pixbuf_loader_set_size", None, ptr, integer, integer)
        self.connect = bind(obj, "g_signal_connect_data", C.c_ulong, ptr, string, self.size_cb, ptr, ptr, C.c_uint)
        self.orient = bind(gdk, "gdk_pixbuf_apply_embedded_orientation", ptr, ptr)
        self.width = bind(gdk, "gdk_pixbuf_get_width", integer, ptr)
        self.height = bind(gdk, "gdk_pixbuf_get_height", integer, ptr)
        self.alpha = bind(gdk, "gdk_pixbuf_get_has_alpha", integer, ptr)
        self.option = bind(gdk, "gdk_pixbuf_get_option", string, ptr, string)
        self.unref = bind(obj, "g_object_unref", None, ptr)
        self.error_free = bind(glib, "g_error_free", None, ptr)
        self.version = ".".join(str(C.c_uint.in_dll(gdk, f"gdk_pixbuf_{part}_version").value)
                                for part in ("major", "minor", "micro"))

    def decode(self, path, edge):
        data = path.read_bytes()
        loader = self.new()
        closed = False
        too_large = False
        limit = 32 << 20

        @self.size_cb
        def size_prepared(active, width, height, _):
            nonlocal too_large
            if not (0 < width <= 32768 and 0 < height <= 32768) or width * height > limit:
                too_large = True
                self.set_size(active, 1, 1)
            elif edge:
                scale = min(1.0, edge / width, edge / height)
                self.set_size(active, max(1, int(width * scale + 0.5)), max(1, int(height * scale + 0.5)))

        def call(fn, *args):
            error = C.c_void_p()
            ok = fn(*args, C.byref(error))
            if error:
                self.error_free(error)
            return ok

        def rejected():
            return ("image-too-large" if too_large else "unavailable-or-rejected", "", "", "", "", "")

        try:
            self.connect(loader, b"size-prepared", size_prepared, None, None, 0)
            for chunk in (data[:4096], data[4096:]):
                if chunk and (not call(self.write, loader, chunk, len(chunk)) or too_large):
                    return rejected()
            closed = True
            if not call(self.close, loader) or too_large:
                return rejected()
            raw = self.pixbuf(loader)
            if not raw:
                return rejected()
            oriented = self.orient(raw)
            if not oriented:
                return ("orientation-failed", "", "", "", "", "")
            try:
                return ("decoded", self.width(oriented), self.height(oriented), self.alpha(oriented),
                        self.option(raw, b"tEXt::Thumb::MTime") or b"",
                        self.option(raw, b"tEXt::Thumb::Size") or b"")
            finally:
                self.unref(oriented)
        finally:
            if not closed:
                self.close(loader, None)
            self.unref(loader)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="new directory; existing files are never overwritten")
    parser.add_argument("--probe-gdk", action="store_true", help="also record local GdkPixbuf support in TSV")
    args = parser.parse_args()
    args.directory.mkdir()
    cases = generate(args.directory)
    (args.directory / "fixtures.json").write_text(json.dumps(cases, indent=2) + "\n")
    if args.probe_gdk:
        probe = GdkProbe()
        (args.directory / "probe-host.json").write_text(json.dumps({
            "os": platform.system(), "release": platform.release(), "gdk_pixbuf": probe.version,
            "source_pixel_limit": 32 << 20,
            "loader_cache_override": os.environ.get("GDK_PIXBUF_MODULE_FILE"),
        }, indent=2) + "\n")
        with (args.directory / "gdk-observations.tsv").open("w", newline="") as out:
            writer = csv.writer(out, delimiter="\t", lineterminator="\n")
            writer.writerow(("file", "requested_edge", "result", "width", "height", "alpha", "Thumb::MTime", "Thumb::Size"))
            for case in cases:
                name = case["file"]
                for edge in (0, 128):
                    row = probe.decode(args.directory / name, edge) if case["status"] == "fixture" else (case["status"], "", "", "", "", "")
                    writer.writerow((name, edge, *(x.decode("ascii") if isinstance(x, bytes) else x for x in row)))
    print(args.directory.resolve())


if __name__ == "__main__":
    main()
