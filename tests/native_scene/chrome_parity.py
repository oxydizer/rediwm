#!/usr/bin/env python3
"""Clint's window controls against Classic's rules: presses on the Border rim,
segments without a command, tiles resized from the gap, un-maximizing, and the
wheel on a titlebar. Real button, motion and wheel events from the private
libinput fixture, simulated KMS."""
import os
from pathlib import Path
import struct
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client
from ipc_client import IPCClient, spawn_compositor, stop_process
from native_scene.layout_drag import Drags, GREEN, RED

LEFT, RIGHT_BUTTON = 0x110, 0x111
CONFIG = """[ipc]
automation = true
[compositor]
desktop_mode = "{mode}"
window_controls = "{controls}"
xwayland = false
{extra}"""


class Chrome(Drags):
    def __init__(self, ipc, tmp, process):
        super().__init__(ipc, tmp)
        self.source = process.input_events
        self.screen = ipc.get_outputs()[0]

    def send(self, kind, first=0, second=0):
        self.source.sendall(struct.pack("=iii", ord(kind), first, second))

    def window(self, name, color, x, y):
        wid = self.on(self.screen, name, color)
        self.do("move_window_to", id=wid, x=x, y=y)
        return wid

    def frame(self, wid):
        box = self.ipc.get_window_debug(wid)["chrome_box"]
        return box["x"], box["y"], box["width"], box["height"]

    def rim(self, wid, slot):
        """The middle of a segment, from the frame as it is now."""
        x, y, w, h = self.frame(wid)
        depth = self.ipc.get_window_debug(wid)["frame_border"] // 2
        return {"top": (x + w // 2, y + depth), "bottom": (x + w // 2, y + h - 1 - depth),
                "left": (x + depth, y + h // 2), "right": (x + w - 1 - depth, y + h // 2)}[slot]

    def click(self, x, y, button=LEFT, tremor=0):
        self.point(x, y)
        self.send("b", button, 1)
        if tremor:
            self.send("m", tremor, 0)
        self.send("b", button, 0)
        return self.settle()

    def focused(self):
        row = self.ipc.get_focused_window()
        return row and row["id"]

    def pixel(self, x, y):
        time.sleep(0.15)
        return self.picture(self.screen).getpixel((x, y))


def press(desk):
    """A rim click runs its segment's command: with either button, with a hand
    that is not quite still, and without the focus."""
    a, b = desk.window("rim-a", RED, 100, 120), desk.window("rim-b", GREEN, 700, 200)
    first = desk.settle()
    assert desk.focused() == b
    for button, tremor in ((LEFT, 0), (LEFT, 3), (RIGHT_BUTTON, 0)):
        after = desk.click(*desk.rim(a, "left"), button, tremor)
        assert after[a]["placement"] == "manual", (hex(button), tremor, first[a], after[a])
        assert desk.focused() == b, f"button {button:#x} moved the focus"
        assert desk.click(*desk.rim(a, "left"), button) == first, "the same segment takes it back"
    # Traveling cancels the click; it moves a floating window, which gets the focus.
    x, y = desk.rim(a, "left")
    desk.point(x, y)
    desk.send("b", LEFT, 1)
    for _ in range(4):
        desk.send("m", 10, 0)
    desk.send("b", LEFT, 0)
    after = desk.settle()
    assert after[a]["placement"] == "floating" and after[a]["x"] == first[a]["x"] + 40, (first[a], after[a])
    assert desk.focused() == a


def unavailable(desk):
    """A segment without a command says so, and does nothing."""
    os.environ["REDIWM_TEST_CONSTRAINTS"] = str(desk.tmp / "fixed")
    (desk.tmp / "fixed").write_text("300 200 300 200\n")
    fixed = desk.window("rim-fixed", RED, 100, 120)
    del os.environ["REDIWM_TEST_CONSTRAINTS"]
    free = desk.window("rim-free", GREEN, 600, 120)
    first = desk.settle()
    colors = {}
    for wid in (fixed, free):
        x, y = desk.rim(wid, "top")
        desk.point(600, 600)
        rest = desk.pixel(x, y)
        desk.point(x, y)
        colors[wid] = desk.pixel(x, y)
        assert colors[wid] != rest, "a segment under the pointer shows"
    # The theme's accent, against a faint neutral tint.
    accent, faint = (max(abs(a - b) for a, b in zip(colors[wid], rest)) for wid in (free, fixed))
    assert faint < 0.7 * accent, f"an unavailable segment looks like any other: {colors}"
    assert desk.click(*desk.rim(fixed, "top"))[fixed] == first[fixed], "a fixed-size window was maximized"
    assert desk.click(*desk.rim(free, "top"))[free]["is_maximized"]


def gap(desk):
    """Border controls leave the gap between two tiles to resize them."""
    a, b = desk.on(desk.screen, "gap-a", RED), desk.on(desk.screen, "gap-b", GREEN)
    first = desk.settle()
    x, y, w, h = desk.frame(a)
    other = desk.frame(b)
    assert other[0] - (x + w) >= 4, (x, w, other)
    desk.point((x + w + other[0]) // 2, y + h // 2)
    desk.send("b", LEFT, 1)
    for _ in range(4):
        desk.send("m", 20, 0)
    desk.send("b", LEFT, 0)
    after = desk.settle()
    assert after[a]["width"] == first[a]["width"] + 80 and after[b]["width"] == first[b]["width"] - 80, (first, after)
    # The rim itself still belongs to its control, not to the resize.
    for wid in (a, b):
        slot = "right" if wid == a else "left"
        px, py = desk.rim(wid, slot)
        desk.point(px, py)
        desk.send("b", LEFT, 1)
        for _ in range(4):
            desk.send("m", 10, 0)
        desk.send("b", LEFT, 0)
        assert desk.settle() == after, "a dragged rim of a tile does nothing"


def restore(desk):
    """Leaving a maximize goes back to the tile it came from."""
    a = desk.window("back-a", RED, 100, 120)
    floating = desk.settle()
    tiled = desk.click(*desk.rim(a, "left"))
    assert tiled[a]["placement"] == "manual"
    assert desk.click(*desk.rim(a, "top"))[a]["is_maximized"]
    back = desk.click(*desk.rim(a, "top"))
    assert back == tiled, (tiled, back)
    assert desk.click(*desk.rim(a, "left")) == floating, "and then to where it floated"


def wheel(desk):
    """The wheel on a titlebar, where the user has turned it on."""
    a = desk.window("wheel-a", RED, 100, 120)
    first = desk.settle()

    def turn(steps):
        x, y, w, _ = desk.frame(a)
        desk.point(x + w // 2, y + 20)
        # Natural scrolling is on: libinput reports the opposite of the wheel.
        desk.send("w", -15 * steps, -120 * steps)
        return desk.settle()

    assert turn(-1)[a]["is_maximized"], "up maximizes"
    assert turn(-1)[a]["is_maximized"], "and stays"
    assert turn(1) == first, "down restores"
    time.sleep(0.4)
    assert turn(1)[a]["is_minimized"], "and a new turn minimizes"


def run(scenario, mode="classic", controls="border", extra="", env_extra=None):
    with tempfile.TemporaryDirectory(prefix="clint-chrome-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(mode=mode, controls=controls, extra=extra), env_extra={"REDIWM_IPC_AUTOMATION": "1", **(env_extra or {})})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Chrome(ipc, tmp, compositor)
                scenario(desk)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-1500:])
            raise
        finally:
            for client in desk.clients.values() if desk else ():
                client.kill()
                client.wait()
            stop_process(compositor)
            log.close()
    print(f"PASS: chrome parity, {scenario.__name__}", flush=True)


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    cases = [(press,), (unavailable,), (gap, "tiling", "border", "window_gap = 10\n"), (restore,),
             (wheel, "classic", "buttons", "[input]\ntitlebar_scroll_window_actions = true\n")]
    for case in cases:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            run(*case)
