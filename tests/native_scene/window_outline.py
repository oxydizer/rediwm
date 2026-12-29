#!/usr/bin/env python3
"""A theme's window outline in Clint: the picture, the pointer and the controls
follow the same polygon. Real button events from the private libinput fixture,
simulated KMS."""
import os
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from native_scene.chrome_parity import Chrome, GREEN, RED, run

# Cut top corners, and a notch 40 deep in the left side.
SHAPE = "0 24, 24 0, -24 0, -0 24, -0 -0, 0 -0, 0 -60, 40 -60, 40 -140, 0 -140"
SLANT = "0 0, -90 0, -0 90, -0 -0, 0 -0"
THEME = '[theme]\nwindow_shape = "%s"\nwindow_border = "#ffffff"\nwindow_bg = "#202020"\nborder_glow_enabled = false\nshadow = "#00000000"\n'
WHITE = (255, 255, 255)


def close(one, two, most=40):
    return max(abs(a - b) for a, b in zip(one, two)) <= most


def shot(desk: Chrome):
    time.sleep(0.2)
    return desk.picture(desk.screen)


def shaped(desk: Chrome, picture, wid, client, under):
    """The outline of the frame as it is now, with `under` showing in the cuts."""
    x, y, w, h = desk.frame(wid)
    notch = y + h - 100
    at = lambda *point: picture.getpixel(point)
    assert close(at(x + 20, notch), under), ("notch", at(x + 20, notch), under)
    assert close(at(x + 60, notch), client), ("beyond the notch", at(x + 60, notch))
    # The outer ring runs round the notch, over the client, and is thin.
    ring = [i for i in range(36, 60) if close(at(x + i, notch), WHITE)]
    assert ring and ring[0] in (40, 41) and len(ring) <= 3, ("ring", ring, [at(x + i, notch) for i in range(36, 48)])
    # The rim above and below the notch is whole.
    for side in (notch - 60, notch + 60):
        assert close(at(x, side), WHITE), ("left edge", side, at(x, side))
    # A cut corner shows what is behind, and the straight rim begins past it.
    assert not close(at(x + 28, y), under) and close(at(x + 28, y), WHITE), at(x + 28, y)
    assert close(at(x + w - 1, y + h - 1), WHITE), "an uncut corner is square"


def shape(desk: Chrome):
    b, a = desk.window("shape-b", GREEN, 60, 90), desk.window("shape-a", RED, 200, 130)
    for wid, size in ((b, (900, 500)), (a, (500, 380))):
        desk.do("set_window_size", id=wid, width=size[0], height=size[1])
    first = desk.settle()
    client = (first[a]["x"] + 250, first[a]["y"] + 200)
    red, green = (shot(desk).getpixel(point) for point in (client, (first[b]["x"] + 60, first[b]["y"] + 200)))
    shaped(desk, shot(desk), a, red, green)
    x, y, w, h = desk.frame(a)
    assert close(shot(desk).getpixel((x + 4, y + 4)), green), "the cut corner"

    # The notch belongs to the window behind, the ring beside it to this one.
    desk.ipc.focus_window(a)
    desk.click(x + 20, y + h - 100)
    assert desk.focused() == b, "a click in the notch went to the window it is cut from"
    desk.ipc.focus_window(a)
    desk.settle()
    desk.click(x + 60, y + h - 100)
    assert desk.focused() == a

    # A half keeps the outline, a maximized window has none.
    desk.click(*desk.rim(a, "right"))
    half = desk.settle()
    assert half[a]["placement"] == "manual"
    x, y, w, h = desk.frame(a)
    behind = shot(desk).getpixel((x + 20, y + h - 100))
    assert not close(behind, red), "a half lost its notch"
    shaped(desk, shot(desk), a, red, behind)
    desk.click(*desk.rim(a, "top"))
    x, y, w, h = desk.frame(a)
    picture = shot(desk)
    assert close(picture.getpixel((x + 30, y + h - 100)), red) and close(picture.getpixel((x, y)), WHITE), "a maximized frame is square"
    desk.click(*desk.rim(a, "top"))
    shaped(desk, shot(desk), a, red, behind)


def controls(desk: Chrome):
    """The titlebar's buttons keep in from a slanted end, and act where they show."""
    a = desk.window("outline-a", RED, 200, 130)
    desk.do("set_window_size", id=a, width=500, height=380)
    x, y, w, _ = desk.frame(a)
    boxes = {row["name"]: row["global_box"] for row in desk.ipc.get_widget_tree(f"window/{a}")["widgets"]}
    for name, box in boxes.items():
        # The end runs from 90 in at the top to the side 90 down.
        corner = (x + w) - (box["x"] + box["width"]) + box["y"] - y
        assert corner >= 90, (name, box, "outside the outline")
    middle = lambda name: (boxes[name]["x"] + boxes[name]["width"] // 2, boxes[name]["y"] + boxes[name]["height"] // 2)
    glyph = shot(desk).getpixel(middle("close"))
    assert max(glyph) > 90, ("no cross there", glyph)
    # Where the button would be without the cut there is only the desktop.
    before = desk.settle()
    desk.click(x + w - 25, y + 20)
    assert desk.settle() == before
    assert desk.click(*middle("maximize"))[a]["is_maximized"]


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    for case in [(shape, "classic", "border", THEME % SHAPE), (controls, "classic", "buttons", THEME % SLANT)]:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            run(*case)
