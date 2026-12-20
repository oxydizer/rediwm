#!/usr/bin/env python3
"""Check the experimental native AVIF codec (Linux, libavif >= 1.2, Pillow AVIF)."""
import ctypes as c
import shlex
import subprocess
import tempfile
from pathlib import Path

from PIL import Image


class Raster(c.Structure):
    _fields_ = [("pixels", c.POINTER(c.c_uint32)),
                ("w", c.c_int), ("h", c.c_int), ("src_w", c.c_int), ("src_h", c.c_int)]


root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="rediwm-avif-codec-") as temp:
    directory = Path(temp)
    library = directory / "codec.so"
    subprocess.run(["pkg-config", "--atleast-version=1.2", "libavif"], check=True)
    flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "--libs", "libavif"], text=True))
    subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC",
                    str(root / "src/images/avif_codec.c"), "-o", str(library), *flags], check=True)
    decode = c.CDLL(str(library)).rediwm_avif_decode
    decode.argtypes = [c.c_char_p, c.c_size_t, c.c_int, c.c_int, c.c_int64, c.POINTER(Raster)]
    free = c.CDLL(None).free
    free.argtypes = [c.c_void_p]
    free.restype = None

    still = Image.new("RGBA", (4, 2))
    still.putdata([(225, 44, 15, alpha) for alpha in (0, 64, 128, 255)] * 2)
    still_path = directory / "still.avif"
    still.save(still_path, quality=100, subsampling="4:4:4")
    data = still_path.read_bytes()

    def read(data, width=0, height=0, limit=32, status=0):
        out = Raster()
        assert decode(data, len(data), width, height, limit, c.byref(out)) == status
        if status:
            assert not out.pixels
            return
        pixels = out.pixels[:out.w * out.h]
        free(out.pixels)
        return (out.w, out.h, out.src_w, out.src_h), pixels

    dims, full = read(data)
    assert dims == (4, 2, 4, 2)
    with Image.open(still_path) as reference:
        deltas = [
            abs((pix >> shift & 255) - want)
            for pix, (r, g, b, a) in zip(full, reference.convert("RGBA").get_flattened_data(), strict=True)
            for shift, want in zip((24, 16, 8, 0), (a, (r * a + 127) // 255,
                                                    (g * a + 127) // 255, (b * a + 127) // 255))
        ]
        assert max(deltas) <= 2, deltas
    assert read(data, 2, 2) == ((2, 1, 4, 2), [full[0], full[2]])
    read(data, limit=7, status=1)
    read(data[:len(data) // 2], status=1)
    read(b"not an AVIF", status=1)

    animation = directory / "animation.avif"
    still.save(animation, save_all=True, append_images=[Image.new("RGBA", (4, 2), "blue")],
               duration=[100, 200])
    with Image.open(animation) as fixture:
        assert fixture.n_frames == 2
    read(animation.read_bytes(), status=1)

    oriented = directory / "oriented.avif"
    exif = Image.Exif()
    exif[274] = 6
    still.save(oriented, exif=exif)
    with Image.open(oriented) as fixture:
        assert fixture.getexif()[274] == 6
    read(oriented.read_bytes(), status=1)
    print("PASS: still AVIF alpha, thumbnail sizing, source budget, legacy fallbacks")
