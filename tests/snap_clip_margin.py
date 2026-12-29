#!/usr/bin/env python3
"""Verify root-surface clipping during Classic snap animations with a shadow margin."""
import tempfile
import time
from pathlib import Path
from desktop_zoom import build_client, wait_for
from scrolling import BASE, Session

MATTE = 0xff36a45c

class Samples:
    """Named points of the screen, compared with exact colors."""

    def __init__(self, ipc, **points):
        self.ipc = ipc
        self.points = points

    def pixel(self, x, y):
        sample = self.ipc.sample_pixels(round(x), round(y), 1, 1)
        return sample.get("SamplePixels", sample)["pixels"][0]

    def read(self):
        return {name: self.pixel(*point) for name, point in self.points.items()}

    def check(self, stage, expected):
        """Every point is read before one is judged, so a failure shows all."""
        got = self.read()
        assert got == expected, (stage, {
            name: f"{self.points[name]} got {got[name]:08x}, expected {color:08x}" for name, color in expected.items()})

    def settle(self, stage, expected):
        try:
            wait_for(lambda: self.read() == expected, stage)
        except AssertionError:
            self.check(stage, expected)
            raise


def matte_session(tmp, extra="", forced=False):
    """A plain wallpaper, a plain matte and no shadow. `forced`: our border
    round every app, also one that draws its own titlebar."""
    from PIL import Image

    build_client(tmp)
    wallpaper = tmp / "matte-test.png"
    Image.new("RGB", (8, 8), (255, 0, 255)).save(wallpaper)
    return Session(tmp, BASE.format(mode="classic") + f'''wallpaper = "{wallpaper}"
window_controls = "{"border" if forced else "buttons"}"
other_app_chrome = "{"always" if forced else "automatic"}"
inactive_dim = false
focus_zoom = "keep"
[desktop]
enabled = false
[animations]
enabled = true
reduced_motion = "off"
[theme]
window_bg = "#{MATTE & 0xffffff:06x}"
shadow = "#00000000"
{extra}''', scale="1")


SNAP_KEYS = '''[keybinds]
"Super+F9" = "tile_up"
"Super+F10" = "tile_down"
"Super+F11" = "tile_left"
'''


def snapped_margin():
    """A client that is on time, with a shadow margin, inside our border: the
    frame that still grows must show it up to its edges."""
    fill = 0xff2468ac
    with tempfile.TemporaryDirectory(prefix="rediwm-snapped-margin-") as directory:
        session = matte_session(Path(directory), SNAP_KEYS, forced=True)
        session.env["REDIWM_TEST_DECORATION"] = "client"
        ipc = session.ipc
        try:
            wid = session.launch("snapped-margin", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_FILL=f"{fill:08x}",
                                 REDIWM_TEST_MARGIN="20")
            ipc.focus_window(wid)
            ipc.move_cursor(1270, 300)
            debug = lambda: ipc.get_window_debug(wid)
            session.chord("F11")
            wait_for(lambda: debug()["chrome_box"]["height"] > 600, "half tile")
            session.settled(wid)
            half = debug()
            session.chord("F9")
            wait_for(lambda: debug()["chrome_box"]["height"] < 400, "quarter tile")
            session.settled(wid)
            quarter = debug()
            assert quarter["decoration_mode"] == "server" and quarter["source_box"]["width"] == quarter["client_box"]["width"] + 40, quarter
            clock = time.monotonic_ns() // 1_000_000
            ipc.action("set_anim_time", {"ms": clock})
            session.chord("F10")
            wait_for(lambda: debug()["client_box"]["height"] == half["client_box"]["height"], "the client is at its new size")
            for step in (0, 60, 60):
                clock += step
                ipc.action("set_anim_time", {"ms": clock})
                ipc.wait_for_frame()
                box, frame = debug()["client_box"], debug()["chrome_box"]
                assert quarter["chrome_box"]["height"] <= frame["height"] < half["chrome_box"]["height"], frame
                right = box["x"] + box["width"] - 1
                bottom = box["y"] + frame["height"] - (half["chrome_box"]["height"] - half["client_box"]["height"]) - 1
                Samples(ipc, middle=(box["x"] + 40, box["y"] + 60), right=(right, box["y"] + 60), bottom=(box["x"] + 40, bottom),
                        corner=(right - 12, bottom - 12)).check(f"frame {frame['height']} high", dict.fromkeys(("middle", "right", "bottom", "corner"), fill))
            ipc.action("set_anim_time", {"ms": None})
            session.settled(wid)
            print("PASS: quarter to half shows a client with a shadow margin up to the edges of our border")
        except Exception:
            session.dump_log()
            raise
        finally:
            session.stop()


if __name__ == "__main__":
    snapped_margin()
