#!/usr/bin/env python3
"""The Cover Flow switcher in Clint, live: real windows, the real GLES renderer
(llvmpipe), keys, clicks and pixels on private simulated KMS. No GPU, no host
session. REDIWM_TEST_CLINT_BINARY must be a build with -Dnative-desktop=gles;
with a Pixman build only the fallback is checked."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

ALT, TAB, ESCAPE = 56, 15, 1
COLORS = {"red": (204, 0, 0), "green": (0, 204, 0), "blue": (0, 0, 204)}
HERE = Path(__file__).resolve().parent


class Desk:
    def __init__(self, tmp, style, renderer, scale="1"):
        self.tmp, self.clients = tmp, {}
        config = f'[ipc]\nautomation = true\n[compositor]\nxwayland = false\nswitcher_style = "{style}"\nswitcher_opacity = 1.0\n[theme]\nswitcher_bg = "#000000"\n'
        faults = tmp / "faults.so"
        env = {"REDIWM_IPC_AUTOMATION": "1"}
        if renderer == "gles2":
            subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Werror", str(HERE / "cover_flow_faults.c"), "-ldl", "-o", str(faults)], check=True)
            env.update(REDIWM_TEST_PRELOAD=str(faults), REDIWM_TEST_FAULTS=str(tmp), LIBGL_ALWAYS_SOFTWARE="1")
        self.process, self.log = spawn_compositor(tmp, renderer=renderer, scale=scale, config_content=config, env_extra=env)
        self.ipc = IPCClient(tmp, timeout=15).__enter__()
        assert self.ipc.get_runtime()["renderer"] == renderer, self.ipc.get_runtime()

    def open(self, name, **extra):
        color = COLORS.get(name, (90, 90, 90))
        env = dict(os.environ, XDG_RUNTIME_DIR=str(self.tmp), WAYLAND_DISPLAY=wayland_display_name(self.tmp),
                   REDIWM_TEST_FILL="FF%02X%02X%02X" % color, REDIWM_TEST_NO_CHILD="1", **extra)
        self.clients[name] = subprocess.Popen([str(self.tmp / "client"), "--app-id", name, "--title", name], env=env, stdout=subprocess.DEVNULL)
        wait_for(lambda: self.focused() == name, f"{name} opened")

    def focused(self):
        row = self.ipc.get_focused_window()
        return row and row["app_id"]

    def key(self, code, pressed):
        try:
            self.ipc.key(code, pressed)
        except IPCError as error:
            # Clint lets go of an injected key itself when the focus moves.
            assert not pressed and str(error) == "KeyNotHeld", error

    def tab(self):
        self.key(TAB, True)
        self.key(TAB, False)

    def picture(self):
        path = self.tmp / "shot.png"
        path.unlink(missing_ok=True)
        self.ipc.screenshot(str(path))
        with Image.open(path) as shot:
            return shot.convert("RGB")

    def still(self):
        """The picture once an animation is over."""
        last = None
        for _ in range(80):
            now = self.picture()
            if last is not None and now.tobytes() == last.tobytes():
                return now
            last = now
            time.sleep(0.06)
        raise AssertionError("never still")

    def point(self, shot, x, y):
        output = self.ipc.get_outputs()[0]
        self.ipc.move_cursor(x * output["logical_width"] // shot.width, y * output["logical_height"] // shot.height)

    def windows(self):
        return {row["app_id"] for row in self.ipc.get_windows()}

    def close(self):
        for client in self.clients.values():
            client.kill()
            client.wait()
        self.ipc.__exit__(None, None, None)
        stop_process(self.process)
        self.log.close()


def at(shot, x, y):
    """The window whose color is there."""
    found = shot.getpixel((x, y))
    return next((name for name, color in COLORS.items() if all(abs(a - b) < 14 for a, b in zip(found, color))), None)


def row_of(shot):
    """The windows along the eye line, left to right, and where each shows."""
    y = round((shot.height - 44 * shot.height // 720) * 0.42)
    seen = {}
    for x in range(0, shot.width, 4):
        name = at(shot, x, y)
        if name:
            seen.setdefault(name, []).append(x)
    return {name: (xs[len(xs) // 2], y) for name, xs in seen.items()}


def live(desk):
    """What shows is what a key or a click takes, also while it changes."""
    for name in ("red", "green", "blue"):
        desk.open(name)
    plain = desk.still()

    # One Tab: the window used before this one faces the viewer.
    desk.key(ALT, True)
    desk.tab()
    shot = desk.still()
    assert at(shot, shot.width // 2, row_of(shot)["green"][1]) == "green" and set(row_of(shot)) == set(COLORS), row_of(shot)
    row = row_of(shot)
    assert row["blue"][0] < row["green"][0] < row["red"][0], row
    # Its reflection below it, and nothing of the plain desktop but dimmed.
    r, g, b = shot.getpixel((round(shot.width * 0.4), round(shot.height * 0.42 + shot.height * 0.42 * 0.46 + 6)))
    assert g > 15 and g > max(r, b), (r, g, b)  # a dimmed window may show through
    assert desk.focused() == "blue", "the focus waits for the release"
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "green", "the release takes it")
    after = desk.still()
    assert row_of(after) != row and after.getpixel((5, 5)) == plain.getpixel((5, 5)), "the row is gone"

    # Every card, by a click where it shows.
    for name in COLORS:
        desk.key(ALT, True)
        desk.tab()
        shot = desk.still()
        x, y = row_of(shot)[name]
        desk.point(shot, x, y)
        desk.still()
        desk.ipc.click()
        wait_for(lambda: desk.focused() == name, f"a click on {name}, not {desk.focused()}")
        desk.key(ALT, False)
        assert desk.focused() == name

    # Escape, and a click beside the row, change nothing.
    kept = desk.focused()
    desk.key(ALT, True)
    desk.tab()
    desk.still()
    desk.key(ESCAPE, True)
    desk.key(ESCAPE, False)
    desk.key(ALT, False)
    assert desk.focused() == kept

    # A minimized window has a card like any other and comes back by it.
    ids = {row["app_id"]: row["id"] for row in desk.ipc.get_windows()}
    desk.ipc.action("minimize_window", {"id": ids["red"]})
    wait_for(lambda: desk.focused() != "red", "red is minimized")
    desk.key(ALT, True)
    desk.tab()
    shot = desk.still()
    x, y = row_of(shot)["red"]
    desk.point(shot, x, y)
    desk.ipc.click()
    wait_for(lambda: desk.focused() == "red", "the minimized window returns")
    desk.key(ALT, False)

    # A window that closes ends the gesture: no card takes another window.
    desk.key(ALT, True)
    desk.tab()
    desk.still()
    kept = desk.focused()
    gone = next(name for name in COLORS if name != kept)
    desk.clients[gone].kill()
    wait_for(lambda: gone not in desk.windows(), "it closed")
    shot = desk.still()
    assert shot.getpixel((5, 5)) == plain.getpixel((5, 5)), "the row is gone"
    desk.key(ALT, False)
    assert desk.focused() == kept


def content(desk):
    """A window that draws while its card shows."""
    live_file = desk.tmp / "live"
    live_file.write_text("FFCC0000 400 260 red\n")
    desk.open("red", REDIWM_TEST_LIVE_FILE=str(live_file))
    desk.open("green")
    desk.key(ALT, True)
    desk.tab()
    shot = desk.still()
    x, y = row_of(shot)["red"]
    live_file.write_text("FF0000CC 400 260 red\n")
    wait_for(lambda: at(desk.picture(), x, y) == "blue", "the card shows what the window drew")
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "red", "and is still that window")


def linear(shot, plain, shown=frozenset(COLORS)):
    """The panel of the linear style with every picture, over a desktop that a row would dim."""
    top = 100, 62
    return at(plain, *top) == "red" == at(shot, *top) and shot.tobytes() != plain.tobytes() and set(row_of(shot)) == shown


def fallback(desk):
    """A row that cannot be drawn, and then a renderer that is lost."""
    for name in ("red", "green", "blue"):
        desk.open(name)
    plain = desk.still()
    # Refused from the start: the linear style, with the renderer kept.
    (desk.tmp / "row").touch()
    desk.key(ALT, True)
    desk.tab()
    first = desk.still()
    assert linear(first, plain)
    (desk.tmp / "row").unlink()
    desk.tab()
    second = desk.still()
    assert linear(second, plain), "it does not change its style midway"
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "red", "two windows back")
    assert desk.ipc.get_runtime()["renderer"] == "gles2"

    # Refused midway: the same selection goes on in the linear style.
    desk.key(ALT, True)
    desk.tab()
    assert not linear(desk.still(), plain)
    (desk.tmp / "row").touch()
    desk.tab()
    assert linear(desk.still(), plain)
    (desk.tmp / "row").unlink()
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "green", "two windows back again")

    # The next gesture has its row again. Then the desktop's own frame fails.
    desk.key(ALT, True)
    desk.tab()
    assert not linear(desk.still(), plain)
    (desk.tmp / "frame").touch()
    desk.tab()
    shot = desk.still()
    assert linear(shot, plain), "the row is gone with its renderer"
    desk.log.flush()
    assert Path(desk.log.name).read_text().count("frame failed, using Pixman") == 1
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "blue", f"the selection was kept, not {desk.focused()}")
    # Pixman has no rows: linear from the start.
    desk.key(ALT, True)
    desk.tab()
    assert linear(desk.still(), plain)
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "green", "the linear style works on")


def sources(desk):
    """A window with an upside-down buffer has no card: all are linear, and it is still there to take."""
    desk.open("red")
    desk.open("green", REDIWM_TEST_BUFFER_TRANSFORM="6")
    desk.open("blue")
    plain = desk.still()
    desk.key(ALT, True)
    desk.tab()
    assert linear(desk.still(), plain, {"red", "blue"}), "the panel, with an icon for that window"
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "green", "the linear panel takes it")
    # The next gesture asks again: without that window there is a row.
    desk.clients["green"].kill()
    wait_for(lambda: "green" not in desk.windows(), "it closed")
    desk.key(ALT, True)
    desk.tab()
    assert set(row_of(desk.still())) == {"red", "blue"}
    desk.key(ALT, False)


def lock(desk):
    """A session lock over an open row: nothing of it stays, before or after."""
    fixture = Path(tempfile.mkdtemp(prefix="flow-lock-"))
    compile_fixture(fixture)
    for name in ("red", "green", "blue"):
        desk.open(name)
    plain = desk.still()
    kept = desk.focused()
    desk.key(ALT, True)
    desk.tab()
    assert set(row_of(desk.still())) == set(COLORS)
    env = dict(os.environ, XDG_RUNTIME_DIR=str(desk.tmp), WAYLAND_DISPLAY=wayland_display_name(desk.tmp))
    client = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        assert client.stdout.readline() == "locked\n"
        client.stdin.write("unlock\n")
        client.stdin.flush()
        assert client.stdout.readline() == "unlocked\n"
    finally:
        client.kill()
        client.wait()
        shutil.rmtree(fixture)
    wait_for(lambda: desk.focused() == kept, "the window from before the lock")
    shot = desk.still()
    assert shot.getpixel((5, 5)) == plain.getpixel((5, 5)) and at(shot, 100, 62) == "red", "no row after the unlock"
    assert set(row_of(shot)) == set(row_of(plain))


def other_style(desk):
    """Linear and circular switchers are as they were."""
    for name in ("red", "green", "blue"):
        desk.open(name)
    plain = desk.still()
    desk.key(ALT, True)
    desk.tab()
    shot = desk.still()
    assert shot.tobytes() != plain.tobytes()
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "green", "the release takes it")


def software(desk):
    """A build without GLES never tries a row."""
    for name in ("red", "green", "blue"):
        desk.open(name)
    plain = desk.still()
    desk.key(ALT, True)
    desk.tab()
    assert linear(desk.still(), plain)
    desk.key(ALT, False)
    wait_for(lambda: desk.focused() == "green", "the release takes it")


def run(scenario, style="cover_flow", renderer="gles2", scale="1"):
    with tempfile.TemporaryDirectory(prefix="clint-flow-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        desk = Desk(tmp, style, renderer, scale)
        try:
            scenario(desk)
        except BaseException:
            if os.environ.get("REDIWM_TEST_SHOTS"):
                desk.picture().save(f"{os.environ['REDIWM_TEST_SHOTS']}/{scenario.__name__}.png")
            desk.log.flush()
            sys.stderr.write(Path(desk.log.name).read_text()[-1500:])
            raise
        finally:
            desk.close()
    print(f"PASS: switcher, {style}, {scenario.__name__}, {renderer}, scale {scale}", flush=True)


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    only = sys.argv[1:]
    cases = [(software, "cover_flow", "pixman", "1")] if os.environ.get("REDIWM_TEST_RENDERER") == "pixman" else [
        (live, "cover_flow", "gles2", "1"), (live, "cover_flow", "gles2", "1.5"), (content, "cover_flow", "gles2", "1"),
        (fallback, "cover_flow", "gles2", "1"),
        (sources, "cover_flow", "gles2", "1"), (lock, "cover_flow", "gles2", "1"), (other_style, "linear", "gles2", "1"), (other_style, "circular", "gles2", "1")]
    for case in cases:
        if not only or case[0].__name__ in only:
            run(*case)
