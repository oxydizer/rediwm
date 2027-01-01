#!/usr/bin/env python3
"""The frame of X11 windows: who gets one, where it leaves the client, and that
its controls work. Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint;
at the scales in REDIWM_TEST_SCALE (or 1 and 1.25). Needs Xwayland.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

os.environ["REDIWM_TEST_CLINT_XWAYLAND"] = "1"
sys.path.insert(1, str(Path(__file__).resolve().parent / "native_scene"))
from desktop_zoom import build_client
from ipc_client import IPCError
from scrolling import BASE, MOTION_OFF, Session
from scrolling_seam_clients import CLINT, x11_environment
from scrolling_seam_curves import shown
from xwayland_support import build_client as build_x11_client, wait_for

RULES = """[[window_rules]]
x11_instance = "ruled"
decorations = "client"
[[window_rules]]
x11_class = "forced"
decorations = "server"
[[window_rules]]
app_id = "plain"
decorations = "client"
"""


def config(controls, policy, scale):
    text = ("[ipc]\nautomation = true\n" if CLINT else "") + BASE.format(mode="canvas").replace("xwayland = false", "xwayland = true")
    # These geometry fixtures intentionally express X11 coordinates in 1x logical pixels.
    text += f'xwayland_scale = 1.0\nwindow_controls = "{controls}"\nother_app_chrome = "{policy}"\nfocus_zoom = "keep"\n{MOTION_OFF}{RULES}'
    return text + f'[[outputs]]\nname = "{"NATIVE" if CLINT else "HEADLESS"}-1"\nscale = {scale}\n'


class X11:
    """One client of the XCB fixture."""

    def __init__(self, s, name, *before, instance=None):
        self.s, self.ipc, self.name = s, s.ipc, name
        self.log = s.tmp / f"{name}.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen(
                [str(s.tmp / "x11-client"), "--no-map", "--class", instance or name, name, "--title", name],
                env=x11_environment(s), stdin=subprocess.PIPE, stdout=log, stderr=log)
        s.clients[name] = self.process
        self.tell(*before, "map")
        self.id = wait_for(lambda: next((w["id"] for w in self.ipc.get_windows() if w["title"] == name), None), f"map {name}")
        s.settled(self.id)

    def tell(self, *lines):
        self.process.stdin.write("".join(line + "\n" for line in lines).encode())
        self.process.stdin.flush()

    def said(self, start):
        return [line for line in self.log.read_text().splitlines() if line.startswith(start)]

    def state(self):
        return self.s.window(self.id)

    def boxes(self):
        debug = self.ipc.get_window_debug(self.id)
        return tuple(tuple(round(debug[box][k]) for k in ("x", "y", "width", "height")) for box in ("chrome_box", "client_box"))

    def frame(self):
        return self.boxes()[0]

    def insets(self):
        (fx, fy, fw, fh), (cx, cy, cw, ch) = self.boxes()
        return cx - fx, cy - fy, fx + fw - cx - cw, fy + fh - cy - ch

    def framed(self):
        return self.ipc.get_window_debug(self.id)["decoration_mode"] == "server"

    def becomes(self, wanted, what):
        wait_for(lambda: self.frame() == wanted, lambda: f"{what}: {wanted}, not {self.boxes()}")
        self.told(what)

    def told(self, what):
        """The client knows the place and size that is shown."""
        self.s.settled(self.id)
        x, y, w, h = self.boxes()[1]
        wait_for(lambda: not self.said("configure ") or self.said("configure ")[-1] == f"configure {x} {y} {w} {h}",
                 lambda: f"{what}: at {(x, y, w, h)}, the client was told {self.said('configure ')[-1:]}")


def click(ipc, x, y):
    ipc.move_cursor(x, y)
    shown(ipc)
    ipc.pointer_button(272, True)
    try:
        ipc.pointer_button(272, False)
    except IPCError as error:
        assert str(error) == "ButtonNotHeld", error  # The press has closed its window.
    shown(ipc)


def drag(ipc, start, *points):
    ipc.move_cursor(*start)
    shown(ipc)
    ipc.pointer_button(272, True)
    for point in points:
        ipc.move_cursor(*point)
        shown(ipc)
    ipc.pointer_button(272, False)
    shown(ipc)


def who(s, controls, policy):
    """Rules win over the policy, the policy over the client's hints."""
    titled = (7, 32, 7, 7) if controls == "border" else (1, 35, 1, 1)
    rim = (7, 7, 7, 7)
    # Border controls need their rim.
    always = policy == "always" or controls == "border"
    never = policy == "never" and controls == "buttons"
    wanted = {
        "plain": ((), None, titled),
        "wants-border": (("motif 2",), None, titled),
        "wants-all": (("motif 1",), None, titled),
        "wants-none": (("motif 0",), None, rim if always else (0, 0, 0, 0)),
        "by-instance": ((), "ruled", (0, 0, 0, 0)),
        "forced": (("motif 0",), None, titled),
    }
    for name, (before, instance, insets) in wanted.items():
        if name == "wants-none" and controls == "buttons" and always:
            insets = titled
        if never and name != "forced":
            insets = (0, 0, 0, 0)
        window = X11(s, name, *before, instance=instance)
        assert window.insets() == insets and window.framed() == any(insets), (controls, policy, name, window.insets(), "wanted", insets)
        window.told(name)
        s.close(name)
    # The client changes its mind while it is shown.
    window = X11(s, "changes")
    client = window.boxes()[1]
    if not always and not never:
        for hint, insets in ((0, (0, 0, 0, 0)), (1, titled)):
            window.tell(f"motif {hint}")
            wait_for(lambda: window.insets() == insets, lambda: f"{hint}: {window.insets()}")
            assert window.boxes()[1][2:] == client[2:], window.boxes()
    # Its popup is its own.
    window.tell("popup")
    wait_for(lambda: window.said("popup-geometry"), "a popup")
    assert len(s.ipc.get_windows()) == 1, s.ipc.get_windows()
    window.tell("close-popup")
    # Its dialog is a window like others, over it and all on the display.
    window.tell("dialog about About About")
    about = wait_for(lambda: next((w for w in s.ipc.get_windows() if w["title"] == "About"), None), "a dialog")
    s.settled(about["id"])
    debug = s.ipc.get_window_debug(about["id"])
    assert (debug["decoration_mode"] == "server") == window.framed(), debug
    assert debug["chrome_box"]["x"] >= 0 and debug["chrome_box"]["y"] >= 0, debug
    window.tell("close-dialog")
    wait_for(lambda: len(s.ipc.get_windows()) == 1, "the dialog closed")
    s.close("changes")


