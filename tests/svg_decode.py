"""Exercise isolated image decoding without a compositor or GdkPixbuf."""
import base64
import gzip
import struct
import subprocess
import sys


def main(helper):
    source = (
        b'<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60">'
        b'<rect width="120" height="60" fill="#ff0000" opacity=".5"/>'
        b'</svg>'
    )

    def run(data, width=0, height=0, limit=32768):
        return subprocess.run(
            [helper, str(width), str(height), str(limit)],
            input=data,
            capture_output=True,
            timeout=7,
        )

    # The viewer keeps the full canvas; the file thumbnail fits a square
    # bound without adding transparent padding.
    for data, box, size in [
        (source, (0, 0), (120, 60)),
        (source, (64, 64), (64, 32)),
        (gzip.compress(source), (64, 40), (64, 32)),
    ]:
        result = run(data, *box)
        assert result.returncode == 0, result
        output = result.stdout
        assert struct.unpack_from("<4sIIII", output) == (b"RSV1", 120, 60, *size)
        assert len(output) == 20 + size[0] * size[1] * 4
        x, y = size[0] // 2, size[1] // 2
        assert struct.unpack_from("=I", output, 20 + (y * size[0] + x) * 4)[0] == 0x80800000

    text = run(
        b'<svg xmlns="http://www.w3.org/2000/svg" width="120" height="60">'
        b'<text x="10" y="40" font-size="30">SVG</text></svg>'
    )
    assert text.returncode == 0, text
    assert any(pixel >> 24 for (pixel,) in struct.iter_unpack("=I", text.stdout[20:]))

    bad = run(b"<svg")
    assert bad.returncode == 1 and not bad.stdout, bad
    oversized = run(source, limit=160)
    assert oversized.returncode == 4 and not oversized.stdout, oversized
    bad_bounds = run(source, width=40)
    assert bad_bounds.returncode == 1 and not bad_bounds.stdout, bad_bounds
    print("PASS: isolated SVG full-size and thumbnail pixels, SVGZ, bounds and errors")


def test_webp(helper):
    still = base64.b64decode("UklGRioAAABXRUJQVlA4TB4AAAAvA0AAEBcwWkKChOj/w864gKDoOdMD7A2vCovofwQ=")
    animation = base64.b64decode("UklGRpIAAABXRUJQVlA4WAoAAAASAAAAAwAAAQAAQU5JTQYAAAAAAAAAAABBTk1GNgAAAAAAAAAAAAMAAAEAAPoAAAJWUDhMHgAAAC8DQAAQFzBaQoKE6P/DzriAoOg50wPsDa8Ki+h/BEFOTUYoAAAAAAAAAAAAAwAAAQAA+gAAAFZQOEwPAAAALwNAAAAHENH//gciov8BAA==")

    def run(data, width=0, height=0, limit=8, format_name="webp"):
        return subprocess.run(
            [helper, str(width), str(height), str(limit), format_name],
            input=data, capture_output=True, timeout=7,
        )

    full = run(still)
    assert full.returncode == 0, full
    assert struct.unpack_from("<4sIIII", full.stdout) == (b"RSV1", 4, 2, 4, 2)
    assert len(full.stdout) == 20 + 8 * 4
    assert struct.unpack_from("=III", full.stdout, 20) == (0x80800000, 0, 0xFF075AE3)

    for width, height, fit in [(2, 2, (2, 1)), (3, 3, (3, 2)), (9, 9, (4, 2))]:
        sample = run(still, width, height)
        assert sample.returncode == 0, sample
        assert struct.unpack_from("<4sIIII", sample.stdout) == (b"RSV1", 4, 2, *fit)
        assert len(sample.stdout) == 20 + fit[0] * fit[1] * 4

    for result, code in [
        (run(animation), 5),  # existing app loader retains static animation handling
        (run(still[:12]), 1),
        (run(still, limit=7), 4),
        (run(still, format_name="other"), 1),
    ]:
        assert result.returncode == code and not result.stdout, result
    print("PASS: isolated WebP alpha, exact fit, source metadata, fallback and rejection")


