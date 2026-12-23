#!/usr/bin/env python3
"""Qualify compact, dismissible completion controls and exact file reveal."""
import json
import os
from pathlib import Path
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def wait_for(check, message):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(.05)
    raise AssertionError(message)


def run(scale, builtin):
    with tempfile.TemporaryDirectory(prefix="rediwm-capture-folders-") as directory:
        tmp = Path(directory)
        config = tmp / "config"
        config.mkdir()
        (config / "user-dirs.dirs").write_text('XDG_PICTURES_DIR="$HOME/Snap pics"\n')
        apps = tmp / "data" / "applications"
        apps.mkdir(parents=True)
        marker = tmp / "opened"
        helper = tmp / "open-fixture"
        helper.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" > "{marker}"\n')
        helper.chmod(0o755)
        desktop_id = "rediwm-files.desktop" if builtin else "rediwm-capture-fixture.desktop"
        (apps / desktop_id).write_text(
            '[Desktop Entry]\nType=Application\nName=Capture folder fixture\n'
            f'Exec={helper} %F\nCategories=FileManager;\n')
        process, log = spawn_compositor(
            tmp, scale=str(scale),
            config_content=f'[compositor]\ndefault_file_manager = "{desktop_id}"\n',
            renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
            env_extra={"HOME": str(tmp), "XDG_CONFIG_HOME": str(config),
                       "XDG_DATA_HOME": str(tmp / "data"), "WLR_RENDERER_ALLOW_SOFTWARE": "1"})
        try:
            with IPCClient(socket_path=tmp, timeout=15) as ipc:
                ui = UIDriver(ipc)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ipc.wait_for_frame()

                def controls_present():
                    paths = {w.get("semantic_id") for w in ui.widgets("taskbar") if w.get("visible")}
                    return {"capture_folder", "capture_dismiss"}.issubset(paths)

                assert not controls_present(), "completion controls shown before publication"
                ipc.screenshot(path=str(tmp / "explicit.png"))
                ipc.wait_for_frame()
                assert (tmp / "explicit.png").is_file()
                assert not controls_present(), "explicit IPC capture created completion controls"

                shots = tmp / "Snap pics" / "Screenshots"
                ipc.key_press("Print")
                first = wait_for(lambda: next(shots.glob("*.png"), None), "Print did not publish")
                wait_for(controls_present, "completion controls did not appear")
                ipc.key_press("Print")
                latest = wait_for(lambda: next((p for p in shots.glob("*.png") if p != first), None),
                                  "second Print did not publish")
                wait_for(lambda: str(latest) in json.dumps(ipc.get_notifications()),
                         "second capture publication was not acknowledged")
                ipc.wait_for_frame()
                assert not marker.exists(), "publication launched the file manager automatically"

                def tip():
                    return next((w["label"] for w in ui.widgets("taskbar")
                                 if w.get("semantic_id") == "capture_tooltip" and w.get("visible")), None)

                ui.panel_hover("taskbar", "capture_folder")
                assert tip() is None, "folder tooltip appeared immediately"
                wait_for(lambda: tip() == "Open screenshots folder", "folder tooltip missing")
                ui.panel_hover("taskbar", "capture_dismiss")
                assert tip() is None, "old tooltip survived target change"
                wait_for(lambda: tip() == "Close", "dismiss tooltip missing")
                ui.panel_click("taskbar", "capture_folder")
                wait_for(marker.exists, "preferred file manager was not launched")
                assert marker.read_text().splitlines() == [str(latest if builtin else shots)], marker.read_text()
                ui.panel_click("taskbar", "capture_dismiss")
                wait_for(lambda: not controls_present(), "completion controls did not dismiss")
                assert tip() is None, "dismiss left a tooltip"
                assert first.exists() and latest.exists(), "dismiss removed published files"
                ipc.key_press("Print")
                wait_for(lambda: len(list(shots.glob("*.png"))) == 3, "third Print did not publish")
                wait_for(controls_present, "new publication did not restore completion controls")
                assert process.poll() is None
                print(f"PASS: latest capture reveal, dismiss and restoration at {scale}x (builtin={builtin})")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-6000:])
            raise
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run(1, True)
    run(1.5, False)
