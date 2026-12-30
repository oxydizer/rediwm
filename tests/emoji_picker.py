#!/usr/bin/env python3
"""Check native emoji selection, clipboard, favorites and real editor paste."""
from wayland_test_socket import wayland_display_name
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

ROOT = Path(__file__).resolve().parents[1]
PANEL = "start_menu"


def wait_for(check, message, timeout=10):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        value = check()
        if value:
            return value
        time.sleep(.03)
    raise AssertionError(message)


def catalog_id(glyph):
    for i, line in enumerate((ROOT / "src/emoji/catalog.tsv").read_text().splitlines(), 1):
        if line.split("\t")[1] == glyph:
            return i
    raise AssertionError(f"missing Unicode catalog entry {glyph}")


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-emoji-") as directory:
        tmp = Path(directory)
        config = "[compositor]\nclipboard_history = false\n[keybinds]\n"
        process, log = spawn_compositor(tmp, scale=scale, config_content=config,
                                        env_extra={"DBUS_SESSION_BUS_ADDRESS": ""})
        editor = None
        try:
            with IPCClient(tmp) as client:
                ui = UIDriver(client)
                client.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wayland_display_name(tmp)
                env = dict(os.environ, WAYLAND_DISPLAY=display, XDG_RUNTIME_DIR=str(tmp),
                           HOME=str(tmp), XDG_DATA_HOME=str(tmp / "data"),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_CONFIG_HOME=str(tmp / "config"),
                           XDG_CACHE_HOME=str(tmp / "cache"), DBUS_SESSION_BUS_ADDRESS="")

                def chord(code, modifier=29):
                    client.key(modifier, True)
                    client.key_down_up(code)
                    client.key(modifier, False)

                def picker():
                    chord(52)  # Ctrl+period, not a toolkit-specific shortcut.
                    client.wait_for("menu_opened", timeout_ms=5000)
                    ui.panel_target(PANEL, "start_menu/search/search_input")

                def close():
                    client.key_down_up(1)
                    client.wait_for("menu_closed", timeout_ms=5000)

                def cells():
                    return [node for node in client.get_widget_tree(PANEL)["widgets"]
                            if node.get("name") == "emoji_cell"]

                def search(value):
                    client.type_text(value)
                    return wait_for(lambda: cells(), f"no emoji for {value}")

                def read_clipboard():
                    return subprocess.check_output(["wl-paste", "-n"], env=env, timeout=5)

                # Check selection with history collection disabled, so the
                # picker is independent of clipboard history.
                picker()
                # Unicode categories form three aligned rows. The personal
                # collections have their own row immediately above the grid.
                category_rows = [
                    ["smileys", "people", "animals"],
                    ["food", "travel", "activities"],
                    ["objects", "symbols", "flags"],
                ]
                category_boxes = [
                    [ui.panel_target(PANEL, f"start_menu/{name}")["global_box"] for name in row]
                    for row in category_rows
                ]
                assert all(len({box["y"] for box in row}) == 1 for row in category_boxes)
                assert all(len({box["x"] for box in row}) == 3 for row in category_boxes)
                assert category_boxes[0][0]["y"] < category_boxes[1][0]["y"] < category_boxes[2][0]["y"]
                recent_box = ui.panel_target(PANEL, "start_menu/recent")["global_box"]
                favorite_box = ui.panel_target(PANEL, "start_menu/favorites")["global_box"]
                assert recent_box["y"] == favorite_box["y"] > category_boxes[2][0]["y"]
                assert recent_box["x"] != favorite_box["x"]
                assert any(node.get("semantic_id") == f"emoji_{catalog_id('😀')}" for node in cells())
                search("grinning face")
                first = next(node for node in cells() if node.get("semantic_id") == f"emoji_{catalog_id('😀')}")
                assert first["selected"], first
                ui.panel_click(PANEL, "start_menu/emoji_favorite")
                ui.panel_click(PANEL, "start_menu/emoji_copy")
                client.wait_for("menu_closed", timeout_ms=5000)
                assert read_clipboard() == "😀".encode()

                picker()
                ui.panel_click(PANEL, "start_menu/favorites")
                assert [node["semantic_id"] for node in cells()] == [f"emoji_{catalog_id('😀')}"]
                chord(52)
                client.wait_for("menu_closed", timeout_ms=5000)

                # A real editor receives the multi-codepoint UTF-8 sequence.
                path = tmp / "emoji.txt"
                path.write_bytes(b"")
                editor = subprocess.Popen([ROOT / "zig-out/bin/rediwm-editor", path], env=env)
                window = wait_for(lambda: next((w for w in client.get_windows()
                    if w["app_id"] == "rediwm-editor"), None), "editor window")
                client.focus_window(window["id"])
                picker()
                search("thumbs up dark skin tone")
                target = f"emoji_{catalog_id('👍🏿')}"
                ui.panel_click(PANEL, target)
                client.wait_for("menu_closed", timeout_ms=5000)
                wait_for(lambda: any(w["title"].startswith("* emoji.txt") for w in client.get_windows()),
                         "emoji did not arrive in editor")
                chord(31)  # Ctrl+S
                wait_for(lambda: path.read_bytes() == "👍🏿".encode(), "wrong UTF-8 save")
                picker()
                ui.panel_click(PANEL, "start_menu/recent")
                assert cells()[0]["semantic_id"] == target
                close()

                print(f"PASS: emoji categories, search, favorites, recent, copy and real editor insertion at {scale}x")
        except Exception:
            print((tmp / "compositor.log").read_text())
            raise
        finally:
            if editor is not None:
                stop_process(editor)
            log.close()
            stop_process(process)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.scale)