def test_rasters(helper):
    # A two-color row with four-byte alignment, stored bottom-up.
    dib = struct.pack("<IiiHHIIiiII", 40, 2, 1, 1, 24, 0, 8, 0, 0, 0, 0)
    bmp = b"BM" + struct.pack("<III", 62, 0, 54) + dib + bytes([0, 0, 255, 0, 255, 0, 0, 0])
    gif = base64.b64decode(
        "R0lGODlhBAACAIEAAAAAAP8AAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQJCgAAACwAAAAABAACAAAICAABBABAsGBAACH5BAgKAAAALAAAAAAEAAIAgQD/AAAAAAAAAAAAAAgHAAEIHCgwIAA7"
    )
    # Two pages; Orientation 6 rotates the translucent red/green first page.
    tiff = base64.b64decode(
        "SUkqAAgAAAAMAAABBAABAAAAAgAAAAEBBAABAAAAAQAAAAIBAwAEAAAANAEAAAMBAwABAAAAAQAAAAYBAwABAAAAAgAAABEBBAABAAAAPAEAABIBAwABAAAABgAAABUBAwABAAAABAAAABYBBAABAAAAAQAAABcBBAABAAAACAAAABwBAwABAAAAAQAAAFIBAwABAAAAAgAAAJ4AAAAMAAABBAABAAAAAgAAAAEBBAABAAAAAQAAAAIBAwAEAAAANAEAAAMBAwABAAAAAQAAAAYBAwABAAAAAgAAABEBBAABAAAARAEAABIBAwABAAAAAQAAABUBAwABAAAABAAAABYBBAABAAAAAQAAABcBBAABAAAACAAAABwBAwABAAAAAQAAAFIBAwABAAAAAgAAAAAAAAAIAAgACAAIAP8AAIAA/wD/AAAAAAAA"
    )

    def run(kind, data, box=(0, 0), limit=8):
        return subprocess.run(
            [helper, str(box[0]), str(box[1]), str(limit), kind],
            input=data, capture_output=True, timeout=7,
        )

    for kind, data, physical, expected in [
        ("bmp", bmp, (2, 1), (0xffff0000, 0xff00ff00)),
        ("gif", gif, (4, 2), (0, 0xffff0000, 0, 0, 0, 0, 0, 0)),
        ("tiff", tiff, (1, 2), (0x80800000, 0xff00ff00)),
    ]:
        full = run(kind, data)
        # libtiff < 4.5 is deliberately a fallback, not a weakened decoder.
        if kind == "tiff" and full.returncode == 5 and "--allow-old-tiff" in sys.argv:
            print("SKIP: libtiff does not support the isolated first-page decoder")
            continue
        assert full.returncode == 0, (kind, full)
        assert struct.unpack_from("<4sIIII", full.stdout) == (b"RSV1", *physical, *physical)
        assert tuple(x for (x,) in struct.iter_unpack("=I", full.stdout[20:])) == expected
        small = run(kind, data, (1, 1))
        assert small.returncode == 0, (kind, small)
        assert struct.unpack_from("<4sIIII", small.stdout) == (b"RSV1", *physical, 1, 1)
        assert len(small.stdout) == 24
        over = run(kind, data, limit=1)
        assert over.returncode == 4 and not over.stdout, (kind, over)
        wrong = run(kind, b"not an image")
        assert wrong.returncode == 5 and not wrong.stdout, (kind, wrong)
        print(f"PASS: isolated {kind.upper()} pixels, thumbnail, bounds and fallback")


def test_avif(helper):
    still = base64.b64decode(
        "AAAAIGZ0eXBhdmlmAAAAAGF2aWZtaWYxbWlhZk1BMUEAAAGGbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAcGljdAAAAAAAAAAAAAAAAAAAAAAOcGl0bQAAAAAAAQAAACxpbG9jAAAAAEQAAAIAAQAAAAEAAAHWAAAAOgACAAAAAQAAAa4AAAAoAAAAQmlpbmYAAAAAAAIAAAAaaW5mZQIAAAAAAQAAYXYwMUNvbG9yAAAAABppbmZlAgAAAAACAABhdjAxQWxwaGEAAAAAGmlyZWYAAAAAAAAADmF1eGwAAgABAAEAAADDaXBycAAAAJ1pcGNvAAAAFGlzcGUAAAAAAAAABAAAAAIAAAAQcGl4aQAAAAADCAgIAAAADGF2MUOBIAAAAAAAE2NvbHJuY2x4AAEADQAGgAAAAA5waXhpAAAAAAEIAAAADGF2MUOBABwAAAAAOGF1eEMAAAAAdXJuOm1wZWc6bXBlZ0I6Y2ljcDpzeXN0ZW1zOmF1eGlsaWFyeTphbHBoYQAAAAAeaXBtYQAAAAAAAAACAAEEAQKDBAACBAEFhgcAAABqbWRhdBIACgUYBDsKgDIdEABuAR////w/fCc3ssP1d9oCRPE8P19X1fV9ZsASAAoIOAQ7CAhoNIAyLBAAAPzJ+hhP///8N9P1ds9GPMENsWMNtiB2CpM9hP032dYHqurOpce4zyuA"
    )

    def run(data, width=0, height=0, limit=8):
        return subprocess.run(
            [helper, str(width), str(height), str(limit), "avif"],
            input=data, capture_output=True, timeout=7,
        )

    full = run(still)
    assert full.returncode == 0, full
    assert struct.unpack_from("<4sIIII", full.stdout) == (b"RSV1", 4, 2, 4, 2)
    red, transparent = struct.unpack_from("=II", full.stdout, 20)
    assert abs((red >> 24) - 128) <= 1
    assert 108 <= (red >> 16) & 255 <= 122
    assert transparent == 0
    small = run(still, 3, 3)
    assert small.returncode == 0, small
    assert struct.unpack_from("<4sIIII", small.stdout) == (b"RSV1", 4, 2, 3, 2)
    assert len(small.stdout) == 44
    fallback = run(b"not AVIF")
    assert fallback.returncode == 5 and not fallback.stdout, fallback
    limited = run(still, limit=1)
    assert limited.returncode in (1, 4) and not limited.stdout, limited
    truncated = run(still[:32])
    assert truncated.returncode == 1 and not truncated.stdout, truncated
    print("PASS: isolated AVIF alpha, thumbnail, bounds and fallback")


if __name__ == "__main__":
    if "--avif-only" in sys.argv[2:]:
        test_avif(sys.argv[1])
        sys.exit(0)
    if "--raster-only" not in sys.argv[2:]:
        if "--webp-only" not in sys.argv[2:]:
            main(sys.argv[1])
        test_webp(sys.argv[1])
    if "--webp-only" not in sys.argv[2:]:
        test_rasters(sys.argv[1])
        if "--no-avif" not in sys.argv[2:]:
            test_avif(sys.argv[1])
