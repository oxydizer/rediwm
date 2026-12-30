#!/usr/bin/env python3
"""The shared line between scrolling tiles stops where their curves begin.

One tall tile beside a stack of two, in both strip directions and at the scale
in REDIWM_TEST_SCALE (or 1, 1.25 and 1.5): the line's middle, the wallpaper in
the cut corners, and which part of the gutter resizes both tiles.
"""
import math
import os
from pathlib import Path
import sys
import tempfile

from PIL import Image

from desktop_zoom import build_client, wait_for

WALLPAPER = (216, 32, 176)
CLIENT = "ff2468ac"


def wallpaper(pixel):
    """Its hue: the window shadows lie on it, so it is darker near a frame."""
    r, g, b = pixel
    return r >= 60 and g * 4 < r and b * 3 > r * 2


def runs(values):
    """Consecutive true values as (first, end)."""
    found, start = [], None
    for at, value in enumerate(list(values) + [False]):
        if value and start is None:
            start = at
        elif not value and start is not None:
            found.append((start, at))
            start = None
    return found


def seam_curves(direction, scale, binary=None):
    from scrolling import BASE, MOTION_OFF, Session
    flat = direction == "vertical"  # Rows down the output: the shared line is level.
    with tempfile.TemporaryDirectory(prefix="rediwm-seam-curves-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        Image.new("RGB", (64, 64), WALLPAPER).save(tmp / "wall.png")
        config = BASE.format(mode="scrolling").replace("window_gap = 8", "window_gap = 0")
        config += f'wallpaper = "{tmp}/wall.png"\n'
        config += 'window_controls = "border"\nfocus_follows_mouse = true\n' + MOTION_OFF
        config += f'[[outputs]]\nname = "HEADLESS-1"\nscroll_direction = "{direction}"\n'
        s = Session(tmp, config, scale=str(scale), binary=binary)
        try:
            ipc = s.ipc
            fixture = {"REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": CLIENT}
            a, b, c = [s.launch(f"seam-curve-{name}", **fixture) for name in "abc"]
            ipc.action("tiling_action", {"action": "consume_left", "id": c})
            ipc.focus_window(a)

            def turned(box):
                """Along the shared line first, so both directions read alike."""
                x, y, w, h = box
                return (x, y, w, h) if flat else (y, x, h, w)

            def frames():
                return [turned(s.frame(window)) for window in (a, b, c)]

            def placed():
                fa, fb, fc = frames()
                return fb[1] - fa[1] - fa[3] == 3 and fc[1] == fb[1] and fc[0] - fb[0] - fb[2] == 3

            wait_for(placed, f"the stack did not settle: {frames()}")
            s.settle_all()
            fa, fb, fc = frames()
            radius = ipc.get_window_debug(a)["frame_radius"]
            assert radius >= 4, ("the theme rounds no corners here", radius)

            def point(along, across):
                return (along, across) if flat else (across, along)

            ipc.move_cursor(*point(fa[0] + fa[2] // 4, fa[1] + fa[3] // 3))
            ipc.wait_for_frame()
            shot_path = tmp / "shot.png"
            ipc.screenshot(path=str(shot_path))
            shot = Image.open(shot_path).convert("RGB")
            if os.getenv("REDIWM_TEST_KEEP"): shot.save(os.environ["REDIWM_TEST_KEEP"])

            def device(value):
                return math.floor(value * scale + .5)

            def pixel(along, across):
                return shot.getpixel(point(along, across))

            # The line, along the middle of the gutter.
            middle = device(fa[1] + fa[3] + 1.5)
            top, bottom = device(fa[0]), device(fa[0] + fa[2])
            color = pixel(device(fb[0] + fb[2] / 2), middle)
            assert not wallpaper(color), ("no line in the middle", color)
            painted = [(top + p, top + q) for p, q in runs(pixel(at, middle) == color for at in range(top, bottom))]
            wanted = [(device(math.ceil(max(fa[0], f[0]) + radius)), device(math.floor(min(fa[0] + fa[2], f[0] + f[2]) - radius)))
                      for f in (fb, fc)]
            assert painted == wanted, (direction, scale, "line", painted, "expected", wanted, "radius", radius)
            # Unchanged in the middle: the whole gutter, no wallpaper beside it.
            for across in range(device(fa[1] + fa[3]), device(fb[1])):
                assert pixel(device(fb[0] + fb[2] / 2), across) == color, (direction, scale, across)

            # The wallpaper shows between the curves: in the gutter, and in the
            # cut corner of every frame that meets it.
            joint = device(fc[0] - 1.5)
            for at in (top, joint, bottom - 1):
                assert wallpaper(pixel(at, middle)), (direction, scale, "gutter end", at, pixel(at, middle))
            corners = [(fa[0], fa[1] + fa[3] - 1), (fa[0] + fa[2] - 1, fa[1] + fa[3] - 1)]
            for f in (fb, fc):
                corners += [(f[0], f[1]), (f[0] + f[2] - 1, f[1])]
            corners += [(fb[0] + fb[2] - 1, fb[1] + fb[3] - 1), (fc[0], fc[1] + fc[3] - 1)]
            for along, across in corners:
                got = pixel(math.floor((along + .5) * scale), math.floor((across + .5) * scale))
                assert wallpaper(got), (direction, scale, "corner backing", (along, across), got)

            def cursor(along, across):
                ipc.move_cursor(*point(along, across))
                return ipc.get_input_state()["cursor_name"]

            # The handle is as wide as the gutter and as long as the line.
            gutter = fa[1] + fa[3]
            for f in (fb, fc):
                start = math.ceil(max(fa[0], f[0]) + radius)
                end = math.floor(min(fa[0] + fa[2], f[0] + f[2]) - radius)
                for across in range(gutter, gutter + 3):
                    for along in (start, (start + end) // 2, end - 1):
                        assert cursor(along, across) == "grab", (direction, scale, along, across, start, end)
                    for along in (start - 1, end):
                        assert cursor(along, across) != "grab", (direction, scale, "curved end", along, across)

            def drag(along, by):
                ipc.move_cursor(*point(along, gutter + 1))
                ipc.pointer_button(0x110, True)
                try:
                    ipc.move_cursor(*point(along, gutter + 1 + by))
                    ipc.wait_for_frame()
                    return ipc.get_input_state()["cursor_name"]
                finally:
                    ipc.pointer_button(0x110, False)

            # A curved end does not trade space between the tiles.
            before = frames()
            name = drag(fb[0] + fb[2] - 2, 30)
            assert name != "grabbing", (direction, scale, name)
            s.settle_all()
            # An ordinary edge may move the neighbor along, but takes nothing from it.
            assert frames()[1][3] >= before[1][3] and frames()[2][3] >= before[2][3], ("paired from a curve", before, frames())
            now = frames()
            gutter = now[0][1] + now[0][3]
            # The middle does, with the outer edges where they were.
            assert drag((now[1][0] + now[1][2] // 2), 40) == "grabbing"
            wait_for(lambda: frames()[0][3] == now[0][3] + 40 and frames()[1][3] == now[1][3] - 40
                     and frames()[2][3] == now[2][3] - 40, f"the middle did not resize both: {now} {frames()}")
            after = frames()
            assert after[0][1] == now[0][1] and after[1][1] + after[1][3] == now[1][1] + now[1][3], (now, after)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print(f"PASS: {direction} seam at scale {scale}: line and handle on the straight edges, wallpaper in the curves", flush=True)


def seam_mixed_cover(binary=None):
    """Maximize one half of a pair, then click the other's taskbar chip.

    Nothing by their shared edge then offers, or does, a paired resize; the
    maximized window keeps its size. Restored, the seam is back.
    """
    from scrolling import BASE, MOTION_OFF, Session
    with tempfile.TemporaryDirectory(prefix="rediwm-seam-mixed-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="scrolling").replace("window_gap = 8", "window_gap = 0")
        s = Session(tmp, config + 'window_controls = "border"\n' + MOTION_OFF, binary=binary)
        try:
            ipc = s.ipc
            a, b = [s.launch(f"seam-mixed-{name}", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_FILL=CLIENT) for name in "ab"]
            s.settle_all()

            def chip(window):
                if ipc.get_input_state()["keyboard_focused_window_id"] == window:
                    return  # A click would minimize it.
                box = next(c for c in ipc.get_shell_state()["taskbars"][0]["chips"] if c["window_id"] == window)["box"]
                ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                wait_for(lambda: ipc.get_input_state()["keyboard_focused_window_id"] == window, "the chip focuses its window")
                s.settle_all()
                ipc.wait_for_frame()

            def cursors():
                """Across both rims and the gutter: {offset from b's edge: names}."""
                x, y, _, height = s.frame(b)
                found = {}
                for at in (y + height // 4, y + height // 2, y + 3 * height // 4):
                    for offset in range(-16, 14):
                        ipc.move_cursor(x + offset, at)
                        found.setdefault(offset, set()).add(ipc.get_input_state()["cursor_name"])
                return found

            def drag(offset, by):
                x, y, _, height = s.frame(b)
                ipc.move_cursor(x + offset, y + height // 2)
                ipc.pointer_button(0x110, True)
                try:
                    ipc.move_cursor(x + offset + by, y + height // 2)
                    ipc.wait_for_frame()
                    return ipc.get_input_state()["cursor_name"]
                finally:
                    ipc.pointer_button(0x110, False)
                    s.settle_all()

            def hands(found):
                return sorted(offset for offset, names in found.items() if names & {"grab", "grabbing"})

            pair = s.frame(a), s.frame(b)
            assert hands(cursors()) == [-3, -2, -1], cursors()
            chip(a)
            ipc.action("maximize_window", {"id": a})
            s.settle_all()
            chip(b)
            covered = s.frame(a)
            assert s.window(a)["is_maximized"] and s.frame(b)[0] - covered[0] - covered[2] == 3, (covered, s.frame(b))
            found = cursors()
            assert not hands(found), ("an open hand beside a maximized window", found)
            for offset in (-2, 3):  # The gutter, then the facing rim.
                assert drag(offset, 60) != "grabbing"
                assert s.window(a)["is_maximized"] and s.frame(a)[2:] == covered[2:], (offset, covered, s.frame(a))
                chip(b)

            # Restored: the same handle at the same place, and it works.
            ipc.action("restore_window", {"id": a})
            wait_for(lambda: not s.window(a)["is_maximized"], "a is restored")
            s.settle_all()
            chip(b)
            now = s.frame(a), s.frame(b)
            assert now[0][2:] == pair[0][2:], (pair, now)
            assert hands(cursors()) == [-3, -2, -1], cursors()
            assert drag(-2, 40) == "grabbing"
            assert s.frame(a)[2] == now[0][2] + 40 and s.frame(b)[2] == now[1][2] - 40, (now, s.frame(a), s.frame(b))

            # A window that only a drag can move keeps the open hand on its rim.
            limits = tmp / "limits"
            limits.write_text("320 240 320 240")
            c = s.launch("seam-mixed-c", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_CONSTRAINTS=str(limits))
            ipc.action("tiling_action", {"action": "toggle_floating", "id": c})
            wait_for(lambda: s.window(c)["placement"] == "floating", "c floats")
            s.settle_all()
            x, y, _, height = s.frame(c)
            ipc.move_cursor(x + 3, y + height // 2)
            assert ipc.get_input_state()["cursor_name"] == "grab", ipc.get_input_state()
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: no paired handle beside a maximized window, and the same one after its restore", flush=True)


if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] == "mixed":
        seam_mixed_cover()
    given = os.getenv("REDIWM_TEST_SCALE")
    for each in ([float(given)] if given else [1, 1.25, 1.5]):
        for way in ("horizontal", "vertical"):
            if len(sys.argv) < 2 or sys.argv[1] == way:
                seam_curves(way, each)
