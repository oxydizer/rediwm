#!/usr/bin/env python3
"""Exercise the native Clock window and closed-window alerts on a private bus."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from media_bus_restart import start_bus, stop
from xwayland_support import wait_for, wayland_display_name

CONFIG = """[compositor]
xwayland = false
desktop_mode = "classic"
taskbar_auto_hide = true
[desktop]
enabled = false
[animations]
enabled = false
[region]
clock_24h = true
timezone = "UTC"
"""
CITIES = [
    ("San Francisco", "san-francisco"),
    ("New York", "America/New_York"),
    ("London", "Europe/London"),
    ("Berlin", "Europe/Berlin"),
    ("Singapore", "Asia/Singapore"),
    ("Sydney", "Australia/Sydney"),
]
CLOCK = os.environ.get("REDIWM_TEST_CLOCK", str(ROOT / "zig-out/bin/rediwm-clock"))


def ctrl(ipc, key):
    left_ctrl = 29
    ipc.key(left_ctrl, True)
    try:
        ipc.key_press(key)
    finally:
        ipc.key(left_ctrl, False)


def press(ipc, *keys):
    for key in keys:
        ipc.key_press(key)


def capture(ipc, window, tmp, name=None):
    ipc.wait_for_frame()
    path = tmp / "clock.png"
    path.unlink(missing_ok=True)
    ipc.screenshot(str(path), window_id=window)
    with Image.open(path) as file:
        shot = file.convert("RGB")
    if name and (directory := os.environ.get("REDIWM_CLOCK_SHOTS")):
        Path(directory).mkdir(parents=True, exist_ok=True)
        shot.save(Path(directory) / f"{name}.png")
    return shot


def resize(ipc, window, width, height):
    ipc.action("set_window_size", {"id": window, "width": width, "height": height})
    # A geometry wait can initially see the old client buffer while the
    # Wayland configure is in flight. Wait for its ack before taking pixels.
    def resized():
        box = ipc.get_window_debug(window)["client_box"]
        return box if (box["width"], box["height"]) == (width, height) else None

    box = wait_for(resized, "Clock did not accept resize")
    ipc.wait_for("window_geometry_settled", window_id=window)
    return box


@contextmanager
def launch(ipc, tmp, env, log):
    app = subprocess.Popen([CLOCK], env=env, stdout=log, stderr=log)
    try:
        ipc.wait_for("window_mapped", app_id="rediwm-clock")
        window = next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-clock")
        ipc.focus_window(window)
        ipc.wait_for("window_focused", window_id=window)
        ipc.wait_for("window_geometry_settled", window_id=window)
        ipc.action("move_window_to", {"id": window, "x": 209, "y": 1})
        resize(ipc, window, 860, 670)
        ipc.move_cursor(0, 0)
        yield window
        ipc.close_window(window)
        ipc.wait_for("window_closed", window_id=window)
        assert app.wait(timeout=5) == 0
    finally:
        if app.poll() is None:
            stop_process(app)


def check_world(ipc, tmp, window):
    path = tmp / "state/rediwm/clock/places.json"

    def saved(ids):
        def read():
            if not path.exists():
                return None
            return [entry["id"] for entry in json.loads(path.read_text())["places"]]
        wait_for(lambda: read() == ids, lambda: f"Expected {ids}, saved {read()}", timeout=5)

    def add(query):
        ctrl(ipc, "f")
        ipc.type_text(query)
        ipc.key_press("Return")

    first = CITIES[0][1]
    add("San Francisco")
    saved(["local", first])
    # A selected place focuses its overflow button. Move up, then select an
    # existing place again to check that a duplicate targets the original row.
    press(ipc, "Return", "Return")
    saved([first, "local"])
    add("Local time")
    press(ipc, "Return", "Down", "Down", "Return")
    saved([first])
    ctrl(ipc, "z")
    saved([first, "local"])
    press(ipc, "Return", "Down", "Down", "Return")
    saved([first])
    expected = [first]
    for query, identifier in CITIES[1:]:
        add(query)
        expected.append(identifier)
        saved(expected)
    assert path.stat().st_mode & 0o077 == 0
    assert json.loads(path.read_text())["places"][0]["zone"] == "America/Los_Angeles"

    ctrl(ipc, "4")
    ctrl(ipc, "1")
    capture(ipc, window, tmp, "edited")
    box = resize(ipc, window, 470, 450)
    ipc.move_cursor(box["x"] + 250, box["y"] + 240)
    ipc.scroll(0, -600)
    top = capture(ipc, window, tmp, "narrow")
    ipc.scroll(0, 600)

    def moved():
        bottom = capture(ipc, window, tmp)
        # Exclude the header, pointer hover and scrollbar feedback.
        area = (top.width // 4, top.height // 2, top.width * 3 // 4, top.height - 10)
        diff = ImageChops.difference(top.crop(area), bottom.crop(area))
        return diff.getextrema()[0][1] > 90

    wait_for(moved, "narrow list did not scroll")
    resize(ipc, window, 860, 670)
    ipc.move_cursor(0, 0)


def check_stopwatch(ipc, tmp, window):
    ctrl(ipc, "4")

    def lap_visible():
        # Sample the first split, clear of the buttons and empty-list prompt.
        shot = capture(ipc, window, tmp)
        region = (shot.width // 2, shot.height * 54 // 100, shot.width * 9 // 10, shot.height * 65 // 100)
        return shot.crop(region).convert("L").getextrema()[1] > 150

    wait_for(lambda: not lap_visible(), "stopwatch did not open")
    ipc.key_press("space")
    ipc.wait_for_frame()
    ipc.key_press("l")
    wait_for(lap_visible, "lap missing")
    # Closing a running stopwatch must require confirmation.
    ipc.close_window(window)
    ipc.wait_for_frame()
    press(ipc, "Escape", "space")
    capture(ipc, window, tmp, "stopwatch")
    ipc.key_press("r")
    wait_for(lambda: not lap_visible(), "reset did not clear laps")


def check_alarm(ipc, tmp, window):
    ctrl(ipc, "2")
    ctrl(ipc, "n")
    capture(ipc, window, tmp, "editor")
    press(ipc, "Tab", "Tab")
    ipc.type_text("Wake up")
    ipc.key_press("Return")
    state = tmp / "state/rediwm/clock"
    path = wait_for(lambda: next(state.glob("nested-*.json"), None), "alarm not persisted")
    alarm, = json.loads(path.read_text())["alarms"]
    assert alarm["enabled"] and alarm["next_s"] > 0 and alarm["text"] == "Wake up", alarm
    assert not (state / "alarms.json").exists()
    capture(ipc, window, tmp, "alarms")


def start_timer(ipc, tmp, window):
    ctrl(ipc, "3")
    # Tab through Stopwatch and the chime switch, then set 00:00:03.
    press(ipc, "Tab", "Tab", "Tab", "Home", "Tab", "Home", "Tab", "Up", "Up", "Up")
    capture(ipc, window, tmp, "timer")
    press(ipc, "Tab", "Return")
    path = wait_for(lambda: next(tmp.glob("*.sock.timer"), None), "timer not persisted")
    timer = json.loads(path.read_text())
    assert timer["duration_s"] == 3 and timer["mode"] == "running", timer
    return path


def check_background(ipc, path, service, tmp, env, log):
    def notification():
        return next((item for item in ipc.get_notifications()["toasts"]
                     if item["app_name"] == "Clock" and item["summary"] == "Timer finished"), None)

    def mode():
        return json.loads(path.read_text())["mode"]

    first = wait_for(notification, "timer did not fire with the window closed")
    assert mode() == "done"
    ipc.invoke_notification_action(first["id"], "restart")
    wait_for(lambda: mode() == "running", "notification did not restart timer")
    second = wait_for(lambda: mode() == "done" and notification(), "restarted timer did not fire")
    # Lose the owner with no window to supervise it. Leave the stale socket
    # in place and wait past the persisted deadline before reopening Clock.
    ipc.invoke_notification_action(second["id"], "restart")
    wait_for(lambda: mode() == "running", "second restart failed")
    service.kill()
    service.wait(timeout=5)
    deadline = json.loads(path.read_text())["deadline_ms"] / 1000
    boot_clock = time.CLOCK_BOOTTIME if hasattr(time, "CLOCK_BOOTTIME") else time.CLOCK_UPTIME
    remaining = deadline - time.clock_gettime(boot_clock)
    assert remaining > 0, "helper did not die before the deadline"
    time.sleep(remaining + 0.3)
    assert mode() == "running"
    assert len([item for item in ipc.get_notifications()["history"]
                if item["app_name"] == "Clock"]) == 2
    with launch(ipc, tmp, env, log):
        recovered = wait_for(lambda: mode() == "done" and notification(),
                             "reopening Clock did not deliver the overdue timer")
    assert recovered["id"] != second["id"]
    ipc.invoke_notification_action(recovered["id"], "dismiss")
    wait_for(lambda: mode() == "idle", "notification did not dismiss timer")
    history = [item for item in ipc.get_notifications()["history"] if item["app_name"] == "Clock"]
    assert len(history) == 3, history


def run(tmp, scale, log):
    address = f"unix:path={tmp}/bus"
    theme = tmp / "theme.toml"
    theme.write_text("[theme]\n")
    # Index the installed scalable icons without scanning host applications.
    index = tmp / "data/icons/hicolor/index.theme"
    index.parent.mkdir(parents=True)
    index.write_text("[Icon Theme]\nDirectories=scalable/apps\n[scalable/apps]\n"
                     "MinSize=1\nSize=128\nMaxSize=256\nType=Scalable\n")
    env = dict(HOME=str(tmp), XDG_CONFIG_HOME=str(tmp / "config"),
               XDG_CACHE_HOME=str(tmp / "cache"), XDG_STATE_HOME=str(tmp / "state"),
               XDG_DATA_HOME=str(tmp / "data"), XDG_RUNTIME_DIR=str(tmp),
               XDG_DATA_DIRS=str(ROOT / "zig-out/share"), REDIWM_NESTED="1",
               REDIWM_CONFIG=str(tmp / "rediwm-config.toml"), REDIWM_FORCE_DBUS="1",
               REDIWM_THEME=str(theme), WLR_RENDERER_ALLOW_SOFTWARE="1", GIO_USE_VFS="local",
               TZ="UTC", LANG="C", LC_ALL="C",
               DBUS_SESSION_BUS_ADDRESS=address,
               DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus")
    bus = start_bus(address)
    service = compositor = compositor_log = None
    try:
        compositor, compositor_log = spawn_compositor(
            tmp, scale=scale, env_extra=env, config_content=CONFIG,
            binary=os.environ.get("REDIWM_TEST_BINARY"))
        with IPCClient(tmp, timeout=20) as ipc:
            app_env = dict(os.environ, **env, WAYLAND_DISPLAY=wayland_display_name(tmp))
            for key in ("WAYLAND_SOCKET", "DISPLAY", "REDIWM_SOCKET", "XDG_ACTIVATION_TOKEN"):
                app_env.pop(key, None)

            def start_service(flag):
                return subprocess.Popen([CLOCK, flag], env=app_env, stdout=log, stderr=log)

            service = start_service("--service")
            wait_for(lambda: any(tmp.glob("clock-*.sock")), "no Clock service socket")
            with launch(ipc, tmp, app_env, log) as window:
                check_world(ipc, tmp, window)
                check_stopwatch(ipc, tmp, window)
                check_alarm(ipc, tmp, window)
                timer = start_timer(ipc, tmp, window)

            # Simulate loss of the owner. The replacement must honour the same
            # deadline, send one notification and handle actions with no UI.
            assert service.poll() is None
            stop_process(service)
            service = start_service("--restore-alarms")
            check_background(ipc, timer, service, tmp, app_env, log)
            with launch(ipc, tmp, app_env, log) as window:
                capture(ipc, window, tmp, "world")
                ipc.action("theme.apply", {"id": "rediwm-light"})

                def light():
                    shot = capture(ipc, window, tmp)
                    bright = sum(shot.convert("L").histogram()[180:])
                    return bright > shot.width * shot.height / 2

                wait_for(light, "light theme was not applied")
                capture(ipc, window, tmp, "light")
                # The first saved place still owns the first row after restart.
                box = ipc.get_window_debug(window)["client_box"]
                ipc.click_at(box["x"] + box["width"] - 48, box["y"] + 139)
                press(ipc, "Down", "Down", "Return")
                places = tmp / "state/rediwm/clock/places.json"
                wait_for(lambda: [entry["id"] for entry in json.loads(places.read_text())["places"]]
                         == [identifier for _, identifier in CITIES[1:]], "restored row menu")
        stop_process(compositor)
        wait_for(lambda: not timer.exists(), "timer outlived the session")
        print(f"Clock at {scale}× passed world clocks, scaling, stopwatch, alarms and background timer")
    finally:
        if compositor is not None and compositor.poll() is None:
            stop_process(compositor)
        if compositor_log is not None:
            compositor_log.close()
        if service is not None and service.poll() is None:
            stop_process(service)
        stop(bus)


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="rediwm-clock-") as directory:
        root = Path(directory)
        path = root / "clock.log"
        with path.open("w") as output:
            try:
                run(root, os.environ.get("REDIWM_TEST_SCALE", "1"), output)
                errors = path.read_text()
                assert "panic" not in errors and "error(gpa)" not in errors
            except Exception:
                print(path.read_text()[-4000:])
                raise
