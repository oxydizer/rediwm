#!/usr/bin/env python3
"""The dismiss button after a screenshot has the cross of every close button,
not a larger one. Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint."""
from pathlib import Path
import struct
import sys
import tempfile

sys.path.insert(1, str(Path(__file__).resolve().parent / "native_scene"))
from PIL import Image

from desktop_zoom import wait_for
from ipc_client import IPCError
from scrolling_seam_curves import CLINT, base_config, session
from ui_driver import UIDriver

SCALE = 1.25
SIDE = 14  # of the cross, in logical pixels
PRINT = 99


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-capture-close-") as directory:
        tmp = Path(directory)
        s = session(tmp, base_config() + "[animations]\nenabled = false\n", "horizontal", SCALE, None)
        try:
            ui = UIDriver(s.ipc)
            s.ipc.move_cursor(300, 300)
            for down in (1, 0):
                if CLINT:
                    s.process.input_events.sendall(struct.pack("=iii", ord("k"), PRINT, down))
                else:
                    s.ipc.key(PRINT, bool(down))

            def dismiss():
                return next((w for w in ui.widgets("taskbar") if w.get("name") == "capture_dismiss" and w.get("visible")), None)

            def cross():
                """Where the button is brighter than its ground."""
                button = dismiss()
                if button is None:
                    return None
                path = tmp / "screen.png"
                path.unlink(missing_ok=True)
                try:
                    s.ipc.screenshot(str(path))
                except IPCError:  # The first capture still ends.
                    return None
                x, y, w, h = [round(button["global_box"][key] * SCALE) for key in ("x", "y", "width", "height")]
                with Image.open(path) as image:
                    crop = image.convert("L").crop((x + 2, y + 2, x + w - 2, y + h - 2))
                ground = crop.getpixel((0, 0))
                return crop.point(lambda value: 255 if value > ground + 90 else 0).getbbox()

            left, top, right, bottom = wait_for(cross, "a cross on the dismiss button")
            sides = (right - left) / SCALE, (bottom - top) / SCALE
            assert all(abs(side - SIDE) <= 1.5 for side in sides), f"the cross is {sides} wide and high, not {SIDE}"
            print(f"PASS: the dismiss cross is {sides[0]:.1f} x {sides[1]:.1f} px")
        finally:
            s.stop()


if __name__ == "__main__":
    main()
