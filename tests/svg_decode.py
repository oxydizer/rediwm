"""Exercise the real isolated SVG helper without a compositor or GdkPixbuf."""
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


if __name__ == "__main__":
    main(sys.argv[1])
