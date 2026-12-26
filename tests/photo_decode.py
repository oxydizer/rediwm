#!/usr/bin/env python3
"""JPEG and PNG through the real, sandboxed image worker, against Pillow."""
import io
import struct
import subprocess
import sys
import tempfile
import zlib

from PIL import Image, ImageChops, ImageCms, ImageOps

MAX_PIXELS = 32 << 20
MAX_FULL_PIXELS = 100 << 20
MAX_REDUCED_PIXELS = 128 << 20


def run(helper, kind, data, box=(0, 0), limit=MAX_PIXELS, pipe=False):
    args = [helper, str(box[0]), str(box[1]), str(limit), kind]
    if pipe:
        return subprocess.run(args, input=data, capture_output=True, timeout=7)
    with tempfile.TemporaryFile() as stream:
        stream.write(data)
        stream.seek(0)
        return subprocess.run(args, stdin=stream, capture_output=True, timeout=7)


def wide_png(interlace):
    """120 megapixels of gray, small as a file."""
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    header = struct.pack(">IIBBBBB", 12000, 10000, 8, 0, 0, 0, interlace)
    rows = zlib.compress(bytes(12001) * 10000, 1)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", rows) + chunk(b"IEND", b"")


def pixels(result):
    assert result.returncode == 0, (result.returncode, result.stderr)
    magic, sw, sh, w, h = struct.unpack_from("<4sIIII", result.stdout)
    assert magic == b"RSV1" and len(result.stdout) == 20 + 4 * w * h
    return (sw, sh), Image.frombuffer("RGBA", (w, h), result.stdout[20:], "raw", "BGRA", 0, 1)


def premultiplied(image):
    r, g, b, a = image.convert("RGBA").split()
    return Image.merge("RGBA", [ImageChops.multiply(c, a) for c in (r, g, b)] + [a])


def worst(a, b):
    assert a.size == b.size, (a.size, b.size)
    return max(high for _, high in ImageChops.difference(a, b).getextrema())


def save(image, kind, **options):
    out = io.BytesIO()
    image.save(out, kind, **options)
    return out.getvalue()


def pattern(w, h):
    """Smooth gradients, so JPEG's own loss stays small; no symmetry."""
    x = Image.linear_gradient("L").rotate(90).resize((w, h))
    y = Image.linear_gradient("L").resize((w, h))
    return Image.merge("RGB", (x, y, ImageChops.invert(ImageChops.add(x, y, 2))))


def chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


def exif(orientation):
    tags = Image.Exif()
    tags[0x0112] = orientation
    return tags.tobytes()


def display_p3():
    """A matrix profile with Display P3 primaries (D50 adapted), gamma 2.2."""
    def xyz(*values):
        return b"XYZ \0\0\0\0" + b"".join(struct.pack(">i", round(v * 65536)) for v in values)
    curve = b"curv\0\0\0\0" + struct.pack(">IH", 1, round(2.2 * 256)) + b"\0\0"
    text = b"desc\0\0\0\0" + struct.pack(">I", 3) + b"P3\0" + bytes(79)
    tags = [(b"desc", text + bytes(-len(text) % 4)), (b"cprt", b"text\0\0\0\0-\0\0\0"),
            (b"wtpt", xyz(.9642, 1, .8249)), (b"rXYZ", xyz(.5151, .2412, -.0011)),
            (b"gXYZ", xyz(.2920, .6922, .0419)), (b"bXYZ", xyz(.1571, .0666, .7841)),
            (b"rTRC", curve), (b"gTRC", curve), (b"bTRC", curve)]
    table, body = struct.pack(">I", len(tags)), b""
    for name, data in tags:
        table += name + struct.pack(">II", 128 + 4 + 12 * len(tags) + len(body), len(data))
        body += data
    header = struct.pack(">I4sI4s4s4s", 132 + 12 * len(tags) + len(body), bytes(4), 0x02100000,
                         b"mntr", b"RGB ", b"XYZ ") + bytes(12) + b"acsp" + bytes(28) + xyz(.9642, 1, .8249)[8:]
    return header.ljust(128, b"\0") + table + body


