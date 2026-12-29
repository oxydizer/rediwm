#!/usr/bin/env python3
"""Saved layouts hold no window titles. Older files that do still load, their
titles match no window and reach no new file, and one migration removes them."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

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


def older(first, second):
    """One app's two windows, 30:70, titled as an older version saved them."""
    box = {"x": 9, "y": 9, "width": 300, "height": 200}
    rows = [{"app_id": "same-app", "title": f"{SENTINEL} {title}", "workspace": 1, "order": order, "geometry": box} for title, order in ((first, 5), (second, 6))]
    return json.dumps({"version": 3, "workspaces": [{"id": 1, "visible": True, "nodes": [{"ratio": 0.3}, {"id": 5}, {"id": 6}]}], "windows": rows})


def main():
    with tempfile.TemporaryDirectory(prefix="layout-titles-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        automatic, old, new = tmp / "state/rediwm/workspace-layout.json", tmp / "layouts/old.toml", tmp / "layouts/new.toml"
        for path in (automatic, old):
            path.parent.mkdir(parents=True)
        # Its titles name the windows the other way round from their order.
        automatic.write_text(older("Two", "One"))
        old.write_text(older("Two", "One"))
        # Already migrated: loading alone must not rewrite the named one.
        automatic.with_name("layout_titles_removed").touch()
        before = old.read_bytes(), old.stat().st_mtime_ns
        process, log = spawn_compositor(tmp, config_content=CONFIG)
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
                wait_for(lambda: 0.28 < widths() < 0.32, "at login the first window did not take the first place")

                ipc.action("tiling_action", {"id": first, "action": "swap_right"})
                wait_for(lambda: widths() > 0.6, "swap")
                chord(67)
                wait_for(new.exists, "named save")
                # Twice, for the same result each time.
                shares = []
                for _ in range(2):
                    chord(68)
                    time.sleep(1.2)
                    shares.append(round(widths(), 2))
                assert shares[0] == shares[1], shares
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


def migration(mode):
    with tempfile.TemporaryDirectory(prefix="layout-titles-") as directory:
        tmp = Path(directory)
        automatic, layouts = tmp / "state/rediwm/workspace-layout.json", tmp / "layouts"
        marker = automatic.with_name("layout_titles_removed")
        named, linked, elsewhere = layouts / "home.toml", layouts / "linked.toml", tmp / "dotfiles.toml"
        clean, flat, damaged = layouts / "clean.toml", layouts / "flat.toml", layouts / "damaged.toml"
        for path in (automatic, named):
            path.parent.mkdir(parents=True)
        # A field from some other version stays too.
        titled = json.dumps(json.loads(older("One", "Two")) | {"unknown": [1, 2.5]})
        wanted = json.loads(titled)
        for row in wanted["windows"]:
            row["title"] = ""
        for path in (automatic, named, elsewhere):
            path.write_text(titled)
        linked.symlink_to(elsewhere)
        clean.write_text(json.dumps(wanted))
        flat.write_text('[[window]]\napp_id = "web"\nx = 1\ny = 2\n')
        damaged.write_text(titled[:-20])
        os.mkfifo(layouts / "pipe.toml")

        def look(paths):
            return {path: (path.read_bytes(), path.stat().st_mtime_ns) for path in paths}

        def session(ready):
            process, log = spawn_compositor(tmp, config_content=f'[compositor]\ndesktop_mode = "{mode}"\n')
            try:
                with IPCClient(tmp, timeout=15) as ipc:
                    wait_for(ready, "the migration did not finish")
                    assert ipc.get_windows() == []
                    time.sleep(0.3)
            finally:
                stop_process(process)
                log.close()

        others = look((clean, flat, damaged))
        session(lambda: marker.exists() and SENTINEL not in automatic.read_text())
        # Leaving a tiled session saves the automatic layout once more.
        for path in (named, elsewhere) + ((automatic,) if mode == "canvas" else ()):
            assert json.loads(path.read_text()) == wanted, path
        assert linked.is_symlink() and look(others) == others
        # Once only: a titled layout put there later is the user's own doing.
        named.write_text(titled)
        after = look((named, elsewhere, marker))
        session(lambda: True)
        assert look(after) == after, "it ran again"
    print(f"PASS: one migration removes older titles, {mode} desktop")


if __name__ == "__main__":
    main()
    migration("canvas")
    migration("tiling")
