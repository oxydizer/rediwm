"""Kitty graphics placement through the standalone RediTerm window."""
import base64
import sys
import zlib

from PIL import Image

from ipc_client import stop_process


SPACE = 57


def check_image_placement(ipc, tmp, launch, windows, title):
    native = (251, 31, 183)
    fitted = (17, 238, 208)
    hidden = (238, 238, 17)

    def upload(controls, pixels):
        return b"\x1b_Ga=T,f=32,v=1,C=1,q=2," + controls + b";" + base64.b64encode(pixels) + b"\x1b\\"

    output = (b"\x1b[?25l\x1b[H"
              + upload(b"s=2,x=1,X=3,Y=2", bytes((*hidden, 255, *native, 255)))
              + b"\x1b[3;1H" + upload(b"s=1,c=3,r=3,o=z", zlib.compress(bytes((*fitted, 255))))
              + b"\x1b]2;image probe ready\x07")
    app = launch("-e", sys.executable, "-c",
                 f"import os, tty; tty.setraw(0); os.write(1, {output!r}); os.read(0, 1)")
    try:
        ipc.wait_for("window_mapped", app_id="rediwm-terminal")
        title("image probe ready")
        wid = windows()[0]["id"]
        ipc.focus_window(wid)
        ipc.wait_for("window_geometry_settled", window_id=wid)
        ipc.wait_for_frame()
        shot = tmp / "image-placement.png"
        ipc.screenshot(path=str(shot), window_id=wid)
        with Image.open(shot) as image:
            rgb = image.convert("RGB").crop((0, 0, 160, 200))
            pixels = rgb.load()

            def points(color):
                return [(x, y) for y in range(200) for x in range(160)
                        if all(abs(a - b) <= 2 for a, b in zip(pixels[x, y], color))]

            native_pixels = points(native)
            assert len(native_pixels) == 1, f"native placement drew {len(native_pixels)} pixels"
            assert not points(hidden), "source crop exposed its neighboring pixel"
            fitted_pixels = points(fitted)
            assert fitted_pixels, "missing fitted placement"
            xs, ys = zip(*fitted_pixels)
            width = max(xs) - min(xs) + 1
            height = max(ys) - min(ys) + 1
            assert width > 10 and abs(width - height) <= 1, (width, height)
            assert len(fitted_pixels) == width * height, "fitted image has gaps between cells"
        ipc.key_down_up(SPACE)
        assert app.wait(timeout=5) == 0
    finally:
        if app.poll() is None:
            stop_process(app)
