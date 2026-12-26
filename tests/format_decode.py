#!/usr/bin/env python3
"""BMP, ICO, PNM, TIFF, animated WebP, HEIC and AVIF through the real, sandboxed
image worker, against Pillow or values written by hand."""
import io
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

from PIL import Image, ImageCms, ImageOps

from photo_decode import MAX_REDUCED_PIXELS, display_p3, pattern, pixels, premultiplied, run, save, worst


def check(helper, kind, data, want, tolerance=0, label=""):
    source, got = pixels(run(helper, kind, data))
    assert source == want.size, (kind, label, source, want.size)
    assert worst(got, want) <= tolerance, (kind, label, worst(got, want))
    source, got = pixels(run(helper, kind, data, (16, 16)))
    assert source == want.size and max(got.size) == min(16, max(want.size)), (kind, label, got.size)


def bitmap(w, h, depth, compression, data, tables=b"", header=40, used=0):
    dib = struct.pack("<IiiHHIIiiII", header, w, h, 1, depth, compression, len(data), 0, 0, used, 0)
    offset = 14 + len(dib) + len(tables)
    return b"BM" + struct.pack("<III", offset + len(data), 0, offset) + dib + tables + data


def bmps(helper):
    rgb = pattern(61, 37)  # Rows of an odd length need padding.
    for name, image in (("24", rgb), ("8", rgb.quantize(200)), ("gray", rgb.convert("L")), ("1", rgb.convert("1"))):
        check(helper, "bmp", save(image, "BMP"), image.convert("RGBA"), label=name)
    colors = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)]
    palette = b"".join(bytes((b, g, r, 0)) for r, g, b in colors)

    def row(data, *expected, **options):
        result = run(helper, "bmp", data, **options)
        _, got = pixels(result)
        assert [got.getpixel((x, y)) for y in range(got.height) for x in range(got.width)] == list(expected), got

    red, green, blue, white = ((*c, 255) for c in colors)
    row(bitmap(3, 1, 4, 0, b"\x01\x20\0\0", palette, used=4), red, green, blue)
    row(bitmap(3, -2, 4, 0, b"\x01\x20\0\0\x33\x30\0\0", palette, used=4), red, green, blue, white, white, white)
    # OS/2: 12-byte header, 3-byte palette entries.
    old = struct.pack("<IHHHH", 12, 2, 1, 1, 1) + b"\0\0\xff" + b"\xff\0\0" + b"\x40\0\0\0"
    row(b"BM" + struct.pack("<III", 14 + len(old), 0, 14 + 18) + old, red, blue)
    # 5-5-5 without masks, 5-6-5 with them.
    row(bitmap(2, 1, 16, 0, struct.pack("<HH", 0x7C00, 0x03E0)), red, green)
    masks = struct.pack("<III", 0xF800, 0x07E0, 0x001F)
    row(bitmap(2, 1, 16, 3, struct.pack("<HH", 0x07E0, 0x001F), masks), green, blue)
    # The spare byte of a plain 32-bit bitmap is not alpha; a declared channel is,
    # unless it is zero everywhere.
    row(bitmap(1, 1, 32, 0, b"\0\0\xff\x10"), red)
    masks = struct.pack("<IIII", 0xFF0000, 0xFF00, 0xFF, 0xFF000000)
    row(bitmap(1, 1, 32, 3, b"\0\0\xff\x80", masks + bytes(108 - 56), header=108), (128, 0, 0, 128))
    row(bitmap(1, 1, 32, 3, b"\0\0\xff\0", masks + bytes(108 - 56), header=108), red)
    # Runs: two red; a literal of three; end of row; a skip of one; end.
    runs = b"\x02\x00" b"\x00\x03\x01\x02\x03\x00" b"\x00\x00" b"\x00\x02\x01\x00" b"\x01\x02" b"\x00\x01"
    row(bitmap(5, 2, 8, 1, runs, palette, used=4), red, blue, red, red, red, red, red, green, blue, white)
    row(bitmap(3, 1, 4, 2, b"\x03\x12\x00\x01", palette, used=4), green, blue, green)
    good = save(rgb, "BMP")
    for damaged in (good[:60], good[:-1], b"BM" + bytes(40), bitmap(2, 1, 7, 0, bytes(8)), bitmap(1, 1, 8, 0, b"\xff\0\0\0", palette[:4])):
        assert run(helper, "bmp", damaged).returncode in (1, 5), damaged[:20]
    print("PASS: BMP depths, masks, runs, old headers and damage")


def icons(helper):
    art = pattern(48, 48)
    art.putalpha(Image.linear_gradient("L").resize(art.size))
    for name, options in (("png", {}), ("bitmap", {"bitmap_format": "bmp"})):
        data = save(art, "ICO", sizes=[(16, 16), (48, 48), (32, 32)], **options)
        check(helper, "ico", data, premultiplied(art), 1, name)
    # 24-bit pixels with a mask that hides the second one.
    dib = struct.pack("<IiiHHIIiiII", 40, 2, 2, 1, 24, 0, 0, 0, 0, 0, 0) + b"\0\0\xff\0\xff\0\0\0" + b"\x40\0\0\0"
    icon = struct.pack("<HHH", 0, 1, 1) + struct.pack("<BBBBHHII", 2, 1, 0, 0, 1, 24, len(dib), 22) + dib
    _, got = pixels(run(helper, "ico", icon))
    assert [got.getpixel((x, 0)) for x in (0, 1)] == [(255, 0, 0, 255), (0, 0, 0, 0)]
    for damaged in (icon[:10], icon[:40], struct.pack("<HHH", 0, 1, 9) + bytes(30)):
        assert run(helper, "ico", damaged).returncode == 1
    print("PASS: ICO with PNG, alpha and mask")


