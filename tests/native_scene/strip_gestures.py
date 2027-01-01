#!/usr/bin/env python3
"""Moving a strip in Clint with a touchpad, and its gliding: private libinput
events and simulated KMS whose page flips are the clock. No host session."""
import math
import mmap
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from layout_undo import Desk
from saved_layout import press
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

GAP = 48
HOME = GAP
CLOCK = "frame-clock"
PAN = 2  # [input] pan_speed: a finger's way counts twice
CONFIG = """[ipc]
automation = true
[compositor]
desktop_mode = "scrolling"
xwayland = false
window_gap = {gap}
scroll_column_width = 0.6
[keybinds.workspace]
"super+left" = "focus_left"
"super+right" = "focus_right"
{extra}"""
LEFT, RIGHT, SUPER, ESCAPE, KEY_A, KEY_SHIFT = 105, 106, 125, 1, 30, 42


class Frames:
    """The compositor's clock and its display in the hands of the test, one
    60 Hz frame at a time. Otherwise the display shows a frame at once, and how
    many there are only tells how fast this machine paints."""
    PERIOD = 1_000_000_000 // 60

    def __init__(self, desk):
        self.desk, self.flips = desk, desk.process.flips
        self.asked, self.shown = threading.Semaphore(0), threading.Semaphore(0)

    def __enter__(self):
        file = (self.desk.tmp / CLOCK).open("r+b")
        self.page = mmap.mmap(file.fileno(), 8)
        file.close()
        self.advance(time.monotonic_ns())
        self.event, self.flips.showing, self.flips.now = self.flips.showing, self, lambda: self.now
        return self

    def __exit__(self, *_):
        self.flips.showing = self.event
        # Real time goes on from here, never back.
        time.sleep(max(0, self.now - time.monotonic_ns()) / 1e9)
        self.flips.now = time.monotonic_ns
        self.page[:] = bytes(8)
        self.shown.release()

    def advance(self, now):
        self.now = now
        self.page[:] = struct.pack("=q", now)

    def wait(self):
        """The display has a frame to show."""
        self.asked.release()
        self.shown.acquire()

    def show(self):
        """False if nothing asks for a frame."""
        if not self.asked.acquire(timeout=1):
            return False
        self.advance(self.now + self.PERIOD)
        self.shown.release()
        return True

    def watch(self, wid):
        """(ms from now, x) for every frame until none is asked for."""
        start, rows = self.now, []
        while self.asked.acquire(timeout=1):
            self.asked.release()
            rows.append(((self.now - start) / 1e6, self.desk.x(wid)))
            assert len(rows) < 200, f"it never rests: {rows[-5:]}"
            self.show()
        return rows


def pan(ms):
    """What is left of the way: Classic's `camera_pan`, 160 ms ease out cubic."""
    return max(0, 1 - ms / 160) ** 3


def move(ms):
    """Classic's `window_move`, a critically damped spring of stiffness 800."""
    at = math.sqrt(800) * max(0, ms) / 1000
    return (1 + at) * math.exp(-at)


def follows(rows, curve):
    """Every frame is where the curve is then, to the pixel and the millisecond."""
    first, last = rows[0][1], rows[-1][1]
    assert abs(first - last) > 40, rows
    for ms, x in rows:
        ends = sorted(last + (first - last) * curve(ms + slack) for slack in (-1.5, 1.5))
        assert ends[0] - 1 <= x <= ends[1] + 1, f"{ms:.0f} ms: {x}, not {ends}, in {rows}"


class Pad(Desk):
    """A desk with a touchpad."""

    def __init__(self, ipc, tmp, process):
        super().__init__(ipc, tmp)
        self.process, self.logs = process, {}
        self.send("a", 2)

    def open(self, name):
        path = self.tmp / f"{name}.log"
        env = dict(os.environ, XDG_RUNTIME_DIR=str(self.tmp), WAYLAND_DISPLAY=wayland_display_name(self.tmp), REDIWM_TEST_NO_CHILD="1")
        with path.open("w") as out:
            client = subprocess.Popen(["stdbuf", "-oL", str(self.tmp / "client"), "--app-id", name, "--title", name], env=env, stdout=out)
        wait_for(lambda: any(row["app_id"] == name for row in self.ipc.get_windows()), name)
        wid = next(row["id"] for row in self.ipc.get_windows() if row["app_id"] == name)
        self.clients[wid], self.logs[wid] = client, path
        self.settle()
        return wid

    def send(self, kind, first=0, second=0):
        self.process.input_events.sendall(struct.pack("=iii", ord(kind), first, second))

    def swipe(self, *steps, fingers=3, lift=True, cancel=False, pause=0.0, rest=0.0):
        self.send("s", fingers)
        for dx, dy in steps:
            self.send("S", dx, dy)
            time.sleep(pause)
        time.sleep(rest)
        if lift or cancel:
            self.send("e", int(cancel))

    def x(self, wid):
        return next(row["x"] for row in self.ipc.get_windows() if row["id"] == wid)

    def focused(self):
        row = self.ipc.get_focused_window()
        return row and row["id"]

    def queued(self):
        return self.process.flips.count("queued")

    def quiet(self):
        """No frame comes any more, but for the clock in the bar."""
        self.settle()
        time.sleep(0.15)
        before = self.queued()
        time.sleep(0.6)
        assert self.queued() - before <= 1, f"{self.queued() - before} late frames"

    def pointer(self):
        state = self.ipc.get_input_state()
        return state["pointer_x"], state["pointer_y"]


