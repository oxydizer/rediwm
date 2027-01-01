#!/usr/bin/env python3
"""A theme's window outline in Clint: the picture, the pointer and the controls
follow the same polygon. Real button events from the private libinput fixture,
simulated KMS."""
import os
from pathlib import Path
import sys
import tempfile
import time

from PIL import Image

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


def maximized_rounding(desk: Chrome, enabled: bool):
    """A and B change only the maximized frame, not its size or fullscreen."""
    desk.ipc.wait_for("wallpaper_presented", timeout_ms=10000)
    before = shot(desk)
    a = desk.window("round-max", RED, 200, 130)
    floating = desk.settle()
    assert desk.do("maximize_window", id=a)[a]["is_maximized"]
    x, y, w, h = desk.frame(a)
    desk.point(x + w // 2, y + h // 2)
    picture = shot(desk)
    # At 100% scale the very corner is outside the theme's curved frame.
    # The straight top rim must still be drawn and its control must still work.
    assert close(picture.getpixel((x + w // 2, y)), WHITE), "missing straight rim"
    for corner in ((x, y), (x + w - 1, y), (x, y + h - 1), (x + w - 1, y + h - 1)):
        if enabled:
            assert close(picture.getpixel(corner), before.getpixel(corner)), ("wallpaper in maximized corner", corner, picture.getpixel(corner), before.getpixel(corner))
            assert desk.hit(corner[0], corner[1], desk.screen) != a, "the cut corner hits the maximized window"
        else:
            assert close(picture.getpixel(corner), WHITE), ("square maximized corner", corner, picture.getpixel(corner))
    assert not desk.click(*desk.rim(a, "top"))[a]["is_maximized"], "maximize control lost"
    assert desk.settle() == floating
    assert desk.do("fullscreen_window", id=a)[a]["placement"] == "fullscreen"
    screen = shot(desk)
    client = screen.getpixel((screen.width // 2 + 50, screen.height // 2))
    for p in ((0, 0), (screen.width - 1, 0), (0, screen.height - 1), (screen.width - 1, screen.height - 1)):
        assert close(screen.getpixel(p), client), ("true fullscreen corner", p, screen.getpixel(p), client)


def rounding_a(desk):
    maximized_rounding(desk, False)


def rounding_b(desk):
    maximized_rounding(desk, True)


FOCUS_THEME = 'inactive_dim = false\nother_app_chrome = "always"\nworkspace_window_chrome = true\n[theme]\nwindow_border = "#ffffff"\nworkspace_active_border = "#f6a648"\nwindow_bg = "#202020"\nborder_glow_enabled = false\nshadow = "#00000000"\n'
FOCUS_AMBER = (246, 166, 72)


def focus_outline(desk: Chrome):
    """The accent follows actual focus immediately, without changing placement."""
    a, b = desk.on(desk.screen, "focus-a", RED), desk.on(desk.screen, "focus-b", GREEN)
    desk.settle()
    before = {wid: desk.frame(wid) for wid in (a, b)}
    for focused, other in ((a, b), (b, a)):
        x, y, w, h = before[focused]
        desk.point(x + w // 2, y + h // 2)
        desk.ipc.focus_window(focused)
        desk.settle()
        assert desk.focused() == focused
        picture = shot(desk)
        for wid, expected in ((focused, FOCUS_AMBER), (other, WHITE)):
            x, y, w, _ = before[wid]
            pixel = picture.getpixel((x + w // 2, y))
            assert close(pixel, expected, 25), ("focus outline", wid, pixel, expected)
        assert {wid: desk.frame(wid) for wid in (a, b)} == before, "focus changed geometry"


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    for case in [(shape, "classic", "border", THEME % SHAPE), (controls, "classic", "buttons", THEME % SLANT), (focus_outline, "scrolling", "border", FOCUS_THEME)]:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            if case[0] is focus_outline:
                run(*case, env_extra={"WLR_RENDERER": os.environ.get("REDIWM_TEST_RENDERER", "pixman")})
            else:
                run(*case)
    for case, enabled in ((rounding_a, False), (rounding_b, True)):
        if len(sys.argv) < 2 or case.__name__ in sys.argv[1:]:
            # Use the same rounded rectangle theme, not an arbitrary polygon.
            with tempfile.TemporaryDirectory(prefix="clint-round-max-") as directory:
                wall = Path(directory) / "wall.png"
                Image.new("RGB", (32, 32), (216, 32, 176)).save(wall)
                run(case, "classic", "border", f'wallpaper = "{wall}"\n' + THEME % "",
                    env_extra={"REDIWM_NATIVE_ROUNDED_MAXIMIZED": "1" if enabled else "0"})