def netpbm(helper):
    rgb = pattern(61, 37)
    for image in (rgb, rgb.convert("L"), rgb.convert("1")):
        check(helper, "pnm", save(image, "PPM"), image.convert("RGBA"), label=image.mode)
    for text, expected in (
        (b"P1\n# note\n3 1\n101", (0, 255, 0)), (b"P2 3 1 # x\n10 0 5 10", (0, 128, 255)),
        (b"P5 2 1 65535\n\0\0\xff\xff", (0, 255)), (b"P3 1 1 255 7 7 7", (7,)),
    ):
        assert pixels(run(helper, "pnm", text))[1].getchannel(0).tobytes() == bytes(expected), text
    for damaged in (b"P6 2 2 255\n123", b"P6 0 1 255\n", b"P5 1 1 70000\n12", b"P2 2 1 9 1", b"P5 1 1 255"):
        assert run(helper, "pnm", damaged).returncode == 1, damaged
    assert run(helper, "pnm", b"P5 32000 32000 255\n").returncode == 4
    print("PASS: PNM text, binary, 16-bit and damage")


def tiffs(helper):
    rgb = pattern(61, 37)
    alpha = rgb.copy()
    alpha.putalpha(Image.linear_gradient("L").resize(rgb.size))
    cases = [("gray", rgb.convert("L"), {}), ("1-bit fax", rgb.convert("1"), {"compression": "group4"}),
             ("palette", rgb.quantize(100), {}), ("lzw", rgb, {"compression": "tiff_lzw"}),
             ("deflate alpha", alpha, {"compression": "tiff_adobe_deflate"}), ("big", rgb, {"big_tiff": True})]
    if run(helper, "tiff", save(rgb.convert("L"), "TIFF")).returncode == 5:
        print("SKIP: libtiff is too old")
        return
    for name, image, options in cases:
        check(helper, "tiff", save(image, "TIFF", **options), premultiplied(image), 1, name)
    jpeg = save(rgb, "TIFF", compression="jpeg", quality=95)
    with Image.open(io.BytesIO(jpeg)) as reference:
        check(helper, "tiff", jpeg, reference.convert("RGBA"), 6, "jpeg")
    for orientation in range(1, 9):
        for image in (rgb, rgb.convert("L")):  # The row reader and the general one.
            data = save(image, "TIFF", tiffinfo={274: orientation})
            with Image.open(io.BytesIO(data)) as reference:
                upright = ImageOps.exif_transpose(reference).convert("RGBA")
            check(helper, "tiff", data, upright, label=orientation)
    profile = display_p3()
    want = ImageCms.profileToProfile(rgb, ImageCms.ImageCmsProfile(io.BytesIO(profile)), ImageCms.createProfile("sRGB"), renderingIntent=0)
    check(helper, "tiff", save(rgb, "TIFF", icc_profile=profile), want.convert("RGBA"), 2, "profile")
    assert run(helper, "tiff", save(rgb.convert("L"), "TIFF")[:300]).returncode == 1
    print("PASS: TIFF gray, fax, palette, JPEG, BigTIFF, orientations and profile")


def animation(helper):
    first = pattern(61, 37)
    data = save(first, "WEBP", save_all=True, append_images=[Image.new("RGB", first.size)], duration=50, lossless=True)
    assert b"ANMF" in data
    check(helper, "webp", data, first.convert("RGBA"), 1)
    print("PASS: the first frame of an animated WebP")


def heif(helper):
    encoder = shutil.which("heif-enc")
    if not encoder:
        print("SKIP: HEIC and AVIF need heif-enc, from libheif")
        return
    rgb = pattern(640, 480)
    with tempfile.TemporaryDirectory() as directory:
        source = Path(directory) / "source.png"
        for kind, options in (("heic", []), ("avif", ["-A"]), ("heic", ["-t", "320"]), ("heic", ["-L"])):
            for profile in (None, display_p3()):
                rgb.save(source, icc_profile=profile)
                target = source.with_suffix("." + kind)
                made = subprocess.run([encoder, "-q", "95", *options, "-o", target, source], capture_output=True, text=True)
                if made.returncode:
                    print(f"SKIP: heif-enc cannot write {kind}: {made.stderr.strip()[-100:]}")
                    break
                data = target.read_bytes()
                want = rgb
                if profile:
                    want = ImageCms.profileToProfile(rgb, ImageCms.ImageCmsProfile(io.BytesIO(profile)), ImageCms.createProfile("sRGB"), renderingIntent=0)
                size, got = pixels(run(helper, "heif", data))
                assert size == rgb.size
                small = [image.convert("RGB").resize((64, 48), Image.Resampling.BOX) for image in (got, want)]
                assert worst(*small) <= 10, (kind, options, bool(profile), worst(*small))
                size, got = pixels(run(helper, "heif", data, (128, 128), MAX_REDUCED_PIXELS))
                assert size == rgb.size and got.size == (128, 96)
                small = [image.convert("RGB").resize((32, 24), Image.Resampling.BOX) for image in (got, want)]
                assert worst(*small) <= 14, (kind, options, bool(profile), worst(*small))
                assert run(helper, "heif", data, limit=640 * 480 - 1).returncode == 4
                assert run(helper, "heif", data[:len(data) // 2]).returncode == 1
            else:
                print(f"PASS: {kind} {' '.join(options)}".rstrip())
        assert run(helper, "heif", b"\0\0\0\x18ftypheic" + bytes(12)).returncode in (1, 5)


if __name__ == "__main__":
    worker = sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/rediwm-image-decode"
    for test in (bmps, icons, netpbm, tiffs, animation, heif):
        test(worker)
