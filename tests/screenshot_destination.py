#!/usr/bin/env python3
"""Exercise remembered screenshot destination preference in a private session."""

import base64
from io import BytesIO
import os
from pathlib import Path
import subprocess
import tempfile
import tomllib

from PIL import Image
from ipc_client import IPCClient, spawn_compositor, stop_process
from screenshot_tool import wait_for, screenshot_shortcut
from ui_driver import UIDriver


SETTING = "screenshot_save_to_disk"


def session(runtime, home, config, expected, toggle):
    runtime.mkdir(mode=0o700)
    process, log = spawn_compositor(
        runtime, config_content=config, env_extra={
            "HOME": str(home),
            "XDG_CONFIG_HOME": str(home / ".config"),
            "XDG_CACHE_HOME": str(home / ".cache"),
            "XDG_DATA_HOME": str(home / ".local/share"),
            "WLR_RENDERER_ALLOW_SOFTWARE": "1",
        },
    )
    try:
        with IPCClient(runtime, timeout=15) as ipc:
            ipc.wait_for("wallpaper_presented", timeout_ms=10000)
            ipc.wait_for_frame()
            ui = UIDriver(ipc)
            config_path = runtime / "rediwm-config.toml"

            ipc.open_control_center()
            ui.wait_settled("control_center")
            ui.click(ui.find("Desktop", panel="control_center"), panel="control_center")
            wait_for(lambda: ipc.get_shell_state()["control_center"]["category"] == "desktop",
                     "Desktop settings did not open")
            widget = ui.scroll_into_view(SETTING)
            assert widget["on"] is expected, widget
            if toggle:
                ui.click(widget, panel="control_center")
                expected = not expected
                wait_for(lambda: tomllib.loads(config_path.read_text())["compositor"].get(SETTING) is expected,
                         "Screenshot destination preference was not saved")
                wait_for(lambda: ui.find(SETTING, panel="control_center")["on"] is expected,
                         "Screenshot destination preference did not update")
            window = next(w for w in ipc.get_windows() if w.get("app_id") == "rediwm-settings")
            ipc.close_window(window["id"])
            ui.wait_absent("control_center")
            ipc.wait_for_frame()

            # The picker shows the same persisted preference and can change it.
            screenshot_shortcut(ipc)
            ipc.wait_for_frame()
            save = ui.panel_target("capture_picker", "save_to_disk")
            assert save["selected"] is expected and save["role"] == "button"
            assert save["box"]["y"] == ui.panel_target("capture_picker", "cancel")["box"]["y"], "Save toggle grew a second row"

            def picker_tip():
                return next((w["label"] for w in ui.widgets("capture_picker")
                             if w.get("semantic_id") == "capture_picker_tooltip" and w.get("visible")), None)

            ui.panel_hover("capture_picker", "save_to_disk")
            assert picker_tip() is None, "tooltip appeared without its delay"
            wait_for(lambda: picker_tip() == ("Save screenshots to disk: On" if expected else "Save screenshots to disk: Off"),
                     "Save toggle tooltip missing")
            ui.panel_hover("capture_picker", "cancel")
            assert picker_tip() is None, "old tooltip survived a target change"
            wait_for(lambda: picker_tip() == "Cancel", "Cancel tooltip missing")
            if expected:
                for wanted in (False, True):
                    ui.panel_click("capture_picker", "save_to_disk")
                    wait_for(lambda: tomllib.loads(config_path.read_text())["compositor"].get(SETTING) is wanted,
                             "Picker preference was not saved")
                    wait_for(lambda: any(w.get("path") == "capture_picker/save_to_disk" and
                                         w.get("selected") is wanted and not w.get("is_disabled")
                                         for w in ui.widgets("capture_picker")),
                             "Picker preference did not settle")
            ui.panel_click("capture_picker", "cancel")
            ipc.wait_for_frame()

            shots = home / "Pictures" / "Screenshots"
            display = next(p.name for p in runtime.glob("wayland-*") if not p.name.endswith(".lock"))
            env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=str(runtime), WAYLAND_DISPLAY=display)

            def clipboard(expected_size):
                try:
                    result = subprocess.run(
                        ["wl-paste", "--no-newline", "--type", "image/png"],
                        capture_output=True, env=env, timeout=3,
                    )
                    if result.returncode != 0:
                        return None
                    with Image.open(BytesIO(result.stdout)) as image:
                        if image.format != "PNG" or image.size != expected_size:
                            return None
                        image.load()
                    return result.stdout
                except (subprocess.TimeoutExpired, OSError, ValueError):
                    return None

            output = ipc.get_outputs()[0]
            ipc.move_cursor(150, 150, output=output["name"])
            ipc.key_press("Print")
            # Determine the physical output size from an explicit IPC capture.
            # It must still succeed when interactive disk saving is disabled.
            explicit_path = runtime / "explicit.png"
            ipc.screenshot(path=str(explicit_path), output=output["name"])
            with Image.open(explicit_path) as image:
                full_size = image.size
            full = wait_for(lambda: clipboard(full_size), "Print did not copy its PNG")
            if expected:
                wait_for(lambda: list(shots.glob("*.png")), "Print did not save to disk")
                assert any(p.read_bytes() == full for p in shots.glob("*.png"))
            else:
                assert not shots.exists(), "Clipboard-only Print created a capture destination"
                screenshot_shortcut(ipc)
                ipc.wait_for_frame()
                ui.panel_target("capture_picker", "cancel")
                ipc.move_cursor(100, 100, output=output["name"])
                ipc.pointer_button(272, True)
                ipc.move_cursor(240, 180, output=output["name"])
                ipc.pointer_button(272, False)
                selected = wait_for(lambda: clipboard((140, 80)), "Selection did not replace the clipboard PNG")
                assert not shots.exists(), "Clipboard-only selection created a capture destination"
                # No-path IPC screenshots still return base64 rather than copying.
                # Use a bounded device-pixel crop so any wallpaper fits the IPC reply limit.
                data = ipc.screenshot(
                    output=output["name"],
                    crop={"x": 0, "y": 0, "width": 32, "height": 32},
                    crop_space="device",
                )["data"]
                with Image.open(BytesIO(base64.b64decode(data))) as image:
                    assert image.format == "PNG" and image.size == (32, 32)
                    image.load()
                assert clipboard((140, 80)) == selected, "Explicit IPC capture changed the clipboard"
                assert not shots.exists()
            return config_path.read_text()
    except Exception:
        log.flush()
        print((runtime / "compositor.log").read_text()[-6000:])
        raise
    finally:
        stop_process(process)
        log.close()


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-screenshot-destination-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        # Default On -> remembered Off -> restart preserving Off -> back On.
        config = "[compositor]\nxwayland = false\n"
        saved = session(tmp / "one", home, config, True, True)
        assert tomllib.loads(saved)["compositor"][SETTING] is False
        saved = session(tmp / "two", home, saved, False, False)
        saved = session(tmp / "three", home, saved, False, True)
        assert tomllib.loads(saved)["compositor"][SETTING] is True
        print("PASS: screenshot destination defaults on, remembers off across restart, and restores disk publication.")


if __name__ == "__main__":
    run()
