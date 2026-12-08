#!/usr/bin/env python3
"""End-to-end native media-key delivery through a headless compositor and private MPRIS bus.

No production input policy or D-Bus code is replaced. IPC automation creates a
wlroots synthetic keyboard; the native media fallback must use its normal path.
"""
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process
from media_bus_restart import start_bus, stop

# Linux input-event-codes.h (EV_KEY). The US XKB evdev keymap resolves these
# to XF86AudioPlay, XF86AudioPause, XF86AudioStop, Next and Prev.
PLAY_PAUSE = 164
PAUSE = 201
STOP = 166
NEXT = 163
PREVIOUS = 165
SHIFT = 42

BASE = """[compositor]
xwayland = false
desktop_mode = "tiling"
[animations]
enabled = false
"""


class PlayerLog:
    def __init__(self, process):
        self.process = process
        self.pending = b""
        self.ready = False
        self.commands = []
        self.selector = selectors.DefaultSelector()
        self.selector.register(process.stdout, selectors.EVENT_READ)

    def pump(self, timeout):
        for _key, _mask in self.selector.select(timeout):
            data = os.read(self.process.stdout.fileno(), 65536)
            if not data:
                raise RuntimeError(f"fixture exited unexpectedly: {self.process.poll()}")
            self.pending += data
            while b"\n" in self.pending:
                raw, self.pending = self.pending.split(b"\n", 1)
                line = raw.decode("utf-8", errors="replace").strip()
                if line.startswith("MEDIA: command "):
                    parts = line.split(" ", 3)
                    if len(parts) != 4:
                        raise AssertionError(f"malformed fixture command: {line}")
                    index = int(parts[2])
                    if index != len(self.commands) + 1:
                        raise AssertionError(f"missing/duplicate command index: {line}")
                    self.commands.append(parts[3])
                    print(line, flush=True)
                elif line == "MEDIA: ready":
                    self.ready = True
                    print(line, flush=True)
                elif line:
                    print(f"fixture: {line}", flush=True)

    def wait_ready(self):
        deadline = time.monotonic() + 10
        while not self.ready and time.monotonic() < deadline:
            self.pump(min(0.2, max(0, deadline - time.monotonic())))
        if not self.ready:
            raise TimeoutError("native MPRIS fixture did not acquire its bus name")

    def wait_count(self, count, timeout=5):
        deadline = time.monotonic() + timeout
        while len(self.commands) < count and time.monotonic() < deadline:
            self.pump(min(0.1, max(0, deadline - time.monotonic())))
        return len(self.commands) == count

    def expect(self, commands, quiet=0.25):
        self.pump(quiet)
        assert self.commands == commands, f"expected {commands!r}, got {self.commands!r}"

    def close(self):
        self.selector.close()


