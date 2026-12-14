#!/usr/bin/env python3
"""Background prelaunch in a private compositor with disposable Wayland clients."""
import json
import os
from pathlib import Path
import tempfile
import time
import tomllib

import psutil

from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from launch_placeholder import build_test_client
from ui_driver import UIDriver
from warm_apps import BIN, click_pin, close, settings
from warm_applications import environment


def config(ids):
    return f"""[compositor]
xwayland = false
dock_enabled = true
dock_pinned_apps = ["firefox.desktop", "sample.desktop"]
warm_prelaunch_apps = {json.dumps(ids)}
focus_zoom = "keep"
[animations]
enabled = false
[desktop]
enabled = false
"""


def launcher(apps, name, command):
    (apps / f"{name}.desktop").write_text(
        f"[Desktop Entry]\nType=Application\nName={name.capitalize()}\n"
        f"Exec={command} %U\nStartupWMClass={name}\n")


def run(home, case):
    runtime = home / case.__name__
    runtime.mkdir(mode=0o700)
    initial = [] if case == picker else ["sample.desktop"]
    env = environment(home, runtime)
    env.update(LC_ALL="C", LANG="C")
    proc, log = spawn_compositor(runtime, binary=BIN / "rediwm", config_content=config(initial), env_extra=env)
    try:
        with IPCClient(runtime) as ipc:
            ipc.wait_for("catalog_published")
            ipc.wait_for("wallpaper_presented")
            parent = psutil.Process(proc.pid)

            def instances(name):
                matches = []
                for child in parent.children():
                    try:
                        if child.exe() == str(home / "placeholder_client") and name in child.cmdline():
                            matches.append(child)
                    except psutil.NoSuchProcess:
                        continue
                return matches

            case(ipc, runtime, instances)
    finally:
        stop_process(proc)
        log.close()
        output = (runtime / "compositor.log").read_text()
        assert "panic" not in output and "error(gpa)" not in output, output[-2500:]


def picker(ipc, runtime, instances):
    ui = UIDriver(ipc)
    settings_id = settings(ipc, ui)
    path = runtime / "rediwm-config.toml"

    def values():
        return tomllib.loads(path.read_text())["compositor"]["warm_prelaunch_apps"]

    def choose(name, *keys):
        ui.click(ui.scroll_into_view(name), panel="control_center")
        for key in keys:
            ipc.key_press(key)
        ipc.key_press("Return")
        ui.wait_settled("control_center")

    firefox = "warm_prelaunch_firefox.desktop"
    assert ui.find(firefox)["selected_index"] == 0
    assert not values() and not instances("firefox") and not instances("sample")
    choose(firefox, "Down", "Down")
    wait_for(lambda: values() == ["firefox.desktop"], "save Firefox mode")
    choose("warm_add_app", "Down")
    wait_for(lambda: set(values()) == {"firefox.desktop", "sample.desktop"}, "save second app")
    wait_for(lambda: sum("Prelaunched" in (w.get("label") or "") for w in ui.widgets()) == 2,
             "both independent clients must finish prelaunch", timeout=22)
    assert ipc.get_focused_window()["id"] == settings_id
    assert len(ipc.get_windows()) == 1
    assert "CLIENT_COMMITTED" in (runtime / "compositor.log").read_text()
    close(ipc, settings_id)
    assert not ipc.get_windows()
    originals = {}
    for name in ("sample", "firefox"):
        child, = instances(name)
        originals[name] = child
        win = click_pin(ipc, name)
        assert win["pid"] == child.pid and len(ipc.get_windows()) == 1
        close(ipc, win["id"])
        wait_for(lambda: not instances(name), f"{name} Close must exit")
    settings_id = settings(ipc, ui)
    wait_for(lambda: sum("Prelaunched" in (w.get("label") or "") for w in ui.widgets()) == 2,
             "both apps must prepare fresh windows after exit", timeout=22)
    assert ipc.get_focused_window()["id"] == settings_id and len(ipc.get_windows()) == 1
    close(ipc, settings_id)
    replacement, = instances("firefox")
    assert replacement != originals["firefox"]
    assert instances("sample")[0] != originals["sample"]
    reopened = click_pin(ipc, "firefox")
    assert reopened["pid"] == replacement.pid
    close(ipc, reopened["id"])
    wait_for(lambda: not instances("firefox"), "replacement must exit")
    settings_id = settings(ipc, ui)
    choose("warm_prelaunch_sample.desktop", "Up", "Up")
    wait_for(lambda: values() == ["firefox.desktop"], "Never removes selected entry")
    choose(firefox, "Up", "Up")
    wait_for(lambda: not values(), "Never removes Firefox")
    close(ipc, settings_id)
    wait_for(lambda: not instances("sample"), "Never must release the replacement")
    time.sleep(2)
    assert not instances("firefox") and not instances("sample")
    print("PASS: Firefox and catalogue selection, two hidden clients, focus, PSS, reuse and real close")


