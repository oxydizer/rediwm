#!/usr/bin/env python3
"""What X11 clients are told about their window: ICCCM's WM_STATE while it is
shown, minimized and withdrawn, a first map that starts minimized, and a client
that minimizes its own window. Runs against Classic, or Clint with
REDIWM_TEST_BACKEND=clint. Needs Xwayland.
"""
from pathlib import Path
import tempfile

from xwayland_decorations import CLINT, X11, config
from desktop_zoom import build_client
from scrolling import Session
from xwayland_support import build_client as build_x11_client, wait_for

WITHDRAWN, NORMAL, ICONIC = 0, 1, 3


def is_state(window, wanted, what):
    """The property as the client reads it."""
    def seen():
        count = len(window.said("wm-state"))
        window.tell("wm-state")
        answer = wait_for(lambda: window.said("wm-state")[count:], f"{window.name} answers")[-1]
        return int(answer.split()[1])
    wait_for(lambda: seen() == wanted, lambda: f"{what}: WM_STATE is {seen()}, not {wanted}")


def focused(ipc):
    return ipc.get_input_state()["keyboard_focused_window_id"]


def minimizes(s):
    """The user's minimize and restore; Show Desktop is neither."""
    ipc = s.ipc
    window = X11(s, "ordinary")
    is_state(window, NORMAL, "shown")
    before = window.boxes(), window.insets()
    ipc.action("minimize_window", {"id": window.id})
    is_state(window, ICONIC, "minimized")
    ipc.focus_window(window.id)
    is_state(window, NORMAL, "restored")
    wait_for(lambda: (window.boxes(), window.insets()) == before, lambda: f"the frame came back: {before}, {window.boxes()}")
    ipc.action("show_desktop", {})
    is_state(window, NORMAL, "behind Show Desktop")
    ipc.action("show_desktop", {})
    wait_for(lambda: focused(ipc) == window.id, "Show Desktop gives the focus back")
    return window


def starts_iconic(s, other):
    """Listed at once, hidden and without the focus. Restored it is a window
    like any other, also for fullscreen."""
    ipc = s.ipc
    assert focused(ipc) == other.id
    # Classic shows such a window at once.
    window = X11(s, "iconic", *(["mode-premap-iconic"] if CLINT else []))
    if not CLINT:
        ipc.action("minimize_window", {"id": window.id})
    is_state(window, ICONIC, "started minimized")
    assert window.state()["is_minimized"] and focused(ipc) == other.id, (window.state(), focused(ipc))
    ipc.focus_window(window.id)
    is_state(window, NORMAL, "restored")
    wait_for(lambda: focused(ipc) == window.id, "it has the focus")
    assert window.framed() and window.insets() == other.insets(), (window.insets(), other.insets())
    floating = window.boxes()
    window.tell("fullscreen-after-normal")
    output = ipc.get_outputs()[0]
    whole = (0, 0, output["logical_width"], output["logical_height"])
    wait_for(lambda: window.boxes()[1] == whole, lambda: f"fullscreen once it is shown: {whole}, not {window.boxes()}")
    is_state(window, NORMAL, "fullscreen")
    window.tell("mode-change 0 1")
    wait_for(lambda: window.boxes() == floating, lambda: f"out of fullscreen: {floating}, not {window.boxes()}")
    window.tell("unmap")
    wait_for(lambda: window.id not in {w["id"] for w in ipc.get_windows()}, "withdrawn")
    is_state(window, WITHDRAWN, "withdrawn")
    window.tell("mode-premap-normal", "map")
    window.id = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["title"] == window.name), None), "mapped again")
    s.settled(window.id)
    is_state(window, NORMAL, "mapped again")
    assert not window.state()["is_minimized"] and window.framed()
    return window


def ignores_the_first(s):
    """Wine takes the first NormalState for a passing one when it had started
    the window minimized, as Warframe's, and asks for nothing before another."""
    window = X11(s, "impatient", "fullscreen-after-second-normal")
    output = s.ipc.get_outputs()[0]
    whole = (0, 0, output["logical_width"], output["logical_height"])
    wait_for(lambda: window.boxes()[1] == whole, lambda: f"told again once it is shown: {whole}, not {window.boxes()}")
    is_state(window, NORMAL, "fullscreen")


def minimizes_itself(s, window, other):
    ipc = s.ipc
    ipc.focus_window(window.id)
    wait_for(lambda: focused(ipc) == window.id, "focused")
    before = window.boxes()
    window.tell("iconify")
    wait_for(lambda: window.state()["is_minimized"], "the client minimized its window")
    is_state(window, ICONIC, "iconified")
    wait_for(lambda: focused(ipc) == other.id, lambda: f"the other window has the focus, not {focused(ipc)}")
    ipc.focus_window(window.id)
    is_state(window, NORMAL, "restored")
    wait_for(lambda: window.boxes() == before and focused(ipc) == window.id, "back in its place, with the focus")


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-lifecycle-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        build_x11_client(tmp)
        s = Session(tmp, config("buttons", "always", 1.25), scale="1" if CLINT else "1.25", binary=None)
        try:
            other = minimizes(s)
            print("PASS: WM_STATE follows minimize and restore, not Show Desktop")
            window = starts_iconic(s, other)
            print("PASS: a window that starts minimized is listed, restored, fullscreen and withdrawn")
            minimizes_itself(s, window, other)
            print("PASS: a client minimizes its own window")
            # Classic tells it once, and such a window stays as it is there.
            if CLINT:
                ignores_the_first(s)
                print("PASS: a client that wants its state twice gets it, and is fullscreen")
        finally:
            s.stop()


if __name__ == "__main__":
    main()
