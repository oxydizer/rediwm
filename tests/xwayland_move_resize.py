#!/usr/bin/env python3
"""X11 clients that draw their own frame ask the window manager to move or resize
them (_NET_WM_MOVERESIZE), by the button that is held in them and no other way.
A resize keeps to the client's size increments. Runs against Classic, or Clint
with REDIWM_TEST_BACKEND=clint. Needs Xwayland.
"""
from pathlib import Path
import tempfile

from xwayland_decorations import CLINT, X11, config
from ipc_client import IPCError
from scrolling import Session
from scrolling_seam_curves import shown
from xwayland_support import build_client as build_x11_client, wait_for

BASE, STEP = (4, 6), (10, 20)
TOP_LEFT, RIGHT, BOTTOM_RIGHT, MOVE, KEYBOARD_MOVE, CANCEL = 0, 3, 4, 8, 10, 11


def middle(window):
    x, y, w, h = window.boxes()[1]
    return x + w // 2, y + h // 2


def hold(window):
    """Presses in the client, and waits until it knows."""
    at, count = middle(window), len(window.said("button-press"))
    window.ipc.move_cursor(*at)
    shown(window.ipc)
    window.ipc.pointer_button(272, True)
    wait_for(lambda: len(window.said("button-press")) > count, f"{window.name} gets the press")
    return at


def ask(window, direction):
    """Returns once the window manager has read it: the title came after it."""
    window.titles = getattr(window, "titles", 0) + 1
    title = f"{window.name} {window.titles}"
    window.tell(f"move-resize {direction}", f"title {title}")
    wait_for(lambda: window.state()["title"] == title, "the request was read")


def to(ipc, at, dx, dy):
    ipc.move_cursor(at[0] + dx, at[1] + dy)
    shown(ipc)


def release(ipc):
    ipc.pointer_button(272, False)
    shown(ipc)


def whole(size, base, step):
    return base + (size - base) // step * step


def moved(box, dx, dy):
    return box[0] + dx, box[1] + dy, box[2], box[3]


def client_is(window, wanted, what, held=False):
    wait_for(lambda: window.boxes()[1] == wanted, lambda: f"{what}: {wanted}, not {window.boxes()[1]}")
    if not held:  # Nothing is settled before that.
        window.told(what)


def moves_and_resizes(window):
    ipc = window.ipc
    box = window.boxes()[1]
    at = hold(window)
    ask(window, MOVE)
    to(ipc, at, 60, 40)
    client_is(window, moved(box, 60, 40), "it moves with the pointer", held=True)
    release(ipc)
    to(ipc, at, 200, 90)
    client_is(window, moved(box, 60, 40), "until the button is let go")
    for direction, dx, dy in ((BOTTOM_RIGHT, 57, 33), (RIGHT, 38, 25), (TOP_LEFT, -47, -31), (TOP_LEFT, 26, 29)):
        x, y, w, h = window.boxes()[1]
        sign = -1 if direction == TOP_LEFT else 1
        width = whole(w + sign * dx, BASE[0], STEP[0])
        height = h if direction == RIGHT else whole(h + sign * dy, BASE[1], STEP[1])
        wanted = (x, y, width, height)
        if direction == TOP_LEFT:
            wanted = (x + w - width, y + h - height, width, height)
        at = hold(window)
        ask(window, direction)
        window.tell("stripes")  # Classic waits for a picture first.
        to(ipc, at, dx, dy)
        client_is(window, wanted, f"direction {direction}, in whole steps", held=True)
        release(ipc)
        window.tell("stripes")
        client_is(window, wanted, f"direction {direction}, let go")


def refuses(window, other):
    """Only by a press that this window got, and that is still held."""
    ipc = window.ipc
    box, beside = window.boxes(), other.boxes()

    def still(what):
        assert (window.boxes(), other.boxes()) == (box, beside), (what, window.boxes(), box, other.boxes(), beside)

    at = hold(window)
    count = len(window.said("button-release"))
    release(ipc)
    wait_for(lambda: len(window.said("button-release")) > count, "it gets the release")
    ask(window, MOVE)
    to(ipc, at, 30, 30)
    still("the button is up")
    at = hold(other)
    ask(window, MOVE)
    to(ipc, at, 30, 30)
    still("the press is another window's")
    release(ipc)
    at = hold(window)
    for direction in (KEYBOARD_MOVE, 12, 0xffffffff):
        ask(window, direction)
    to(ipc, at, 30, 30)
    still("no such direction")
    release(ipc)


def cancels(window):
    """The client may take back what it asked for, and nothing else."""
    ipc = window.ipc
    box = window.boxes()[1]
    for direction in (MOVE, BOTTOM_RIGHT):
        at = hold(window)
        ask(window, direction)
        to(ipc, at, 50, 40)
        wait_for(lambda: window.boxes()[1] != box, "it follows")
        ask(window, CANCEL)
        client_is(window, box, f"direction {direction}, canceled")
        # Settled is only a window that nothing holds.
        ask(window, direction)
        client_is(window, box, "the same press does not start another")
        try:
            release(ipc)
        except IPCError as error:  # The test's own button went with the move.
            assert str(error) in ("ButtonNotHeld", "Unavailable"), error
    # The user's own move, by the title.
    x, y, w, _ = window.frame()
    at = x + w // 3, y + 14
    ipc.move_cursor(*at)
    shown(ipc)
    ipc.pointer_button(272, True)
    to(ipc, at, 40, 30)
    ask(window, CANCEL)
    to(ipc, at, 70, 50)
    client_is(window, moved(box, 70, 50), "the user's own move goes on", held=True)
    release(ipc)


def stays_fullscreen(window):
    ipc = window.ipc
    window.tell("mode-change 1 1")
    output = ipc.get_outputs()[0]
    full = (0, 0, output["logical_width"], output["logical_height"])
    client_is(window, full, "fullscreen")
    for direction in (MOVE, BOTTOM_RIGHT):
        at = hold(window)
        ask(window, direction)
        to(ipc, at, -80, -60)
        client_is(window, full, f"direction {direction}, still fullscreen", held=True)
        release(ipc)


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-move-") as directory:
        tmp = Path(directory)
        build_x11_client(tmp)
        s = Session(tmp, config("buttons", "automatic", 1), scale="1")
        try:
            window = X11(s, "asks", f"steps {STEP[0]} {STEP[1]} {BASE[0]} {BASE[1]}", "resize 404 306")
            moves_and_resizes(window)
            # Classic takes any request, also in fullscreen, and knows no cancel.
            if CLINT:
                other = X11(s, "other", "configure 900 500 160 120")
                s.ipc.focus_window(window.id)
                refuses(window, other)
                cancels(window)
                stays_fullscreen(window)
        finally:
            s.stop()
    print("PASS: X11 clients move and resize by the button that is held")


if __name__ == "__main__":
    main()
