#!/usr/bin/env python3
"""Exercise the shared folder-size preference from Settings and the Files menu."""
from wayland_test_socket import wayland_display_name
import os
import sys
from pathlib import Path
import subprocess
import tempfile
import tomllib

from files_browser import wait_for
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver

SETTING = "files_auto_folder_sizes"


def run(default_only=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-files-folder-sizes-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        for folder in ("first", "second"):
            (home / folder).mkdir()

        isolated = dict(HOME=str(home), XDG_CONFIG_HOME=str(tmp / "config"),
                        XDG_CACHE_HOME=str(tmp / "cache"), XDG_DATA_HOME=str(tmp / "data"),
                        XDG_STATE_HOME=str(tmp / "state"), REDIWM_FILES_DEVICES="0",
                        REDIWM_FILES_THUMBNAILS="0", DBUS_SESSION_BUS_ADDRESS="")
        config = tmp / "rediwm-config.toml"
        compositor, log = spawn_compositor(
            tmp, scale=os.environ.get("REDIWM_TEST_SCALE", "1"), env_extra=isolated,
            config_content='[compositor]\nxwayland = false\nfocus_zoom = "keep"\n'
                           '[desktop]\nenabled = false\n[animations]\nenabled = false\n',
        )
        clients = []
        try:
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)
                display = wayland_display_name(tmp)
                env = dict(os.environ, **isolated, XDG_RUNTIME_DIR=str(tmp),
                           WAYLAND_DISPLAY=display, REDIWM_CONFIG=str(config))

                def launch(folder):
                    clients.append(subprocess.Popen(
                        [ROOT / "zig-out/bin/rediwm-files", home / folder], env=env,
                    ))
                    return wait_for(
                        lambda: next((w["id"] for w in ipc.get_windows()
                                      if w["title"] == f"{folder} — RediWM Files"), None),
                        f"{folder} window",
                    )

                first = launch("first")
                second = launch("second")
                assert clients[1].wait(timeout=5) == 0, "second window was not handed over"

                def persisted(expected):
                    wait_for(lambda: tomllib.loads(config.read_text())["compositor"].get(SETTING)
                             is expected, f"saved {SETTING}={expected}")

                ipc.open_control_center()
                ui.wait_settled("control_center")
                settings = next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")

                def settings_state(expected):
                    ipc.focus_window(settings)
                    widget = ui.scroll_into_view(SETTING)
                    wait_for(lambda: ui.find(SETTING, panel="control_center")["on"] is expected,
                             f"Settings shows {SETTING}={expected}")
                    return widget

                def toggle_files(window):
                    ipc.focus_window(window)
                    ipc.wait_for("window_geometry_settled", window_id=window)
                    # The leading titlebar button opens the client-side app
                    # menu; the compositor's widget tree names it, so the
                    # click is chrome identity, never a titlebar offset.
                    widgets = ipc.get_widget_tree(f"window/{window}")["widgets"]
                    leading = next(w for w in widgets if w["name"] == "tab_leading")
                    box = leading["global_box"]
                    ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                    # The menu is Files' own: its rows carry action ids in
                    # the window's snapshot, so the toggle is chosen by
                    # identity, never by a row offset.
                    ui.wait_client(window, lambda s: (s.get("menu") or {}).get("kind") == "app",
                                   what="the app menu to open")
                    ui.client_click(window, {"menu": "auto_sizes"})
                    ui.wait_client(window, lambda s: s.get("menu") is None,
                                   what="the app menu to close")

                on = settings_state(True)
                assert SETTING not in tomllib.loads(config.read_text())["compositor"]
                ui.click(on, panel="control_center")
                persisted(False)
                off = settings_state(False)
                if default_only:
                    print("PASS: automatic folder sizes default on and an explicit Off is saved.")
                    return

                ui.click(off, panel="control_center")
                persisted(True)

                # Files follows Settings and Settings follows the menu in place.
                toggle_files(first)
                persisted(False)
                settings_state(False)
                toggle_files(first)
                persisted(True)
                settings_state(True)

                # The second window was already open when the setting changed.
                toggle_files(second)
                persisted(False)
                settings_state(False)
                print("PASS: automatic folder sizes default on and sync between Settings and both Files menus.")
        except Exception:
            print((tmp / "compositor.log").read_text()[-4000:])
            raise
        finally:
            for client in reversed(clients):
                if client.poll() is None:
                    stop_process(client)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run(default_only="--default-only" in sys.argv[1:])
