#!/usr/bin/env python3
"""Saved layouts hold no window titles. Older files that do still load, and
their titles neither match windows nor reach a new file."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from xwayland_support import wayland_display_name

SENTINEL = "Sentinel-4b1d"
CONFIG = """[compositor]
desktop_mode = "tiling"
[keybinds.workspace]
"Super+F9" = "save_layout new"
"Super+F10" = "restore_layout old"
"""


def older(first, second, ratio):
    """One app's two windows, titled as an older version saved them."""
    box = {"x": 9, "y": 9, "width": 300, "height": 200}
    rows = [{"app_id": "same-app", "title": f"{SENTINEL} {title}", "workspace": 1, "order": order, "geometry": box} for title, order in ((first, 5), (second, 6))]
    return json.dumps({"version": 3, "workspaces": [{"id": 1, "visible": True, "nodes": [{"ratio": ratio}, {"id": 5}, {"id": 6}]}], "windows": rows})


def main():
    with tempfile.TemporaryDirectory(prefix="layout-titles-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        automatic, old, new = tmp / "state/rediwm/workspace-layout.json", tmp / "layouts/old.toml", tmp / "layouts/new.toml"
        for path in (automatic, old):
            path.parent.mkdir(parents=True)
        # Its titles name the windows the other way round from their order.
        automatic.write_text(older("Two", "One", 0.30))
        # A distinct ratio makes a no-op restore fail, not merely look repeatable.
        old.write_text(older("Two", "One", 0.42))
        before = old.read_bytes(), old.stat().st_mtime_ns
        process, log = spawn_compositor(tmp, config_content=CONFIG,
            env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "XDG_DATA_HOME": str(tmp / "data"), "REDIWM_FILES_DEVICES": "0"})
        clients = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                def chord(code):
                    for key, pressed in ((125, True), (code, True), (code, False), (125, False)):
                        ipc.key(key, pressed)

                def widths():
                    rows = {row["title"]: row["width"] for row in ipc.get_windows()}
                    return len(rows) == 2 and rows[f"{SENTINEL} One"] / (rows[f"{SENTINEL} One"] + rows[f"{SENTINEL} Two"])

                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                for name in ("One", "Two"):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", "same-app", "--title", f"{SENTINEL} {name}"], env=env))
                    ipc.wait_for("window_mapped", title=f"{SENTINEL} {name}")
                first = next(row["id"] for row in ipc.get_windows() if row["title"].endswith("One"))
                second = next(row["id"] for row in ipc.get_windows() if row["title"].endswith("Two"))
                wait_for(lambda: 0.28 < widths() < 0.32, "at login the first window did not take the first place")

                ipc.action("tiling_action", {"id": first, "action": "swap_right"})
                wait_for(lambda: widths() > 0.6, "swap")
                chord(67)
                wait_for(new.exists, "named save")
                # Named restore traverses the stack back to front. Focus Two
                # before each restore to put One first in that traversal.
                # The reversed legacy titles must not override saved order.
                def restore_old():
                    ipc.focus_window(second)
                    wait_for(lambda: (ipc.get_focused_window() or {}).get("id") == second, "Two focus before restore")
                    chord(68)
                    wait_for(lambda: 0.40 < widths() < 0.44, "named restore did not put One in the 42% slot")

                # Require actual geometry changes each time, not equal samples.
                restore_old()
                ipc.action("tiling_action", {"id": first, "action": "swap_right"})
                wait_for(lambda: 0.56 < widths() < 0.60, "second swap did not disturb the restored layout")
                restore_old()
                wait_for(lambda: SENTINEL not in automatic.read_text(), "automatic save without titles", timeout=20)
            for path in (new, automatic):
                rows = json.loads(path.read_text())["windows"]
                assert [row["app_id"] for row in rows] == ["same-app"] * 2 and not any(row.get("title") for row in rows), rows
                assert SENTINEL not in path.read_text()
            assert (old.read_bytes(), old.stat().st_mtime_ns) == before, "loading rewrote an older file"
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()
    print("PASS: no titles in new layouts, older ones load by app and order and stay as they are")


if __name__ == "__main__":
    main()
