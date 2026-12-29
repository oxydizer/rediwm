#!/usr/bin/env python3
"""Saved layouts hold no window titles, and lose those an older version wrote."""
import json
from pathlib import Path
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ipc_client import IPCClient, spawn_compositor, stop_process

SECRET = "Private page"


def layout(titles):
    box = {"x": 1, "y": 2, "width": 300, "height": 200}
    return json.dumps({"version": 3, "kept": "as it was", "workspaces": [{"id": 1, "nodes": [{"ratio": 0.3}, {"id": 5}, {"id": 6}]}],
                       "windows": [{"app_id": "web", "title": title, "workspace": 1, "order": 5 + index, "geometry": box} for index, title in enumerate(titles)]})


def run(mode):
    with tempfile.TemporaryDirectory(prefix="layout-titles-") as directory:
        tmp = Path(directory)
        automatic = tmp / "state/rediwm/workspace-layout.json"
        named, linked, elsewhere = tmp / "layouts/home.toml", tmp / "layouts/linked.toml", tmp / "dotfiles.toml"
        clean, older, damaged = tmp / "layouts/clean.toml", tmp / "layouts/older.toml", tmp / "layouts/damaged.toml"
        for path in (automatic, named):
            path.parent.mkdir(parents=True)
        for path in (automatic, named, elsewhere):
            path.write_text(layout([SECRET, "Other"]))
        linked.symlink_to(elsewhere)
        clean.write_text(layout(["", ""]))
        older.write_text('[[window]]\napp_id = "web"\nx = 1\ny = 2\n')
        damaged.write_text(layout([SECRET, "Other"])[:-20])
        untouched = {path: (path.read_bytes(), path.stat().st_mtime_ns) for path in (clean, older, damaged)}
        process, log = spawn_compositor(tmp, config_content=f'[compositor]\ndesktop_mode = "{mode}"\n')
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                deadline = time.monotonic() + 10
                while any(SECRET in path.read_text() for path in (automatic, named, elsewhere)):
                    assert time.monotonic() < deadline, "titles were left"
                    time.sleep(0.05)
                assert ipc.get_windows() == []
        finally:
            stop_process(process)
            log.close()
        for path in (automatic, named, elsewhere):
            if path != automatic or mode == "canvas":
                assert json.loads(path.read_text()) == json.loads(layout(["", ""])), path
        assert linked.is_symlink()
        assert untouched == {path: (path.read_bytes(), path.stat().st_mtime_ns) for path in untouched}
    print(f"PASS: older layouts lose their titles, {mode} desktop")


if __name__ == "__main__":
    run("canvas")
    run("tiling")
