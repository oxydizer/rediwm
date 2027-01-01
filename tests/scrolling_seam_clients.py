#!/usr/bin/env python3
"""The handle between scrolling tiles, with real X11 and self-decorated windows.

`x11` is the XCB fixture, `term` a real xterm with its own border and cells,
`bare` a client that draws its shadow and knows no decoration protocol, `own` one
that a rule leaves without any frame of ours, `ssd` an ordinary window.
Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint; at the scales in
REDIWM_TEST_SCALE (or 1 and 1.25). Needs Xwayland; `term` needs xterm.
"""
import os
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import sys
import tempfile

os.environ["REDIWM_TEST_CLINT_XWAYLAND"] = "1"
sys.path.insert(1, str(Path(__file__).resolve().parent / "native_scene"))
from desktop_zoom import build_client
from ipc_client import IPCError
from scrolling_seam_curves import CLINT, base_config, session, shown
from scrolling_seam_lifecycle import MOTION_OFF, Pair, fits, free
from xwayland_support import build_client as build_x11_client, wait_for

FILL, FLOAT = "ff2468ac", "ffac6824"


def config_for():
    text = base_config().replace('other_app_chrome = "always"\n', "").replace("xwayland = false", "xwayland = true")
    text += MOTION_OFF
    for index in range(8):
        text += f'[[window_rules]]\napp_id = "own-{index}"\ndecorations = "client"\n'
    return text + '[[window_rules]]\napp_id = "float"\nfloating = true\n'


def x11_environment(s):
    display = wait_for(lambda: s.ipc.query("get_runtime_info")["xwayland_display"], "an X display")
    env = {**s.env, "DISPLAY": display}
    env.pop("WAYLAND_DISPLAY", None)
    if CLINT:
        env["XAUTHORITY"] = str(wait_for(lambda: next(s.tmp.glob("native-xauth-*"), None), "the X authority"))
    return env


def start(s, kind, name):
    if kind not in ("x11", "term"):
        env = {"REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": FILL, "REDIWM_TEST_COMMANDS": "1"}
        if kind == "bare":
            env.update(REDIWM_TEST_DECORATION="absent", REDIWM_TEST_MARGIN="24")
        return s.launch(name, stdin=subprocess.PIPE, **env)
    command = [str(s.tmp / "x11-client"), "--class", name, name, "--title", name]
    if kind == "term":
        command = ["xterm", "-bg", "#" + FILL[2:], "+sb", "-title", name, "-e", "sleep", "900"]
    with (s.tmp / f"{name}.log").open("w") as log:
        s.clients[name] = subprocess.Popen(command, env=x11_environment(s), stdin=subprocess.PIPE, stdout=log, stderr=log)
    return wait_for(lambda: next((w["id"] for w in s.ipc.get_windows() if w["title"] == name), None), "map " + name)