class Headless:
    def __init__(self, root, binary, address, extra_config=""):
        root.mkdir()
        self.root = root
        env = {key: str(root / key) for key in
               ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME")}
        env.update(DBUS_SESSION_BUS_ADDRESS=address, XDG_STATE_HOME=str(root / "state"))
        self.proc, self.log = spawn_compositor(
            root, binary=binary, config_content=BASE + extra_config,
            env_extra=env)
        self.ipc = None
        try:
            self.ipc = IPCClient(root, timeout=15).__enter__()
            self.ipc.get_version()
            self.ipc.wait_for_frame(timeout_ms=10000)
        except BaseException:
            self.dump()
            self.close()
            raise

    def close(self):
        if self.ipc:
            self.ipc.close()
        stop_process(self.proc)
        self.log.close()

    def dump(self):
        print((self.root / "compositor.log").read_text()[-10000:], flush=True)


def assert_delivery(ipc, log, code, method):
    previous = len(log.commands)
    ipc.key_down_up(code)
    if not log.wait_count(previous + 1):
        raise AssertionError(f"{method} did not reach MPRIS")
    assert log.commands[-1] == method, (method, log.commands)
    log.expect(log.commands.copy(), quiet=0.20)


def seek_points(ipc):
    # The headless fixture has one output at the layout origin. Confirm
    # each candidate through the production hit test, not assumed row offsets.
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        ipc.wait_for_frame(timeout_ms=1000)
        for node in ipc.get_scene_tree()["nodes"]:
            if node["role"] != "volume_popup" or not node["enabled"] or not node.get("box"):
                continue
            box = node["box"]
            x = box["x"] + box["width"] // 2
            for y in range(box["y"] + 4, box["y"] + box["height"], 8):
                hit = ipc.hit_test(x, y)
                if hit["target_type"] != "volume_popup" or hit.get("widget") != "media_seek":
                    continue
                points = []
                for fraction in (0.3, 0.7):
                    px = box["x"] + int(box["width"] * fraction)
                    hit = ipc.hit_test(px, y)
                    assert hit["target_type"] == "volume_popup" and hit.get("widget") == "media_seek", hit
                    points.append((px, y))
                return points
    raise AssertionError("seek slider not found")


def assert_popup_seek(ipc, reader):
    button = 0x110
    ipc.click_widget("taskbar/tray/0")
    first, second = seek_points(ipc)
    expected = reader.commands.copy()
    ipc.move_cursor(*first)
    ipc.pointer_button(button, True)
    ipc.pointer_button(button, True)
    ipc.move_cursor(*second)
    ipc.key_press("Tab")
    ipc.scroll(0, 1)
    reader.expect(expected)
    ipc.pointer_button(button, False)
    assert reader.wait_count(len(expected) + 1), "seek release did not submit"
    expected.append("SetPosition")
    ipc.pointer_button(button, False)
    reader.expect(expected)

    ipc.move_cursor(*first)
    ipc.pointer_button(button, True)
    ipc.key_press("Escape")
    assert ipc.hit_test(*first)["target_type"] != "volume_popup", "Escape did not close popup"
    # A repeated press on the tray before the original release must not
    # reopen the popup or acquire a new gesture.
    ipc.hover_widget("taskbar/tray/0")
    ipc.pointer_button(button, True)
    assert ipc.hit_test(*first)["target_type"] != "volume_popup", "owned press reopened popup"
    ipc.pointer_button(button, False)
    reader.expect(expected)

    ipc.click_widget("taskbar/tray/0")
    first, second = seek_points(ipc)
    ipc.move_cursor(*second)
    ipc.pointer_button(button, True)
    ipc.pointer_button(button, False)
    assert reader.wait_count(len(expected) + 1), "fresh seek did not submit"
    expected.append("SetPosition")
    reader.expect(expected)
    ipc.key_press("Escape")
    print("PASS: popup seek ownership, cancellation and fresh gesture", flush=True)


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: media_keyboard.py /path/to/rediwm /path/to/media-bus-test")
    with tempfile.TemporaryDirectory(prefix="rediwm-media-key-") as directory:
        root = Path(directory)
        address = "unix:path=" + str(root / "bus")
        daemon = start_bus(address)
        fixture = None
        reader = None
        compositor = None
        try:
            env = dict(os.environ, DBUS_SESSION_BUS_ADDRESS=address,
                       REDIWM_TEST_MEDIA_FIXTURE="1")
            fixture = subprocess.Popen([sys.argv[2]], env=env,
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            reader = PlayerLog(fixture)
            reader.wait_ready()

            compositor = Headless(root / "normal", sys.argv[1], address)
            ipc = compositor.ipc
            # The lifecycle is asynchronous. First delivery proves it reached
            # ready; earlier presses cannot be queued while disconnected.
            for _attempt in range(30):
                ipc.key_down_up(PLAY_PAUSE)
                if reader.wait_count(1, timeout=0.25):
                    break
            if not reader.wait_count(1, timeout=0):
                raise AssertionError("compositor did not deliver PlayPause after startup")
            reader.expect(["PlayPause"])
            print("PASS: native media key reaches MPRIS", flush=True)

            ipc.key(PLAY_PAUSE, True)
            assert reader.wait_count(2), "held press did not submit"
            ipc.key(PLAY_PAUSE, True)
            reader.expect(["PlayPause", "PlayPause"])
            ipc.key(PLAY_PAUSE, False)
            reader.expect(["PlayPause", "PlayPause"])
            ipc.key_down_up(PLAY_PAUSE)
            assert reader.wait_count(3), "new gesture did not submit"
            reader.expect(["PlayPause"] * 3)
            print("PASS: press, repeated press, release and new gesture", flush=True)

            for code, method in ((PAUSE, "Pause"), (STOP, "Stop"),
                                 (NEXT, "Next"), (PREVIOUS, "Previous")):
                assert_delivery(ipc, reader, code, method)
            print("PASS: exact Pause, Stop, Next and Previous delivery", flush=True)

            ipc.key(SHIFT, True)
            ipc.key_down_up(PLAY_PAUSE)
            ipc.key(SHIFT, False)
            reader.expect(reader.commands.copy())
            print("PASS: modified media key is not intercepted", flush=True)

            # Holding a media key across a desktop-mode change must not permit
            # repeat delivery or leak the release to a new input owner.
            before = len(reader.commands)
            ipc.key(PLAY_PAUSE, True)
            assert reader.wait_count(before + 1)
            ipc.action("set_desktop_mode", {"mode": "canvas", "persist": False})
            ipc.key(PLAY_PAUSE, True)
            reader.expect(reader.commands.copy())
            ipc.key(PLAY_PAUSE, False)
            reader.expect(reader.commands.copy())
            ipc.key_down_up(PLAY_PAUSE)
            assert reader.wait_count(before + 2)
            reader.expect(reader.commands.copy())
            print("PASS: media ownership across desktop-mode transition", flush=True)

            assert_popup_seek(ipc, reader)

            compositor.close()
            compositor = None

            # Prove readiness before testing precedence. Quit is observable
            # without depending on launcher initialization or panel state.
            compositor = Headless(
                root / "shortcut", sys.argv[1], address,
                '[keybinds]\n"XF86AudioPlay" = "quit"\n'
                '[keybinds.workspace]\n"XF86AudioPlay" = "quit"\n')
            ipc = compositor.ipc
            config = ipc.get_config()
            expected_path = str(root / "shortcut" / "rediwm-config.toml")
            assert config["config_path"] == expected_path, config
            assert config["last_reload_result"] == "ok", config
            before = len(reader.commands)
            for _attempt in range(30):
                ipc.key_down_up(NEXT)
                if reader.wait_count(before + 1, timeout=0.25):
                    break
            assert reader.wait_count(before + 1, timeout=0), "shortcut compositor media client not ready"
            assert reader.commands[-1] == "Next"
            previous = reader.commands.copy()
            reader.expect(previous)
            # The quit shortcut can terminate the compositor before IPC
            # sends a response. EOF is expected only if clean exit follows.
            try:
                ipc.key(PLAY_PAUSE, True)
            except (EOFError, ConnectionResetError, BrokenPipeError):
                pass
            try:
                status = compositor.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                reader.pump(0)
                raise AssertionError(
                    f"configured XF86AudioPlay did not quit; MPRIS commands: {reader.commands!r}")
            assert status == 0, f"shortcut compositor exited with {status}"
            reader.expect(previous)
            print("PASS: configured shortcut executes instead of MPRIS", flush=True)
            print("PASS: headless native keyboard/MPRIS integration", flush=True)
        except BaseException:
            if compositor:
                compositor.dump()
            raise
        finally:
            if compositor:
                compositor.close()
            if reader:
                reader.close()
            stop(fixture)
            stop(daemon)


if __name__ == "__main__":
    main()