def three(desk):
    ids = [desk.open(f"pad-{name}") for name in "abcd"]
    desk.ipc.focus_window(ids[0])
    desk.ipc.move_cursor(600, 300)
    desk.quiet()
    # Where the first column rests: the gap and its own frame.
    global HOME
    HOME = desk.x(ids[0])
    return ids


def swipes(desk):
    a, b, c, d = three(desk)
    rows = desk.settle()
    pitch = rows[b]["x"] - rows[a]["x"]
    assert 0 < pitch - rows[a]["width"] < 2 * GAP and GAP <= rows[a]["x"] < GAP + 8, rows
    configures = {wid: desk.logs[wid].read_text().count("configure") for wid in (c, d)}
    at = desk.pointer()

    # 1:1 with the fingers and along the strip only, held where it is.
    desk.swipe((-25, 40), (-25, -90), lift=False)
    wait_for(lambda: desk.x(a) == HOME - 50 * PAN, f"the strip follows, not {desk.x(a)}")
    assert all(desk.settle()[wid]["y"] == rows[wid]["y"] for wid in rows) and desk.focused() == a
    desk.quiet()
    # Lifted at rest: back to the nearest edge, the first column.
    desk.send("e")
    wait_for(lambda: desk.x(a) == HOME, "back to the edge")
    desk.quiet()
    # Farther: the next column, and the focus with it. No window is resized, the
    # others hear nothing at all, and no client hears of the gesture.
    desk.swipe(*[(-40, 0)] * 8, rest=0.15)
    wait_for(lambda: desk.focused() == b and desk.x(b) > 0, f"the second column, not {desk.focused()} {desk.x(b)}")
    desk.quiet()
    now = desk.settle()
    assert 0 <= now[b]["x"] and now[b]["x"] + now[b]["width"] <= 1280 and now[b]["width"] == rows[b]["width"], now
    assert configures == {wid: desk.logs[wid].read_text().count("configure") for wid in (c, d)}
    assert desk.pointer() == at and not any("axis" in desk.logs[wid].read_text() for wid in (a, b, c, d))

    # Past the start it gives way, less and less, and springs back.
    desk.ipc.focus_window(a)
    desk.quiet()
    desk.swipe((100, 0), (100, 0), lift=False)
    wait_for(lambda: HOME < desk.x(a) < HOME + 200 * PAN, f"the rubber band, {desk.x(a)}")
    desk.quiet()
    desk.send("e")
    wait_for(lambda: desk.x(a) == HOME, "it springs back")
    # A fling goes on by itself, the other way back; a canceled one does not.
    with Frames(desk) as clock:
        desk.send("s", 3)
        for _ in range(8):
            desk.send("S", -16)
            assert clock.show()
        desk.send("e")
        glide = clock.watch(a)
    assert glide[-1][1] < HOME - 8 * 16 * PAN - 100, f"it goes on, {glide}"
    assert 8 + len(glide) > 12, "a glide has frames"
    follows(glide, pan)
    desk.quiet()
    reached = desk.settle()
    assert 0 <= reached[desk.focused()]["x"] and reached[desk.focused()]["x"] + reached[a]["width"] <= 1280
    desk.swipe(*[(16, 0)] * 12, pause=0.012)
    wait_for(lambda: desk.settle()[a]["x"] == HOME, f"and back, {desk.x(a)}")
    desk.quiet()
    with Frames(desk) as clock:
        desk.send("s", 3)
        desk.send("S", -50)
        assert clock.show()
        desk.send("e", 1)
        follows(clock.watch(a), pan)
    assert desk.x(a) == HOME and desk.focused() == a
    desk.quiet()
    desk.swipe(*[(-16, 0)] * 3, pause=0.012, cancel=True)
    seen = []
    for _ in range(80):
        seen.append(desk.x(a))
        time.sleep(0.01)
    assert seen[-1] == HOME, (seen, HOME)
    assert min(seen) >= HOME - 3 * 16 * PAN and desk.focused() == a, seen
    desk.quiet()