class Mixed(Pair):
    """As `Pair`, of two kinds, in either direction of the strip."""

    def __init__(self, s, kinds, vertical):
        self.s, self.ipc, self.kinds = s, s.ipc, kinds
        self.output = s.ipc.get_outputs()[0]
        self.axis = 1 if vertical else 0
        self.names, self.ids = [], []
        for kind in kinds:
            Mixed.made = getattr(Mixed, "made", -1) + 1
            self.names.append(f"{kind}-{Mixed.made % 8}")
            self.ids.append(start(s, kind, self.names[-1]))
            s.settle_all()
        # Classic leaves a terminal its whole cells.
        slack = 3 if CLINT or "term" not in kinds else 20
        wait_for(lambda: 3 <= self.gap() <= slack, lambda: f"{kinds}: two tiles with a gutter: {self.frames()}")
        across = 3 - self.axis
        if "term" not in kinds:
            wait_for(lambda: self.frames()[0][across] == self.frames()[1][across], lambda: f"{kinds}: both across the strip: {self.frames()}")
        for window in self.ids:
            s.settled(window)

    def gap(self):
        a, b = self.frames()
        return b[self.axis] - a[self.axis] - a[self.axis + 2]

    def grip(self):
        _, b = self.frames()
        at = [b[0] + b[2] // 3, b[1] + b[3] // 3]
        at[self.axis] = b[self.axis] - 2
        return at

    def hold(self, by):
        self.at = self.grip()
        self.move(*self.at)
        assert self.cursor() == "grab", (self.kinds, "no handle in the gutter", self.frames(), self.cursor())
        self.ipc.pointer_button(272, True)
        self.pull(by)
        assert self.cursor() == "grabbing", self.cursor()

    def pull(self, by):
        at = list(self.at)
        at[self.axis] += by
        self.move(*at)

    def after(self, before, by):
        a, b = [list(frame) for frame in before]
        a[self.axis + 2] += by
        b[self.axis] += by
        b[self.axis + 2] -= by
        return [tuple(a), tuple(b)]

    def escape(self):
        if CLINT:  # Its simulated keyboard waits for the simulated pointer.
            for down in (1, 0):
                self.s.process.input_events.sendall(struct.pack("=iii", ord("k"), 1, down))
        else:
            self.ipc.key_press("Escape")
        wait_for(lambda: self.cursor() != "grabbing", "Escape ends it")

    def at_rest(self, wanted, what):
        wait_for(lambda: self.frames() == wanted, lambda: f"{self.kinds} {what}: {wanted}, not {self.frames()}")
        wait_for(lambda: all(fits(self.ipc, window) for window in self.ids), lambda: f"{self.kinds} {what}: the clients have the sizes")
        self.s.settle_all()


def drags(pair):
    """Both follow; Escape takes it back; a release stays, with one undo."""
    s, ipc = pair.s, pair.ipc
    before = pair.frames()
    focused = ipc.get_input_state()["keyboard_focused_window_id"]
    pair.hold(20)
    pair.pull(-60)
    pair.escape()
    pair.drop()
    pair.at_rest(before, "cancelled")
    pair.hold(20)
    pair.pull(-60)
    pair.pull(48)
    pair.drop()
    free(s)
    pair.at_rest(pair.after(before, 48), "dragged")
    assert ipc.get_input_state()["keyboard_focused_window_id"] == focused, "the focus moved"
    ipc.action("undo", {})
    pair.at_rest(before, "undone")


def x_server(s):
    for path in Path("/proc").glob("[0-9]*"):
        try:
            if path.joinpath("comm").read_text().strip() == "Xwayland" and f"XDG_RUNTIME_DIR={s.tmp}".encode() in path.joinpath("environ").read_bytes():
                return int(path.name)
        except OSError:
            continue
    raise AssertionError("no X server")


def pauses(pair, which):
    """One does not answer for the whole drag. The other one follows, nothing
    waits for the first, and it has its place once it answers."""
    s, ipc = pair.s, pair.ipc
    before = pair.frames()
    kind = pair.kinds[which]
    pid = x_server(s) if kind in ("x11", "term") else s.clients[pair.names[which]].pid
    other = 1 - which
    for by in (-70, 70):
        os.kill(pid, signal.SIGSTOP)
        try:
            pair.hold(by // 2)
            pair.pull(by)
            wanted = pair.after(before, by)
            if pair.kinds[other] not in ("x11", "term"):
                wait_for(lambda: pair.frames()[other] == wanted[other] and fits(ipc, pair.ids[other]),
                         lambda: f"{pair.kinds}: the other one follows: {wanted[other]}, not {pair.frames()[other]}")
            ipc.pointer_button(272, False)
            shown(ipc)
            free(s)
        finally:
            os.kill(pid, signal.SIGCONT)
        pair.at_rest(wanted, f"{kind} answers late")
        ipc.action("undo", {})
        pair.at_rest(before, "undone")


def color(ipc, point):
    scale = ipc.get_outputs()[0]["scale"]
    try:
        sample = ipc.sample_pixels(*(round(value * scale) for value in point), 1, 1)
    except IPCError as error:
        assert str(error) == "CaptureUnavailable", error  # Clint, while a layout is on its way.
        return None
    return f"{sample.get('SamplePixels', sample)['pixels'][0]:08x}"


def stacking(s, pair):
    """A window that floats over both tiles stays there, also for the pointer."""
    ipc = s.ipc
    a, b = pair.frames()
    float_id = s.launch("float", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_FILL=FLOAT)
    s.settled(float_id)
    corner = [a[0] + a[2] // 2, a[1] + a[3] // 2]
    corner[pair.axis] = b[pair.axis] - 120
    ipc.action("move_window_to", {"id": float_id, "x": corner[0], "y": corner[1]})
    s.settled(float_id)
    box = ipc.get_window_debug(float_id)["client_box"]
    # Two points of it, over either tile, and not where the handle is held.
    points = []
    for along in (30, 200):
        point = [box["x"] + 30, box["y"] + 30]
        point[pair.axis] += along
        points.append([round(value) for value in point])
    assert points[0][pair.axis] < b[pair.axis] - 3 and points[1][pair.axis] > b[pair.axis], (points, a, b)

    def above(what):
        shown(ipc)
        for point in points:
            wait_for(lambda: color(ipc, point) == FLOAT, lambda: f"{pair.kinds} {what}: {point} shows {color(ipc, point)}", timeout=5)
            pair.move(*point)
            shown(ipc)
            hovered = ipc.get_input_state()["pointer_focused_window_id"]
            assert hovered == float_id, (pair.kinds, what, point, hovered, float_id)

    grip = pair.grip
    pair.grip = lambda: [value if index == pair.axis else pair.frames()[1][index] + 40 for index, value in enumerate(grip())]
    above("at first")
    before = pair.frames()
    pair.hold(-30)
    pair.pull(40)
    pair.escape()
    pair.drop()
    pair.at_rest(before, "cancelled")
    above("cancelled")
    pair.hold(40)
    pair.drop()
    pair.at_rest(pair.after(before, 40), "dragged")
    above("dragged")
    ipc.action("undo", {})
    pair.at_rest(before, "undone")
    above("undone")
    for window in pair.ids:
        ipc.action("minimize_window", {"id": window})
        wait_for(lambda: s.window(window)["is_minimized"], "minimized")
        ipc.action("restore_window", {"id": window})
        wait_for(lambda: not s.window(window)["is_minimized"], "restored")
        s.settle_all()
        pair.at_rest(before, "restored")
        ipc.focus_window(float_id)
        above("a tile restored")
    s.close("float")
    wait_for(lambda: all(w["id"] != float_id for w in ipc.get_windows()), "it closed")
    pair.grip = grip


def closes(pair):
    """One closes while the handle is held: the other one is left alone."""
    s, ipc = pair.s, pair.ipc
    pair.hold(40)
    s.close(pair.names[1])
    wait_for(lambda: all(w["id"] != pair.ids[1] for w in ipc.get_windows()), "it closed")
    pair.pull(-90)
    shown(ipc)
    held = s.frame(pair.ids[0])
    pair.pull(90)
    shown(ipc)
    assert s.frame(pair.ids[0]) == held, (pair.kinds, "a lone tile followed the pointer", held, s.frame(pair.ids[0]))
    pair.drop()
    free(s)
    wait_for(lambda: fits(ipc, pair.ids[0]), lambda: f"{pair.kinds}: {ipc.get_window_debug(pair.ids[0])}")


PAIRS = [("x11", "ssd"), ("ssd", "x11"), ("x11", "x11"), ("term", "ssd"), ("term", "term"), ("bare", "ssd"), ("ssd", "bare"), ("bare", "x11"),
         ("own", "ssd"), ("own", "x11"), ("own", "own")]


def run(kinds, direction, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-seam-clients-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        build_x11_client(tmp)
        s = session(tmp, config_for(), direction, scale, None)
        try:
            pair = Mixed(s, kinds, direction == "vertical")
            drags(pair)
            for which in (0, 1):
                pauses(pair, which)
            stacking(s, pair)
            closes(pair)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print(f"PASS: {'+'.join(kinds)} {direction} at {scale}", flush=True)


def main(only):
    chosen = [tuple(name.split("+")) for name in only] or [pair for pair in PAIRS
        if ("term" not in pair or shutil.which("xterm")) and (CLINT or ("term" not in pair and pair != ("own", "own")))]
    scales = [float(os.environ["REDIWM_TEST_SCALE"])] if os.environ.get("REDIWM_TEST_SCALE") else [1.0, 1.25]
    for scale in scales:
        for direction in ("horizontal", "vertical"):
            for kinds in chosen:
                run(kinds, direction, scale)


if __name__ == "__main__":
    main(sys.argv[1:])
