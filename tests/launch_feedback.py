#!/usr/bin/env python3
"""Launch feedback: the bundled phinger theme loads, and a starting app turns
the default arrow into the animated progress cursor until its window maps or
its process fails."""
from pathlib import Path
import shlex
import tempfile
import time
import tomllib

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def add_application_shortcut(ipc, config):
    ui = UIDriver(ipc)
    ipc.action("open_control_center")
    settings = wait_for(lambda: next((w["id"] for w in ipc.get_windows()
                                      if w["app_id"] == "rediwm-settings"), None), "Settings did not open")
    ipc.wait_for("window_geometry_settled", window_id=settings)

    def click(name):
        ui.wait_settled("control_center")
        matches = [w for w in ui.widgets() if w["name"] == name and w["visible"]]
        assert len(matches) == 1, (name, [w["path"] for w in matches])
        ui.panel_click("control_center", matches[0]["path"])

    click("shortcuts")
    click("shortcut_search")
    ipc.type_text("target.desktop")
    click("shortcut_application")
    picker = ui.find("shortcut_application", panel="control_center")
    assert picker["open"] and picker["options"] == ["Target (target.desktop)"], picker
    ipc.key_press("Return")
    ipc.key_press("F11")
    click("save")

    def saved():
        return tomllib.loads(config.read_text()).get("keybinds", {}).get("F11") == "toggle_app target.desktop"

    wait_for(saved, "Settings did not save the application shortcut")
    wait_for(lambda: any(w["name"] == "shortcut" and w["label"] == "F11" for w in ui.widgets()),
             "saved shortcut missing from Settings")
    ipc.close_window(settings)
    wait_for(lambda: all(w["id"] != settings for w in ipc.get_windows()), "Settings did not close")


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-launch-feedback-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        apps = tmp / "data/applications"
        apps.mkdir(parents=True)
        client = shlex.quote(str(tmp / "client"))
        # The window's app id differs from the entry: only the pid chain
        # (sh execs the client) can match it.
        (apps / "slow-window.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Slow Window\n"
            f"Exec=sh -c \"sleep 1.5; exec {client} --app-id unrelated.app\"\n")
        (apps / "broken.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Broken\nExec=sh -c \"sleep 0.5; exit 3\"\n")
        (apps / "windowless.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Windowless\nExec=sleep 30\n")
        starts = tmp / "starts"
        (apps / "target.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Target\nStartupWMClass=example.target\n"
            f'Exec=sh -c "echo start >> {shlex.quote(str(starts))}; sleep 0.3; exec {client} --app-id example.target"\n')
        proc, log = spawn_compositor(
            tmp,
            config_content='[input]\ncursor_theme = "phinger-cursors-dark"\n[compositor]\nxwayland = false\n',
            env_extra={"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty"),
                       "XDG_CACHE_HOME": str(tmp / "cache"), "XCURSOR_THEME": "",
                       "XCURSOR_PATH": str(tmp / "no-icons")})
        try:
            with IPCClient(tmp) as ipc:
                ipc.wait_for("catalog_published", timeout_ms=10000)

                def state():
                    s = ipc.get_input_state()
                    return s["cursor_source"], s["cursor_name"]

                def launch(name):
                    ipc.action('launch_app', {"desktop_id": name + ".desktop"})

                # Over empty desktop with the pointer still at its start.
                assert state() == ("default", "default"), ipc.get_input_state()

                launch("slow-window")
                assert state() == ("default", "progress"), ipc.get_input_state()
                wait_for(lambda: any(w["app_id"] == "unrelated.app" for w in ipc.get_windows()), "window did not map")
                wait_for(lambda: state()[1] == "default", "progress cursor outlived the window")
                # Park the pointer away from the new window before the next checks.
                ipc.move_cursor(2, 2)

                add_application_shortcut(ipc, tmp / "rediwm-config.toml")
                # A second press during startup must not launch another process.
                previous = ipc.get_focused_window()["id"]
                ipc.key_press("F11")
                ipc.key_press("F11")
                wait_for(lambda: (ipc.get_focused_window() or {}).get("app_id") == "example.target",
                         "toggle_app did not start and focus the target")
                target = ipc.get_focused_window()["id"]

                def toggle_to(expected):
                    ipc.key_press("F11")
                    wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == expected,
                             f"toggle_app did not return focus to window {expected}")

                toggle_to(previous)
                toggle_to(target)
                ipc.minimize(target)
                ipc.focus_window(previous)
                toggle_to(target)
                toggle_to(previous)
                assert starts.read_text().splitlines() == ["start"]
                print("PASS: toggle_app launch, pending launch, return, raise and restore")

                launch("broken")
                assert state()[1] == "progress", ipc.get_input_state()
                wait_for(lambda: state()[1] == "default", "failed launch kept the progress cursor", timeout=5)

                launch("windowless")
                time.sleep(1.5)
                assert state()[1] == "progress", ipc.get_input_state()

                # A reload swaps the theme without losing the busy cursor.
                (tmp / "rediwm-config.toml").write_text(
                    '[input]\ncursor_theme = "phinger-cursors-light"\n[compositor]\nxwayland = false\n')
                ipc.reload_config()
                wait_for(lambda: "Loaded cursor theme 'phinger-cursors-light'" in (tmp / "compositor.log").read_text(),
                         "reload did not load the light theme")
                assert state()[1] == "progress", ipc.get_input_state()
            stop_process(proc)
            assert proc.returncode == 0, (tmp / "compositor.log").read_text()
            text = (tmp / "compositor.log").read_text()
            # Found through the XCURSOR_PATH entry the compositor adds.
            assert "Loaded cursor theme 'phinger-cursors-dark'" in text, text
        finally:
            if proc.poll() is None:
                stop_process(proc)
            log.close()
    print("PASS: bundled cursor theme, progress cursor until window, failure and pending launches, theme reload")


if __name__ == "__main__":
    run()
