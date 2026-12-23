#!/usr/bin/env python3
"""Verify the capture tray matches real interactive publication, not IPC saves."""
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


def run(scale):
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
        (apps / "rediwm-capture-fixture.desktop").write_text(
            '[Desktop Entry]\nType=Application\nName=Capture folder fixture\n'
            f'Exec={helper} %F\nCategories=FileManager;\n')
        process, log = spawn_compositor(
            tmp, scale=str(scale),
            config_content='[compositor]\ndefault_file_manager = "rediwm-capture-fixture.desktop"\n',
            renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
            env_extra={"HOME": str(tmp), "XDG_CONFIG_HOME": str(config),
                       "XDG_DATA_HOME": str(tmp / "data"), "WLR_RENDERER_ALLOW_SOFTWARE": "1"})
        try:
            with IPCClient(socket_path=tmp, timeout=15) as ipc:
                ui = UIDriver(ipc)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ipc.wait_for_frame()

                def tray_present():
                    return any(w.get("path") == "taskbar/capture_folders" and w.get("visible")
                               for w in ui.widgets("taskbar"))

                assert not tray_present(), "capture folders shown before a saved capture"
                ipc.screenshot(path=str(tmp / "explicit.png"))
                ipc.wait_for_frame()
                assert (tmp / "explicit.png").is_file()
                assert not tray_present(), "an explicit IPC capture polluted the tray"

                ipc.key_press("Print")
                shots = tmp / "Snap pics" / "Screenshots"
                wait_for(lambda: list(shots.glob("*.png")), "Print did not publish a screenshot")
                wait_for(tray_present, "capture folder tray did not appear")
                ui.panel_click("taskbar", "taskbar/capture_folders")
                ipc.wait_for_frame()
                paths = {w.get("path") for w in ui.widgets("capture_folders")}
                assert "capture_folders/screenshots" in paths, paths
                assert "capture_folders/recordings" not in paths, paths
                ui.panel_click("capture_folders", "capture_folders/screenshots")
                wait_for(marker.exists, "preferred file manager was not launched")
                assert marker.read_text().splitlines() == [str(shots)], marker.read_text()
                assert process.poll() is None
                print(f"PASS: capture folders tray opened actual XDG screenshot folder at {scale}x")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-6000:])
            raise
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run(1)
    run(1.5)
