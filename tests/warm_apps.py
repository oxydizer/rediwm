#!/usr/bin/env python3
"""Exercise bundled apps on a private desktop, never the host session."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import tomllib

import psutil
from desktop_zoom import wait_for
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver
from power_profiles import command, start_fake, stop_fake

BIN = Path(os.environ.get("REDIWM_TEST_BIN_DIR", ROOT / "zig-out/bin")).resolve()
CALC = "rediwm-calculator"
MONITOR = "rediwm-monitor"
CONFIG = """[compositor]
xwayland = false
focus_zoom = "keep"
dock_enabled = true
dock_pinned_apps = ["rediwm-calculator.desktop", "rediwm-monitor.desktop"]
warm_calculator = "always_ready"
warm_system_monitor = "always_ready"
[desktop]
enabled = true
[animations]
enabled = false
"""


def run(tmp, fake):
    data = tmp / "data"
    apps = data / "applications"
    apps.mkdir(parents=True)
    for name in (CALC, MONITOR):
        (apps / (name + ".desktop")).write_text(
            f"[Desktop Entry]\nType=Application\nName={name}\nExec={BIN / name}\nStartupWMClass={name}\n")
    desktop = tmp / "Desktop"
    desktop.mkdir()
    (desktop / (CALC + ".desktop")).symlink_to(apps / (CALC + ".desktop"))
    env = dict(DBUS_SYSTEM_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"], HOME=str(tmp),
               REDIWM_DESKTOP_DIR=str(desktop), XDG_CONFIG_HOME=str(tmp / "config"), XDG_DATA_HOME=str(data),
               LANG="C", LC_ALL="C",
               XDG_CACHE_HOME=str(tmp / "cache"), XDG_DATA_DIRS=str(data), XDG_STATE_HOME=str(tmp / "state"),
               DBUS_SESSION_BUS_ADDRESS=f"unix:path={tmp}/missing-session",
               PULSE_SERVER=f"unix:{tmp}/missing-pulse", REDIWM_APP_SCOPES="0")
    compositor, log = spawn_compositor(tmp, binary=BIN / "rediwm", env_extra=env, config_content=CONFIG)
    try:
        with IPCClient(tmp) as ipc:
            ipc.wait_for("catalog_published", timeout_ms=15000)
            ipc.wait_for("wallpaper_presented", timeout_ms=15000)
            check_launches(ipc, tmp, psutil.Process(compositor.pid))
            check_modes(ipc, tmp, fake, psutil.Process(compositor.pid), apps)
    except Exception:
        print((tmp / "compositor.log").read_text()[-2600:])
        raise
    finally:
        stop_process(compositor)
        log.close()
        assert "panic" not in (tmp / "compositor.log").read_text()


def instances(parent, name):
    found = []
    for child in parent.children():
        try:
            if child.exe() == str(BIN / name):
                found.append(child)
        except psutil.NoSuchProcess:
            pass
    return found


def click_pin(ipc, name):
        box = UIDriver(ipc).find(f"pin_{name}.desktop", panel="dock")["global_box"]
        ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
        ipc.wait_for("window_mapped", app_id=name, timeout_ms=5000)
        current = next(w for w in ipc.get_windows() if w["app_id"] == name)
        ipc.wait_for("window_focused", window_id=current["id"])
        ipc.wait_for("window_geometry_settled", window_id=current["id"])
        return current


def close(ipc, window_id):
    ipc.close_window(window_id)
    ipc.wait_for("window_closed", window_id=window_id)


def settings(ipc, ui):
    ipc.open_control_center()
    ui.wait_settled("control_center")
    return next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")


def check_launches(ipc, tmp, parent):
    ui = UIDriver(ipc)

    def readout(current):
        box = ipc.get_window_debug(current["id"])["client_box"]
        ipc.wait_for_frame()
        # Compare the display alone, excluding hover and decoration changes.
        return ipc.sample_pixels(box["x"] + 18, box["y"] + 38, box["width"] - 36, 55)["pixels"]

    with IPCClient(tmp, timeout=5) as events:
        events.query("event_stream", {"events": [
            "window_opened", "window_closed", "window_changed", "window_urgency_changed",
            "window_focused", "window_moved", "launch_started"]})
        assert "StateSnapshot" in json.loads(events.reader.readline())
        for name in (CALC, MONITOR):
            wait_for(lambda: instances(parent, name), f"{name} preload")
        assert not ipc.get_windows(), ipc.get_windows()
        assert not ipc.get_focused_window()
        assert not (tmp / "state/rediwm/launcher").exists()
        settings_id = settings(ipc, ui)
        assert ui.find("warm_calculator")["selected_index"] == 2
        assert ui.find("warm_system_monitor")["selected_index"] == 2
        wait_for(lambda: sum("MiB PSS" in (w.get("label") or "") for w in ui.widgets()) == 2,
                 "both apps must acknowledge a real content buffer and report PSS")
        close(ipc, settings_id)
        # Settings closing is the barrier after both client acknowledgements.
        # No hidden window, movement, attention, or launch event can precede it.
        while True:
            event = json.loads(events.reader.readline())
            kind, record = next(iter(event.items()))
            assert kind != "LaunchStarted", event
            assert record.get("window", record).get("id") in (None, settings_id), event
            if kind == "WindowClosed":
                break
    for name in (CALC, MONITOR):
        original, = instances(parent, name)
        first = click_pin(ipc, name)
        assert first["pid"] == original.pid, (first, original)
        if name == CALC:
            ipc.move_cursor(640, 350)
            # The surface changes from inactive to focused on reveal.
            # Compare only after focus has repainted the same readout twice.
            blank = readout(first)
            for _ in range(6):
                sample = readout(first)
                if sample == blank and len(set(sample)) > 2:
                    break
                blank = sample
            else:
                raise AssertionError("calculator readout did not settle")
            ipc.type_text("123")
            wait_for(lambda: readout(first) != blank, "calculator did not accept input")
        close(ipc, first["id"])
        time.sleep(.4)
        assert not ipc.get_windows(), ipc.get_windows()
        assert instances(parent, name) == [original], instances(parent, name)
        if name == CALC:
            ipc.open_start_menu()
            ipc.wait_for("menu_opened")
            ipc.type_text(CALC)
            ipc.key_press("Return")
            ipc.wait_for("window_mapped", app_id=CALC)
            second = ipc.get_windows()[0]
            ipc.wait_for("window_geometry_settled", window_id=second["id"])
            ipc.move_cursor(640, 350)
            wait_for(lambda: readout(second) == blank, "old calculation survived Close")
        else:
            ipc.key(29, True)
            ipc.key(56, True)
            ipc.key_down_up(111)  # Ctrl+Alt+Delete
            ipc.key(56, False)
            ipc.key(29, False)
            ipc.wait_for("window_mapped", app_id=MONITOR)
            second = ipc.get_windows()[0]
        assert second["pid"] == first["pid"] and second["id"] != first["id"]
        if name == MONITOR:
            # Some NVML versions leak an eventfd on each library reload.
            # Allow the first active sample to load the driver before comparing.
            counts = []
            for _ in range(4):
                time.sleep(1.1)
                close(ipc, second["id"])
                time.sleep(.4)
                assert not ipc.get_windows() and original.is_running()
                counts.append(original.num_fds())
                second = click_pin(ipc, MONITOR)
                assert second["pid"] == original.pid
            assert counts[-1] <= counts[1] + 1, f"monitor descriptors grew: {counts}"
        ipc.key(29, True)
        ipc.key_down_up(16)  # Ctrl+Q
        ipc.key(29, False)
        ipc.wait_for("window_closed", window_id=second["id"])
        wait_for(lambda: not instances(parent, name), "Quit should exit")
    time.sleep(2)
    assert not instances(parent, CALC) and not instances(parent, MONITOR)
    print("PASS: hidden prelaunch, dock and Start reuse, reset, Quit and PSS")


def check_modes(ipc, tmp, fake, parent, apps):
    ui = UIDriver(ipc)
    config = tmp / "rediwm-config.toml"

    def reload(calculator, monitor):
        config.write_text(CONFIG.replace('warm_calculator = "always_ready"', f'warm_calculator = "{calculator}"')
                          .replace('warm_system_monitor = "always_ready"', f'warm_system_monitor = "{monitor}"'))
        ipc.reload_config()

    reload("never", "never")
    conventional = click_pin(ipc, CALC)
    close(ipc, conventional["id"])
    wait_for(lambda: not instances(parent, CALC), "Never must exit")
    settings_id = settings(ipc, ui)
    ui.click(ui.scroll_into_view("warm_calculator"), panel="control_center")
    ipc.key_press("Down")
    ipc.key_press("Return")
    wait_for(lambda: tomllib.loads(config.read_text())["compositor"]["warm_calculator"] == "automatic",
             "automatic choice did not persist")
    close(ipc, settings_id)
    assert not instances(parent, CALC)
    learning = click_pin(ipc, CALC)
    time.sleep(.15)
    close(ipc, learning["id"])
    wait_for(lambda: not instances(parent, CALC), "one launch should not qualify")
    learned = click_pin(ipc, CALC)
    time.sleep(.15)
    close(ipc, learned["id"])
    assert (tmp / "state/rediwm/warm_usage").exists()
    usage = (tmp / "state/rediwm/warm_usage").read_bytes()
    assert usage and CALC.encode() not in usage
    assert usage[-1] == 4, "two user launches should earn four points"
    time.sleep(.4)
    if instances(parent, CALC):  # Automatic can decline on small or busy machines.
        assert instances(parent, CALC)[0].pid == learned["pid"]
        assert not ipc.get_windows()
    reload("never", "always_ready")
    wait_for(lambda: not instances(parent, CALC) and instances(parent, MONITOR), "mode reload")
    assert (tmp / "state/rediwm/warm_usage").read_bytes() == b""
    settings_id = settings(ipc, ui)
    ui.click(ui.scroll_into_view("release_warm_apps"), panel="control_center")
    wait_for(lambda: not instances(parent, MONITOR), "release hidden monitor")
    close(ipc, settings_id)
    reload("always_ready", "never")
    wait_for(lambda: instances(parent, CALC), "on-demand prelaunch")
    time.sleep(.2)
    preloaded, = instances(parent, CALC)
    ipc.click_at(1200, 60)
    ipc.click_at(1200, 60)
    ipc.wait_for("window_mapped", app_id=CALC)
    current = ipc.get_windows()[0]
    assert current["pid"] == preloaded.pid
    ipc.wait_for("window_focused", window_id=current["id"])
    reload("never", "never")
    assert ipc.get_focused_window()["id"] == current["id"]
    close(ipc, current["id"])
    wait_for(lambda: not instances(parent, CALC), "Never must stop retaining a used app")
    print("PASS: Settings persistence, automatic learning, release, Never and active reload")

    reload("always_ready", "never")
    wait_for(lambda: instances(parent, CALC), "preload before crash")
    crashed, = instances(parent, CALC)
    crashed.terminate()  # Only this fixture's own child, with psutil identity check.
    wait_for(lambda: not instances(parent, CALC), "preload did not exit")
    time.sleep(2)
    assert not instances(parent, CALC) and not ipc.get_windows()
    restarted = click_pin(ipc, CALC)
    assert restarted["pid"] != crashed.pid
    reload("never", "never")
    close(ipc, restarted["id"])
    wait_for(lambda: not instances(parent, CALC), "calculator still running")
    print("PASS: trusted desktop launch and recovery after hidden app exit")

    # Power saver releases only hidden apps, even if the visible app is minimized.
    reload("always_ready", "always_ready")
    wait_for(lambda: instances(parent, CALC) and instances(parent, MONITOR), "second preload")
    active = click_pin(ipc, CALC)
    ipc.minimize(active["id"])
    command(fake, "external", "power-saver")
    wait_for(lambda: not instances(parent, MONITOR), "power saver did not release hidden monitor")
    assert instances(parent, CALC)[0].pid == active["pid"]
    assert ipc.get_windows()[0]["is_minimized"]
    command(fake, "external", "balanced")
    wait_for(lambda: instances(parent, MONITOR), "power saver recovery")
    reload("never", "never")
    close(ipc, active["id"])
    wait_for(lambda: not instances(parent, MONITOR) and not instances(parent, CALC), "release after saving Never")
    print("PASS: memory policy preserves a user's minimized window in power saver")

    # A custom launcher must never run at login, even under a supported ID.
    marker = tmp / "unexpected"
    (apps / (CALC + ".desktop")).write_text(
        f"[Desktop Entry]\nType=Application\nName=Custom\nExec=touch {marker}\n")
    time.sleep(.5)
    reload("always_ready", "never")
    time.sleep(2)
    assert not marker.exists() and not instances(parent, CALC)
    print("PASS: launcher override excluded")


if __name__ == "__main__":
    os.umask(0o077)
    if "--private" not in sys.argv:
        raise SystemExit(subprocess.call(["dbus-run-session", "--", sys.executable, "-B", __file__, "--private"]))
    fake = start_fake()
    try:
        with tempfile.TemporaryDirectory(prefix="rediwm-warm-apps-") as directory:
            run(Path(directory), fake)
    finally:
        stop_fake(fake)