def main(helper):
    rgb = pattern(300, 200)
    rgba = rgb.copy()
    rgba.putalpha(Image.linear_gradient("L").resize(rgb.size))

    pngs = {
        "rgb": save(rgb, "PNG"), "rgba": save(rgba, "PNG"),
        "palette": save(rgb.quantize(200), "PNG"), "palette 4-bit": save(rgb.quantize(9), "PNG", bits=4),
        "palette transparent": save(rgb.quantize(200), "PNG", transparency=3),
        "gray": save(rgb.convert("L"), "PNG"), "gray alpha": save(rgba.convert("LA"), "PNG"),
        "1-bit": save(rgb.convert("1"), "PNG"),
        "color key": save(Image.new("RGB", (40, 20), (9, 8, 7)), "PNG", transparency=(9, 8, 7)),
    }
    for name, data in pngs.items():
        with Image.open(io.BytesIO(data)) as reference:
            want = premultiplied(reference)
        source, got = pixels(run(helper, "png", data))
        assert source == want.size and worst(got, want) <= 1, (name, worst(got, want))
    sixteen = save(Image.new("I;16", (30, 20), 0x8000), "PNG")
    assert pixels(run(helper, "png", sixteen))[1].getpixel((3, 3)) == (128, 128, 128, 255)
    # Pillow cannot write Adam7. 2x2 gray: pass 1 is (0,0), pass 6 is (1,0), pass 7 is row 1.
    adam7 = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 0, 0, 0, 1))
             + chunk(b"IDAT", zlib.compress(b"\0\x10\0\x20\0\x30\x40")) + chunk(b"IEND", b""))
    assert pixels(run(helper, "png", adam7))[1].getchannel(0).tobytes() == b"\x10\x20\x30\x40"
    assert pixels(run(helper, "png", adam7, (1, 1)))[1].getpixel((0, 0))[0] == 0x28
    print("PASS: every PNG kind, transparency and interlacing")

    jpegs = {
        "color": save(rgb, "JPEG", quality=95), "progressive": save(rgb, "JPEG", quality=95, progressive=True),
        "gray": save(rgb.convert("L"), "JPEG", quality=95),
    }
    for name, data in jpegs.items():
        with Image.open(io.BytesIO(data)) as reference:
            want = reference.convert("RGBA")
        for pipe in (False, True):
            source, got = pixels(run(helper, "jpeg", data, pipe=pipe))
            assert source == want.size and worst(got, want) <= 2, (name, worst(got, want))
    cmyk = save(Image.new("CMYK", (40, 20), (0, 255, 255, 0)), "JPEG", quality=95)
    for box in ((0, 0), (20, 20)):
        red = pixels(run(helper, "jpeg", cmyk, box))[1].getpixel((3, 3))
        assert red[0] > 245 and red[1] < 10 and red[2] < 10, red
    print("PASS: color, progressive, gray and CMYK JPEG, from a file and a pipe")

    for kind in ("jpeg", "png"):
        for orientation in range(1, 9):
            data = save(rgb, kind.upper(), exif=exif(orientation), **({"quality": 95} if kind == "jpeg" else {}))
            with Image.open(io.BytesIO(data)) as reference:
                upright = ImageOps.exif_transpose(reference).convert("RGBA")
            source, got = pixels(run(helper, kind, data))
            assert source == upright.size and worst(got, upright) <= 2, (kind, orientation)
            # The filmstrip's box is not square: the turned image must fit it.
            source, got = pixels(run(helper, kind, data, (240, 160)))
            assert source == upright.size and got.width <= 240 and got.height <= 160
            assert 240 in got.size or 160 in got.size, got.size
            small = upright.resize(got.size, Image.Resampling.BOX)
            assert worst(got, small) <= 12, (kind, orientation, worst(got, small))
    print("PASS: all EXIF orientations, full size and in a box")

    profile = display_p3()
    wide = ImageCms.ImageCmsProfile(io.BytesIO(profile))
    want = ImageCms.profileToProfile(rgb, wide, ImageCms.createProfile("sRGB"), renderingIntent=0)
    assert worst(rgb, want) > 20, "the test profile changes nothing"
    _, got = pixels(run(helper, "png", save(rgb, "PNG", icc_profile=profile)))
    assert worst(got.convert("RGB"), want) <= 2, worst(got.convert("RGB"), want)
    data = save(rgb, "JPEG", quality=95, icc_profile=profile)
    with Image.open(io.BytesIO(data)) as reference:  # JPEG's own loss is in both.
        want = ImageCms.profileToProfile(reference.convert("RGB"), wide, ImageCms.createProfile("sRGB"), renderingIntent=0)
    _, got = pixels(run(helper, "jpeg", data))
    assert worst(got.convert("RGB"), want) <= 3, worst(got.convert("RGB"), want)
    srgb = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
    for harmless in (srgb, b"not a profile", profile[:200]):
        _, got = pixels(run(helper, "png", save(rgb, "PNG", icc_profile=harmless)))
        assert worst(got.convert("RGB"), rgb) == 0
    print("PASS: a wide-gamut profile becomes sRGB; sRGB and damaged ones change nothing")

    for orientation, options in ((6, {"exif": exif(6)}), (1, {"icc_profile": profile})):
        data = save(rgb, "WEBP", lossless=True, **options)
        wanted = rgb.transpose(Image.Transpose.ROTATE_270) if orientation == 6 else ImageCms.profileToProfile(rgb, wide, ImageCms.createProfile("sRGB"), renderingIntent=0)
        for box in ((0, 0), (240, 160)):
            source, got = pixels(run(helper, "webp", data, box))
            assert source == wanted.size
            if box == (0, 0):
                assert worst(got.convert("RGB"), wanted) <= 2, orientation
    print("PASS: still WebP with an orientation or a profile")

    large = save(Image.new("RGB", (8000, 6000), (200, 40, 30)), "JPEG")
    source, got = pixels(run(helper, "jpeg", large, (128, 128), MAX_REDUCED_PIXELS))
    assert source == (8000, 6000) and got.size == (128, 96)
    # The same picture at full size, for a caller that asks for wallpapers.
    with tempfile.TemporaryFile() as stream, tempfile.TemporaryFile() as answer:
        stream.write(large)
        stream.seek(0)
        subprocess.run([helper, "0", "0", str(MAX_FULL_PIXELS), "jpeg"], stdin=stream, stdout=answer, check=True, timeout=20)
        assert answer.seek(0, 2) == 20 + 4 * 8000 * 6000
    # A PNG over any full-size limit still gives a thumbnail, row by row.
    source, got = pixels(run(helper, "png", wide_png(0), (128, 128), MAX_REDUCED_PIXELS))
    assert source == (12000, 10000) and got.size == (128, 107)
    padded = save(rgb, "JPEG") + bytes(20 << 20)  # Over the other formats' 16 MiB.
    assert run(helper, "jpeg", padded).returncode == 0
    for result, code in (
        (run(helper, "jpeg", large), 4), (run(helper, "jpeg", large, (128, 128)), 4),
        (run(helper, "png", pngs["rgb"], limit=300 * 200 - 1), 4),
        (run(helper, "jpeg", large, limit=MAX_REDUCED_PIXELS), 1),  # A full raster never may be that large.
        (run(helper, "webp", pngs["rgb"], (9, 9), MAX_REDUCED_PIXELS), 1),  # Only JPEG, PNG and HEIC reduce cheaply.
        (run(helper, "png", wide_png(1), (128, 128), MAX_REDUCED_PIXELS), 4),  # Interlaced: whole or not at all.
        (run(helper, "png", jpegs["color"]), 1), (run(helper, "jpeg", pngs["rgb"]), 1),
        (run(helper, "png", pngs["rgb"][:400]), 1), (run(helper, "png", pngs["rgb"][:20]), 1),
        (run(helper, "jpeg", b"\xff\xd8\xff\xe0 not a jpeg"), 1), (run(helper, "jpeg", b"", (9, 9)), 1),
    ):
        assert result.returncode == code and not result.stdout, (result.returncode, code)
    print("PASS: size limits, wrong types and damaged files")
    small = b"<svg xmlns='http://www.w3.org/2000/svg' width='4' height='2'><rect width='4' height='2' fill='red'/></svg>"
    assert pixels(run(helper, "svg", small, (48, 48)))[1].size == (4, 2)  # A picture never grows.
    source, icon = pixels(run(helper, "svg_icon", small, (48, 48)))
    assert source == icon.size == (48, 48) and icon.getpixel((24, 24))[3] == 255 and icon.getpixel((24, 2))[3] == 0
    assert run(helper, "svg_icon", small).returncode == 1 and run(helper, "svg_icon", b"<svg", (48, 48)).returncode == 1
    print("PASS: an icon fills its box, centered")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/rediwm-image-decode")