def frames(desk):
    """However many events come, the windows move once per shown frame."""
    a, *_ = three(desk)
    showing = desk.process.flips.showing
    desk.send("s", 3)
    desk.send("S", -5)
    wait_for(lambda: desk.x(a) == HOME - 5 * PAN, "it moves")
    desk.quiet()
    showing.clear()
    desk.send("S", -5)
    wait_for(lambda: desk.x(a) == HOME - 10 * PAN, "the frame that is on its way")
    for _ in range(20):
        desk.send("S", -2)
    time.sleep(0.2)
    assert desk.x(a) == HOME - 10 * PAN, "no more before it shows"
    showing.set()
    wait_for(lambda: desk.x(a) == HOME - 50 * PAN, f"all of it with the next one, {desk.x(a)}")
    desk.quiet()
    desk.send("e", 1)
    wait_for(lambda: desk.x(a) == HOME, "back")
    desk.quiet()


def fingers(desk):
    """Two fingers: over a window they are the client's, over a gap the strip's."""
    a, b, c, d = three(desk)
    rows = desk.settle()
    heard = lambda wid: desk.logs[wid].read_text().count("axis")
    y = rows[a]["y"] + rows[a]["height"] // 2
    desk.ipc.move_cursor(rows[a]["x"] + 200, y)
    desk.send("f", -30, -10)
    desk.send("f")
    wait_for(lambda: heard(a) >= 1, "the client hears it")
    assert desk.settle() == rows
    before = heard(a)
    desk.ipc.move_cursor(rows[a]["x"] + rows[a]["width"] + GAP // 2, y)
    assert desk.ipc.hit_test(rows[a]["x"] + rows[a]["width"] + GAP // 2, y).get("window_id") is None
    # Until they lift, also when a window comes under the pointer.
    for _ in range(4):
        desk.send("f", -50, 3)
    wait_for(lambda: desk.x(a) == HOME - 200 * PAN, f"the strip, {desk.x(a)}")
    time.sleep(0.12)
    desk.send("f")
    wait_for(lambda: desk.focused() == b, "the column it shows")
    desk.quiet()
    # They are the client's again. A wheel always was.
    now = desk.settle()
    desk.ipc.move_cursor(now[b]["x"] + 200, y)
    desk.send("f", 40, 0)
    wait_for(lambda: heard(b) >= 1, "the client under the pointer")
    assert desk.settle() == now and heard(a) == before


def others(desk):
    """What is not a three-finger swipe, or comes at the wrong time, moves nothing."""
    ids = three(desk)
    a = ids[0]
    rows = desk.settle()
    for count in (2, 4, 5):
        desk.swipe((-60, 0), (-60, 0), fingers=count)
    desk.send("S", -80)
    desk.send("e")
    time.sleep(0.1)
    assert desk.settle() == rows
    # A held button has the pointer.
    desk.send("b", 0x110, 1)
    desk.swipe((-60, 0), (-60, 0))
    time.sleep(0.1)
    assert desk.settle() == rows
    desk.send("b", 0x110, 0)
    # A pinch takes over from a swipe: the strip comes to rest.
    desk.swipe((-20, 0), lift=False)
    wait_for(lambda: desk.x(a) == HOME - 20 * PAN, "it follows")
    time.sleep(0.12)
    desk.send("i", 2)
    wait_for(lambda: desk.x(a) == HOME, "it rests")
    desk.send("S", -80)
    desk.send("e")
    desk.quiet()
    assert desk.settle() == rows


def taken(desk):
    """A workspace switch or a lock ends the gesture, and nothing hidden asks for frames."""
    a, b, *_ = three(desk)
    desk.swipe((-30, 0), lift=False)
    wait_for(lambda: desk.x(a) == HOME - 30 * PAN, "it follows")
    desk.ipc.action("switch_workspace", {"workspace": 2})
    desk.quiet()
    desk.send("S", -300)
    desk.quiet()
    desk.ipc.action("switch_workspace", {"workspace": 1})
    desk.send("S", -300)
    desk.send("e")
    wait_for(lambda: desk.x(a) == HOME, f"it came to rest, {desk.x(a)}")
    desk.quiet()

    # Gliding when it is hidden: at rest when it returns.
    desk.swipe(*[(-40, 0)] * 8, pause=0.005)
    desk.ipc.action("switch_workspace", {"workspace": 2})
    desk.quiet()
    desk.ipc.action("switch_workspace", {"workspace": 1})
    desk.quiet()
    now = desk.settle()
    assert 0 <= now[desk.focused()]["x"] and now[desk.focused()]["x"] + now[a]["width"] <= 1280, now
    desk.ipc.focus_window(a)
    desk.quiet()

    fixture = Path(tempfile.mkdtemp(prefix="strip-lock-"))
    try:
        compile_fixture(fixture)
        desk.swipe((-30, 0), lift=False)
        wait_for(lambda: desk.x(a) == HOME - 30 * PAN, "it follows")
        env = dict(os.environ, XDG_RUNTIME_DIR=str(desk.tmp), WAYLAND_DISPLAY=wayland_display_name(desk.tmp))
        lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        assert lock.stdout.readline() == "locked\n"
        for _ in range(5):
            desk.send("S", -80)
        time.sleep(0.2)
        before = desk.queued()
        time.sleep(0.5)
        assert desk.queued() - before <= 1, "frames behind the lock"
        lock.stdin.write("unlock\n")
        lock.stdin.flush()
        assert lock.stdout.readline() == "unlocked\n"
        lock.kill()
        lock.wait()
    finally:
        shutil.rmtree(fixture)
    desk.send("S", -80)
    desk.send("e")
    wait_for(lambda: desk.x(a) == HOME, f"it came to rest, {desk.x(a)}")
    desk.quiet()


class Apps:
    """Windows of tests/gesture_client.c, which tell what they hear."""

    def __init__(self, desk):
        self.desk, self.logs, self.processes = desk, {}, {}
        shared = Path(subprocess.check_output(["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
        sources = []
        for name, path in (("pointer-gestures", "unstable/pointer-gestures/pointer-gestures-unstable-v1.xml"),
                           ("shortcuts-inhibit", "unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml"),
                           ("xdg-shell", "stable/xdg-shell/xdg-shell.xml")):
            sources.append(desk.tmp / f"{name}.c")
            subprocess.run(["wayland-scanner", "client-header", shared / path, desk.tmp / f"{name}-client-protocol.h"], check=True)
            subprocess.run(["wayland-scanner", "private-code", shared / path, sources[-1]], check=True)
        subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{desk.tmp}", Path(__file__).resolve().parent.parent / "gesture_client.c", *sources,
                        "-lwayland-client", "-o", desk.tmp / "gestures"], check=True)
        self.env = dict(os.environ, XDG_RUNTIME_DIR=str(desk.tmp), WAYLAND_DISPLAY=wayland_display_name(desk.tmp))

    def show(self, name, start=True):
        desk = self.desk
        if start:
            self.logs[name] = desk.tmp / f"{name}.log"
            with self.logs[name].open("a") as out:
                self.processes[name] = subprocess.Popen([desk.tmp / "gestures", name], env=self.env, stdin=subprocess.PIPE, stdout=out, text=True)
        wait_for(lambda: any(row["app_id"] == name for row in desk.ipc.get_windows()), name)
        wid = next(row["id"] for row in desk.ipc.get_windows() if row["app_id"] == name)
        desk.clients[wid] = self.processes[name.removesuffix("-second")]
        desk.quiet()
        return wid

    def tell(self, name, line):
        self.processes[name].stdin.write(line + "\n")
        self.processes[name].stdin.flush()

    def over(self, wid):
        self.desk.ipc.focus_window(wid)
        self.desk.quiet()
        row = self.desk.settle()[wid]
        self.desk.ipc.move_cursor(row["x"] + 200, row["y"] + 200)

    def heard(self, name, *lines):
        """Exactly these, since the last time."""
        read = lambda: self.logs[name].read_text().splitlines()
        try:
            wait_for(lambda: len(read()) >= len(lines), "gestures", timeout=3)
        finally:
            assert read() == list(lines), (name, read(), lines)
        time.sleep(0.05)
        assert read() == list(lines), (name, read(), lines)
        os.truncate(self.logs[name], 0)

    def nothing(self):
        time.sleep(0.05)
        said = {name: path.read_text() for name, path in self.logs.items()}
        assert not any(said.values()), said


def clients(desk):
    """What the strip does not take is the window's under the pointer: from the
    begin to the end, or until something comes between them."""
    apps = Apps(desk)
    app, other = apps.show("app"), apps.show("other")
    apps.over(app)
    home = desk.x(app)
    # Each kind, whole, to the window and to no other client.
    for fingers in (2, 4):
        desk.swipe((7, -3), (1, 0), fingers=fingers)
        apps.heard("app", f"swipe {fingers} in 1", "swiped 7 -3", "swiped 1 0", "swipe done")
    desk.swipe((7, -3), fingers=4, cancel=True)
    apps.heard("app", "swipe 4 in 1", "swiped 7 -3", "swipe cancelled")
    desk.send("i", 2)
    desk.send("I", 7, -3)
    desk.send("S", 9, 9)  # no part of a pinch
    desk.send("n")
    apps.heard("app", "pinch 2 in 1", "pinched 7 -3 1.5 -2", "pinch done")
    # Fingers that rest and then swipe: the hold is the window's, the swipe is not.
    desk.send("h", 3)
    desk.send("H", 1)
    desk.swipe((-20, 0), lift=False)
    wait_for(lambda: desk.x(app) == home - 20 * PAN, "the strip has three fingers")
    apps.heard("app", "hold 3 in 1", "hold cancelled")
    # Taken shortcuts do not take a swipe that is on its way, but the next one.
    apps.tell("app", "inhibit")
    time.sleep(0.2)
    desk.send("X", 3)  # another device rests, and swipes in between
    desk.send("x", -300)
    desk.send("S", -10)
    wait_for(lambda: desk.x(app) == home - 30 * PAN, f"still the strip's own, {desk.x(app)}")
    desk.send("e", 1)
    wait_for(lambda: desk.x(app) == home, "back")
    desk.quiet()
    apps.nothing()
    desk.swipe((-20, 0), lift=False)
    apps.heard("app", "swipe 3 in 1", "swiped -20 0")
    press(desk.ipc, ESCAPE)  # Super+Escape, and the window still has this one
    desk.send("x", -300)
    desk.send("S", -10)
    desk.send("e")
    apps.heard("app", "swiped -10 0", "swipe done")
    assert desk.x(app) == home
    desk.swipe((-20, 0), cancel=True)
    desk.quiet()
    apps.nothing()

    # A pinch takes over from a swipe that never ended.
    desk.send("s", 4)
    desk.send("i", 2)
    desk.send("n")
    apps.heard("app", "swipe 4 in 1", "swipe cancelled", "pinch 2 in 1", "pinch done")

    # So does one that the strip takes, and the window hears the end of its own.
    desk.send("s", 4)
    desk.send("s", 3)
    desk.send("S", -20)
    wait_for(lambda: desk.x(app) == home - 20 * PAN, "the strip")
    desk.send("e", 1)
    apps.heard("app", "swipe 4 in 1", "swipe cancelled")
    desk.quiet()

    # Whatever ends it, it ends once, and the rest is nobody's.
    def cut(act, kind="swipe"):
        apps.over(app)
        desk.send(*(("s", 4) if kind == "swipe" else ("h", 2)))
        apps.heard("app", f"{kind} {4 if kind == 'swipe' else 2} in 1")
        act()
        apps.heard("app", f"{kind} cancelled")
        desk.send("S", 5, 5)
        desk.send(*("e" if kind == "swipe" else "H"))
        apps.nothing()

    cut(lambda: desk.ipc.move_cursor(640, 1))  # the bar or the background
    cut(lambda: apps.over(other), "hold")
    cut(lambda: desk.ipc.action("switch_workspace", {"workspace": 2}))
    desk.ipc.action("switch_workspace", {"workspace": 1})
    cut(lambda: desk.send("r", 2))
    desk.send("a", 2)

    fixture = Path(tempfile.mkdtemp(prefix="gesture-lock-"))
    try:
        compile_fixture(fixture)
        apps.over(app)
        desk.send("i", 2)
        apps.heard("app", "pinch 2 in 1")
        screen = subprocess.Popen([str(fixture / "fixture"), "lock"], env=apps.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        assert screen.stdout.readline() == "locked\n"
        apps.heard("app", "pinch cancelled")
        desk.send("I", 5, 5)
        screen.stdin.write("unlock\n")
        screen.stdin.flush()
        assert screen.stdout.readline() == "unlocked\n"
        screen.kill()
        screen.wait()
        desk.send("I", 5, 5)
        desk.send("n")
        apps.nothing()
    finally:
        shutil.rmtree(fixture)

    # The window goes and another one of the same client comes under the pointer.
    apps.tell("app", "second")
    second = apps.show("app-second", start=False)
    apps.over(app)
    desk.send("s", 4)
    apps.heard("app", "swipe 4 in 1")
    apps.tell("app", "unmap")
    apps.heard("app", "swipe cancelled")
    desk.quiet()
    desk.ipc.focus_window(second)
    desk.quiet()
    now = desk.settle()[second]
    desk.ipc.move_cursor(now["x"] + 200, now["y"] + 200)
    desk.send("S", 5, 5)
    desk.send("e")
    apps.nothing()
    desk.swipe((5, 5), fingers=4)
    apps.heard("app", "swipe 4 in 2", "swiped 5 5", "swipe done")
    # A client that ends while it has one.
    desk.send("s", 4)
    apps.heard("app", "swipe 4 in 2")
    apps.processes["app"].kill()
    wait_for(lambda: len(desk.ipc.get_windows()) == 1, "it is gone")
    apps.over(other)
    desk.send("S", 5, 5)
    desk.send("e")
    apps.nothing()
    desk.swipe((5, 5), fingers=4)
    apps.heard("other", "swipe 4 in 1", "swiped 5 5", "swipe done")


def typing(desk):
    """Strict disable-while-typing: a palm begins no gesture while its owner
    types, nor for half a second after, as it does not scroll either."""
    apps = Apps(desk)
    app = apps.show("app")
    apps.over(app)
    home = desk.x(app)

    def every():
        desk.send("h", 2)
        desk.send("H")
        desk.send("i", 2)
        desk.send("I", 7, -3)
        desk.send("n")
        desk.swipe((7, -3), fingers=4)
        desk.send("f", 0, 6)
        desk.send("f")

    passes = ("hold 2 in 1", "hold done", "pinch 2 in 1", "pinched 7 -3 1.5 -2", "pinch done",
              "swipe 4 in 1", "swiped 7 -3", "swipe done", "scrolled 0 6")
    every()
    apps.heard("app", *passes)
    desk.send("k", KEY_SHIFT, 1)  # no typing by itself
    every()
    apps.heard("app", *passes)
    desk.send("k", KEY_SHIFT, 0)
    # What began before goes on to its end.
    desk.send("i", 2)
    desk.send("k", KEY_A, 1)
    desk.send("I", 7, -3)
    desk.send("n")
    apps.heard("app", "pinch 2 in 1", "pinched 7 -3 1.5 -2", "pinch done")
    every()
    desk.swipe((-60, 0), lift=False)
    apps.nothing()
    assert desk.x(app) == home
    desk.send("k", KEY_A, 0)
    released = time.monotonic()
    every()
    apps.nothing()
    assert time.monotonic() - released < 0.5, "too slow to say anything"
    time.sleep(released + 0.51 - time.monotonic())
    every()
    apps.heard("app", *passes)


def unplugged(desk):
    """The touchpad goes with the strip in hand: the strip comes to rest, and
    neither the rest of that swipe nor the next one is mistaken for it."""
    apps = Apps(desk)
    app, _ = apps.show("app"), apps.show("other")
    apps.over(app)
    home = desk.x(app)
    desk.swipe((-30, 0), lift=False)
    wait_for(lambda: desk.x(app) == home - 30 * PAN, "it follows")
    desk.send("r", 2)
    wait_for(lambda: desk.x(app) == home, f"it rests, {desk.x(app)}")
    desk.quiet()
    desk.send("S", -300)
    desk.send("a", 2)
    desk.send("S", -300)
    desk.send("e")
    desk.quiet()
    assert desk.x(app) == home
    apps.nothing()
    desk.swipe((-10, 0), lift=False)
    wait_for(lambda: desk.x(app) == home - 10 * PAN, "the next one")
    desk.send("e", 1)
    desk.quiet()
    desk.swipe((7, -3), fingers=4)
    apps.heard("app", "swipe 4 in 1", "swiped 7 -3", "swipe done")


def reveal(desk):
    """The focus brings a column by gliding, not at once, and then rests."""
    a, b, c, d = three(desk)
    with Frames(desk) as clock:
        press(desk.ipc, RIGHT)
        wait_for(lambda: desk.focused() == b, "the next column")
        glide = clock.watch(b)
    assert all(x + 700 > 1280 for ms, x in glide if ms <= 101), f"it is on its way: {glide}"
    assert desk.x(b) + desk.settle()[b]["width"] <= 1280, "it is there"
    assert len(glide) > 6, glide
    follows(glide, move)
    desk.quiet()
    rest = desk.settle()
    # Another key on the way goes on to the last one.
    for _ in range(3):
        press(desk.ipc, RIGHT)
    wait_for(lambda: desk.focused() == d, "the last column")
    desk.quiet()
    now = desk.settle()
    assert now[d]["x"] >= 0 and now[d]["x"] + now[d]["width"] <= 1280 and now != rest
    desk.ipc.focus_window(a)
    desk.quiet()
    assert desk.x(a) == HOME


def reduced(desk):
    """With reduced motion the view jumps; the fingers still move it."""
    a, b, *_ = three(desk)
    with Frames(desk) as clock:
        press(desk.ipc, RIGHT)
        wait_for(lambda: desk.focused() == b, "the next column")
        shown = clock.watch(b)
    row = desk.settle()[b]
    assert row["x"] >= 0 and row["x"] + row["width"] <= 1280
    # There with the first frame. The others are the shell's opacity fade, whose
    # 120 ms reduced motion keeps (`reduced_opacity_ms`).
    assert {x for _, x in shown} == {row["x"]} and shown[-1][0] <= 120 + 1000 / 60, shown
    desk.swipe((25, 0), lift=False)
    x = row["x"]
    wait_for(lambda: desk.x(b) == x + 25 * PAN, "1:1")
    desk.send("e")
    desk.quiet()


def slide(desk):
    """Windows slide to a new place in the strip, each its own way, and rest."""
    a, b, c, d = three(desk)
    ipc, flips = desk.ipc, desk.process.flips
    first = desk.settle()

    def held(act, what):
        """Where the windows are when the display has yet to show the first step."""
        flips.showing.clear()
        act()
        time.sleep(0.1)
        now = {wid: desk.x(wid) for wid in (a, b, c, d)}
        before = desk.queued()
        flips.showing.set()
        after = desk.settle()
        assert desk.queued() - before > 6, f"{what}: {desk.queued() - before} frames"
        if what == "undo":
            time.sleep(1.8)  # its message on the screen fades
        desk.quiet()
        return now, after

    # Two columns change places: one goes right, the other left, none jumps.
    now, after = held(lambda: ipc.action("tiling_action", {"id": a, "action": "swap_right"}), "swap")
    assert after[b]["x"] < after[a]["x"], after
    shift = {wid: after[wid]["x"] - first[wid]["x"] for wid in (a, b)}
    for wid in (a, b):
        assert shift[wid] and abs(now[wid] - first[wid]["x"]) < abs(shift[wid]) / 2, (wid, now, first, after)
    # One undo slides them back.
    now, back = held(lambda: ipc.action("undo", {}), "undo")
    assert back == first and all(abs(now[wid] - after[wid]["x"]) < abs(shift[wid]) / 2 for wid in (a, b)), (now, after, back)

    # A column that is hidden: the others close up without a jump.
    ipc.focus_window(a)
    before = desk.settle()
    now, after = held(lambda: ipc.action("minimize_window", {"id": b}), "minimize")
    assert after[a] == before[a] and after[c]["x"] < before[c]["x"], after
    assert abs(now[c] - before[c]["x"]) < (before[c]["x"] - after[c]["x"]) / 2, (now, before, after)


def edge(desk):
    """A column held near the end of the display scrolls the strip under it."""
    a, b, c, d = three(desk)
    ipc = desk.ipc
    row = desk.settle()[a]

    def drag():
        # The real button and motion: a drag goes on without further events.
        ipc.move_cursor(row["x"] + 300, row["y"] + 200)
        ipc.key(SUPER, True)
        desk.send("b", 0x110, 1)
        desk.send("m", 40, 0)
        desk.send("m", 40, 0)

    drag()
    time.sleep(0.1)
    assert desk.x(a) == HOME, "not in the middle"
    x, _ = desk.pointer()
    desk.send("m", int(1274 - x), 0)
    wait_for(lambda: desk.x(d) + 40 < 1280, f"it scrolls on by itself, {desk.x(d)}", timeout=10)
    # At the end of the strip there is nothing left to ask a frame for.
    time.sleep(0.8)
    before = desk.queued()
    time.sleep(0.5)
    assert desk.queued() - before <= 1, f"{desk.queued() - before} late frames"
    end = {row["id"]: row for row in ipc.get_windows()}
    assert end[d]["x"] >= 0 and end[d]["x"] + end[d]["width"] <= 1280, end
    # Escape: nothing moved, and the view goes back to the window.
    ipc.key(ESCAPE, True)
    ipc.key(ESCAPE, False)
    desk.send("b", 0x110, 0)
    wait_for(lambda: desk.x(a) == HOME, f"back to it, {desk.x(a)}")
    ipc.key(SUPER, False)
    desk.quiet()
    # Dropped there: it is the last column.
    drag()
    x, _ = desk.pointer()
    desk.send("m", int(1274 - x), 0)
    wait_for(lambda: desk.x(d) + 40 < 1280, "it scrolls again", timeout=10)
    time.sleep(0.8)
    desk.send("b", 0x110, 0)
    ipc.key(SUPER, False)
    desk.quiet()
    done = desk.settle()
    assert done[a]["x"] > done[d]["x"] and done[a]["x"] + done[a]["width"] <= 1280, done


def displays(desk):
    """A strip that runs down on a scaled display, beside one that runs across:
    each follows only what is done over it, on its own display's frames."""
    ipc = desk.ipc
    wait_for(lambda: len(ipc.get_outputs()) == 2, "two displays")
    left, right = sorted(ipc.get_outputs(), key=lambda row: row["x"])
    print([(row["name"], row["x"], row["logical_width"], row["logical_height"], row["scale"]) for row in (left, right)])

    def on(output, name):
        ipc.move_cursor(200, 200, output=output["name"])
        return desk.open(name)

    across = [on(left, f"left-{n}") for n in "abc"]
    down = [on(right, f"right-{n}") for n in "abc"]
    ipc.focus_window(across[0])
    desk.quiet()
    ipc.focus_window(down[0])
    desk.quiet()
    rows = desk.settle()
    assert rows[down[1]]["y"] > rows[down[0]]["y"] and rows[down[1]]["x"] == rows[down[0]]["x"], rows
    ipc.move_cursor(300, 200, output=right["name"])
    desk.swipe((-70, -12), (90, -12), lift=False)
    wait_for(lambda: desk.settle()[down[0]]["y"] == rows[down[0]]["y"] - 24 * PAN, "down the strip, by its own axis")
    now = desk.settle()
    assert all(now[wid] == rows[wid] for wid in across), "the other strip rests"
    time.sleep(0.12)
    desk.send("e")
    wait_for(lambda: desk.settle() == rows, "back")
    desk.quiet()
    # Farther, and gliding on the second display's own frames.
    desk.swipe(*[(0, -40)] * 4, rest=0.12)
    wait_for(lambda: desk.focused() == down[1], f"the next one down, {desk.focused()}")
    desk.quiet()
    now = desk.settle()
    assert now[down[1]]["y"] >= right["y"] and now[down[1]]["y"] + now[down[1]]["height"] <= right["y"] + right["logical_height"], now
    assert all(now[wid] == rows[wid] for wid in across)
    ipc.move_cursor(300, 200, output=left["name"])
    desk.swipe((-30, 0), lift=False)
    wait_for(lambda: desk.x(across[0]) == rows[across[0]]["x"] - 30 * PAN, "the first strip")
    assert desk.settle()[down[1]] == now[down[1]]
    time.sleep(0.12)
    desk.send("e")
    desk.quiet()


def run(scenario, extra="", outputs="1", gap=GAP, physical=False):
    with tempfile.TemporaryDirectory(prefix="clint-pad-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", Path(__file__).resolve().parent / "frame_clock.c",
                        "-o", tmp / "frame_clock.so", "-ldl"], check=True)
        (tmp / CLOCK).write_bytes(bytes(8))
        env = {"REDIWM_IPC_AUTOMATION": "1", "REDIWM_TEST_PRELOAD": str(tmp / "frame_clock.so"), "REDIWM_TEST_CLOCK": str(tmp / CLOCK)}
        if physical:
            env["REDIWM_TEST_PHYSICAL"] = "1"
        compositor, log = spawn_compositor(tmp, renderer="pixman", outputs=outputs, config_content=CONFIG.format(gap=gap, extra=extra), env_extra=env)
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Pad(ipc, tmp, compositor)
                scenario(desk)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-1500:])
            raise
        finally:
            compositor.flips.showing.set()
            for client in desk.clients.values() if desk else ():
                client.kill()
                client.wait()
            stop_process(compositor)
            log.close()
    print(f"PASS: strip gestures, {scenario.__name__}", flush=True)


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    two = '''[[outputs]]
name = "NATIVE-1"
[[outputs]]
name = "NATIVE-2"
scale = 1.25
scroll_direction = "vertical"
'''
    cases = [(swipes,), (frames,), (fingers,), (others,), (taken,), (clients,), (typing, "[input]\nstrict_disable_while_typing = true\n", "1", GAP, True), (unplugged,), (reveal,), (slide,), (reduced, '[animations]\nreduced_motion = "on"\n'), (edge,), (displays, two, "2")]
    for case in cases:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            run(*case)