def same_id(ipc, runtime, instances):
    original, = wait_for(lambda: instances("sample"), "prelaunch with matching ID")
    wait_for(lambda: "CLIENT_COMMITTED" in (runtime / "compositor.log").read_text(), "hidden buffer")
    assert not ipc.get_windows()
    # The same launcher via explicit IPC is an independent start. Even an
    # identical process name and app ID must not hide this other window.
    ipc.launch("sample.desktop")
    ipc.wait_for("window_mapped", app_id="sample")
    visible, = ipc.get_windows()
    assert visible["pid"] != original.pid
    close(ipc, visible["id"])
    wait_for(lambda: instances("sample") == [original], "other instance did not exit")
    assert not ipc.get_windows()
    win = click_pin(ipc, "sample")
    assert win["pid"] == original.pid
    close(ipc, win["id"])
    wait_for(lambda: not instances("sample"), "close must exit")
    print("PASS: an unrelated window with the same app ID was not intercepted")


def release(ipc, runtime, instances):
    child, = wait_for(lambda: instances("sample"), "prelaunch to release")
    ui = UIDriver(ipc)
    settings_id = settings(ipc, ui)
    wait_for(lambda: any("Prelaunched" in (w.get("label") or "") for w in ui.widgets()), "prelaunch status")
    ui.click(ui.scroll_into_view("release_warm_apps"), panel="control_center")
    wait_for(lambda: not child.is_running(), "release should send a normal close")
    assert "CLIENT_CLOSE" in (runtime / "compositor.log").read_text()
    assert "CLIENT_SIGTERM" not in (runtime / "compositor.log").read_text()
    assert ipc.get_focused_window()["id"] == settings_id
    close(ipc, settings_id)
    time.sleep(2)
    assert not instances("sample")
    print("PASS: release uses the client close handler without stealing focus")


def early_click(ipc, runtime, instances):
    original, = wait_for(lambda: instances("sample"), "start slow app")
    assert not ipc.get_windows()
    window = click_pin(ipc, "sample")
    assert window["pid"] == original.pid
    assert instances("sample") == [original]
    close(ipc, window["id"])
    wait_for(lambda: not instances("sample"), "slow app quit")
    immediate = click_pin(ipc, "sample")
    assert immediate["pid"] != original.pid
    close(ipc, immediate["id"])
    wait_for(lambda: not instances("sample"), "immediate relaunch quit")
    wait_for(lambda: instances("sample"), "prepare again after immediate relaunch")
    assert not ipc.get_windows()
    print("PASS: startup clicks join the existing process and quick relaunches rearm")


def cancelled(ipc, runtime, instances):
    wait_for(lambda: instances("sample"), "start slow app")
    (runtime / "rediwm-config.toml").write_text(config([]))
    ipc.reload_config()
    wait_for(lambda: not instances("sample"), "cancelled prelaunch did not close")
    assert not ipc.get_windows()
    assert "CLIENT_CLOSE" in (runtime / "compositor.log").read_text()
    print("PASS: cancelling before map sends normal close")


def main():
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="rediwm-prelaunch-") as directory:
        home = Path(directory)
        client = build_test_client(home)
        apps = home / "data/applications"
        apps.mkdir(parents=True)
        launcher(apps, "firefox", f"{client} --app-id firefox")
        launcher(apps, "sample", f"{client} --app-id sample")
        run(home, picker)
        run(home, same_id)
        run(home, release)
        launcher(apps, "sample", f"{client} --app-id sample --sleep-ms 1200")
        run(home, early_click)
        run(home, cancelled)


if __name__ == "__main__":
    main()