def place(s):
    """A place that was asked for is the frame's, and all of it is shown."""
    output = s.ipc.get_outputs()[0]
    for at in ((200, 150), (5, 1), (3000, 2000)):
        window = X11(s, "placed", f"configure {at[0]} {at[1]} 300 200")
        x, y, w, h = window.frame()
        if at[0] < 3000:
            assert (x, y) == at, (at, window.boxes())
        elif CLINT:  # Classic keeps only the client's size on it.
            assert (x + w, y + h) == (output["logical_width"], output["logical_height"] - 44), (at, window.boxes())
        assert window.boxes()[1][2:] == (300, 200), window.boxes()
        window.told("placed")
        s.close("placed")


def controls_work(s, controls):
    ipc = s.ipc
    window = X11(s, "held", "configure 300 130 400 300")
    other = s.launch("other", REDIWM_TEST_NO_CHILD="1")
    s.settled(other)
    ipc.action("move_window_to", {"id": other, "x": 20, "y": 420})
    ipc.focus_window(other)
    left, top, right, bottom = window.insets()
    x, y, w, h = home = window.frame()

    def title(box):
        return box[0] + box[2] // 3, box[1] + top - 8

    # A press in the client is the client's, where it was made.
    click(ipc, x + left + 50, y + top + 60)
    wait_for(lambda: window.said("button-press"), "a click in the client")
    # Native scaling gives X11 pixels of its own.
    assert window.said("button-press") == ["button-press 1 50 60"], window.said("button-press")
    ipc.focus_window(other)
    pressed = len(window.said("button-press"))

    # The titlebar moves it, with the client's place, and takes the focus.
    drag(ipc, title(home), (title(home)[0] + 30, title(home)[1] + 20), (title(home)[0] + 75, title(home)[1] - 40))
    window.becomes((x + 75, y - 40, w, h), "moved")
    assert ipc.get_input_state()["keyboard_focused_window_id"] == window.id
    ipc.action("undo", {})
    window.becomes(home, "undone")

    # It is resized by its edges and corners; what does not move stays. With
    # buttons Clint holds them on the rim only, for every window.
    out = 2 if controls == "border" else -1
    for grip, by, wanted in (
        ((x + w + out, y + h // 2), (40, 0), (x, y, w + 40, h)),
        ((x - 1 - out, y + h // 2), (-50, 0), (x - 50, y, w + 50, h)),
        ((x + w + out, y + h + (out if out > 0 else -9)), (30, 25), (x, y, w + 30, h + 25)),
        ((x + w // 2, y - 1 - out), (0, -35), (x, y - 35, w, h + 35)),
    ) if CLINT else ():  # On Classic no X11 window gets a new size during a drag, xterm neither.
        far = grip[0] + by[0], grip[1] + by[1]
        near = grip[0] + by[0] // 2, grip[1] + by[1] // 2
        drag(ipc, grip, near, far)
        window.becomes(wanted, f"resized by {by}")
        ex, ey, ew, eh = wanted
        back = [grip[0] + by[0], grip[1] + by[1]]
        drag(ipc, back, near, grip)
        window.becomes(home, f"back from {by}")

    # Maximized by its control, and back by the same one.
    output = ipc.get_outputs()[0]

    def control(box, what):
        fx, fy, fw, fh = box
        if controls == "border":
            return {"maximize": (fx + fw // 2, fy + 3), "minimize": (fx + fw // 2, fy + fh - 3), "left": (fx + 3, fy + fh // 2),
                    "corner": (fx + fw - 4, fy + 30)}[what]
        # Three buttons at the end of the bar.
        return {"maximize": (fx + fw - 41, fy + top // 2), "minimize": (fx + fw - 66, fy + top // 2)}[what]

    click(ipc, *control(home, "maximize"))
    wait_for(lambda: window.state()["is_maximized"], lambda: f"maximized: {window.state()}")
    wait_for(lambda: window.frame()[:3] == (0, 0, output["logical_width"]), lambda: f"maximized: {window.boxes()}")
    window.told("maximized")
    full = window.frame()
    assert window.insets() == (left, top, right, bottom), window.boxes()
    # Fullscreen has no frame, and comes back to what it was.
    window.tell("mode-change 1 1")
    whole = (0, 0, output["logical_width"], output["logical_height"])
    wait_for(lambda: window.boxes() == (whole, whole), lambda: f"fullscreen: {window.boxes()}")
    window.told("fullscreen")
    window.tell("mode-change 0 1")
    window.becomes(full, "out of fullscreen")
    click(ipc, *control(full, "maximize"))
    window.becomes(home, "restored")
    window.tell("mode-change 1 1")
    wait_for(lambda: window.boxes() == (whole, whole), "fullscreen again")
    window.tell("mode-change 0 1")
    window.becomes(home, "out of fullscreen to where it floated")

    # Pulled out of the maximized place by its titlebar.
    if CLINT:
        click(ipc, *control(home, "maximize"))
        window.becomes(full, "maximized again")
        start = title(full)
        drag(ipc, start, (start[0] + 5, start[1] + 60), (start[0] + 40, start[1] + 150))
        wait_for(lambda: window.frame()[2:] == home[2:] and not window.state()["is_maximized"], lambda: f"pulled out: {window.boxes()}")
        window.told("pulled out")
        fx, fy, fw, fh = window.frame()
        assert fx < start[0] + 40 < fx + fw and 0 <= start[1] + 150 - fy <= top, (window.frame(), start)
        at = title(window.frame())
        drag(ipc, at, (at[0] + x - fx, at[1] + y - fy))
        window.becomes(home, "home again")

    if controls == "border":
        # A side of the rim puts it there, the same one takes it back.
        for what in ("left", "corner"):
            click(ipc, *control(home, what))
            wait_for(lambda: window.frame() != home and window.frame()[2:] != home[2:], "a tile")
            window.told(what)
            tile = window.frame()
            assert window.insets() == (left, top, right, bottom), window.boxes()
            if what == "left":
                assert tile[:2] == (0, 0) or tile[0] == tile[1] == 8, tile
                assert abs(tile[2] - output["logical_width"] // 2) <= 12 and tile[3] == full[3] - 2 * tile[1], (tile, full)
            else:
                assert tile[0] > output["logical_width"] // 2 - 1 and tile[3] < full[3] // 2 + 1, (tile, full)
            click(ipc, *control(tile, what))
            window.becomes(home, f"back from {what}")

    # Dropped at the side of the display it fills that half; pulled away it
    # floats in its own size again.
    start = title(home)
    drag(ipc, start, (120, start[1]), (0, output["logical_height"] // 3))
    wait_for(lambda: window.frame()[0] <= 8 and window.frame()[2:] != home[2:], lambda: f"the left half: {window.boxes()}")
    window.told("the left half")
    half = window.frame()
    assert window.insets() == (left, top, right, bottom) and abs(half[2] - output["logical_width"] // 2) <= 12, window.boxes()
    if CLINT:
        start = title(half)
        drag(ipc, start, (start[0] + 60, start[1] + 60), (start[0] + 160, start[1] + 120))
        wait_for(lambda: window.frame()[2:] == home[2:], lambda: f"pulled off the side: {window.boxes()}")
        window.told("off the side")

    home = window.frame()
    click(ipc, *control(home, "minimize"))
    wait_for(lambda: window.state()["is_minimized"], "minimized")
    ipc.action("restore_window", {"id": window.id})
    window.becomes(home, "back from the taskbar")
    # None of all this was the client's.
    assert len(window.said("button-press")) == pressed, window.said("button-press")
    fx, fy, fw, fh = home
    click(ipc, fx + fw - (left + 12 if controls == "border" else 14), fy + left + (top - left) // 2)
    wait_for(lambda: window.said("close"), "closed by its button")
    s.close("other")


def run(name, controls, policy, scale, check):
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-frame-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        build_x11_client(tmp)
        s = Session(tmp, config(controls, policy, scale), scale="1" if CLINT else str(scale))
        try:
            check(s)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print(f"PASS: X11 frames, {name}, {controls}, {policy} at {scale}", flush=True)


def main(only):
    scales = [float(os.environ["REDIWM_TEST_SCALE"])] if os.environ.get("REDIWM_TEST_SCALE") else [1.0, 1.25]
    for scale in scales:
        for controls in ("border", "buttons"):
            if not only or "who" in only:
                for policy in ("automatic", "always", "never") if scale == scales[0] else ("automatic",):
                    run("who", controls, policy, scale, lambda s: who(s, controls, policy))
            if not only or "place" in only:
                run("place", controls, "always", scale, place)
            if not only or "controls" in only:
                run("controls", controls, "always", scale, lambda s: controls_work(s, controls))


if __name__ == "__main__":
    main(sys.argv[1:])
