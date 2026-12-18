#!/usr/bin/env python3
"""Exercise Settings reflow, independent navigation, disclosure and numeric entry."""

from pathlib import Path
import tempfile
import tomllib

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-settings-layout-") as directory:
        tmp = Path(directory)
        config = "[compositor]\nxwayland = false\n[animations]\nenabled = false\n[night_light]\nenabled = false\n"
        theme_file = tmp / "theme.toml"
        theme_file.write_text("[theme]\n")
        process, log = spawn_compositor(tmp, scale=scale, config_content=config,
                                        env_extra={"REDIWM_THEME": str(theme_file)})
        try:
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)
                ipc.action("open_appearance")
                ui.wait_settled("control_center")
                window = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
                window_id = window["id"]

                def resize(width, height=520):
                    ipc.action("set_window_size", {"id": window_id, "width": width, "height": height})
                    ipc.action("move_window_to", {"id": window_id, "x": 0, "y": 0})
                    ipc.wait_for("window_geometry_settled", window_id=window_id)
                    ui.wait_settled("control_center")

                def box(label):
                    return ui.find(label, panel="control_center", role="text")["box"]

                def search(query):
                    ipc.key(29, True)
                    ipc.key_press("f")
                    ipc.key(29, False)
                    ipc.type_text(query)
                    ui.wait_settled("control_center")

                if scale == "1":
                    resize(1280)
                    themes, wallpaper, windows = (box(label) for label in ("Themes & colors", "Wallpaper", "Windows"))
                    assert wallpaper["y"] == themes["y"], (themes, wallpaper)
                    assert wallpaper["x"] > themes["x"]
                    assert windows["x"] == themes["x"] and windows["width"] > wallpaper["width"]

                    # The card breakpoint can change while a control is active.
                    ui.click("theme", panel="control_center")
                    assert ui.find("theme", role="select")["open"]
                    resize(1050)
                    themes, wallpaper = (box(label) for label in ("Themes & colors", "Wallpaper"))
                    assert wallpaper["x"] == themes["x"] and wallpaper["y"] > themes["y"]
                    assert ui.find("theme", role="select")["open"]
                    ipc.key_press("Escape")

                resize(420, 350)
                # Scrolling to the last nav item does not scroll the current page.
                viewport = ui.find("settings_content")
                keys = ui.scroll_into_view("keys")
                assert keys["path"] == "control_center/settings_sidebar/nav/keys"
                assert keys["visible"]
                assert ui.find("nav")["scroll_offset"] > 0
                assert ui.find("settings_content")["scroll_offset"] == viewport["scroll_offset"]

                assert not any(w["name"] == "chrome_opacity" for w in ui.widgets())
                search("Titlebar opacity")
                opacity = ui.find("chrome_opacity")
                assert opacity["visible"] and not opacity["clipped"], opacity
                assert ui.find("window_chrome")["role"] == "button"
                search("Projected surface opacity")
                projection = ui.find("projection_surface_opacity")
                assert projection["role"] == "slider" and projection["visible"] and not projection["clipped"], projection
                ipc.key_press("Escape")
                ui.wait_settled("control_center")

                numeric = ui.scroll_into_view("chrome_height_value")
                ui.click(numeric)
                ipc.key(29, True)
                ipc.key_press("a")
                ipc.key(29, False)
                ipc.type_text("52")
                ipc.key_press("Return")
                ui.wait_settled("control_center")
                assert ui.find("chrome_height", role="slider")["value"] == 52
                assert tomllib.loads(theme_file.read_text())["theme"]["chrome_height"] == 52
                ui.click(ui.scroll_into_view("chrome_height"), fraction=0.35)
                height = ui.find("chrome_height", role="slider")["value"]
                ipc.key_press("Right")
                ui.wait_settled("control_center")
                assert ui.find("chrome_height", role="slider")["value"] == height + 1

                ui.click("control_center/settings_sidebar/nav/displays", panel="control_center")
                ui.wait_settled("control_center")
                assert not any(w["name"] == "allow_tearing" for w in ui.widgets())
                search("Allow tearing in games")
                tearing = ui.find("allow_tearing")
                assert tearing["visible"] and not tearing["clipped"], tearing
                assert tearing["on"] is False
                assert ui.find("night_light_temperature")["is_disabled"]
                ipc.key_press("Escape")
                ui.wait_settled("control_center")
                ui.click(ui.scroll_into_view("night_light"))
                ui.wait_settled("control_center")
                assert not ui.find("night_light_temperature")["is_disabled"]

                search("Clipboard history")
                history = ui.find("clipboard_history", panel="control_center", role="toggle")
                assert history["visible"] and not history["on"], history
                assert any(widget["visible"] and "sensitive data" in (widget.get("label") or "")
                           and "one-time pastes" in widget["label"] for widget in ui.widgets("control_center")), \
                    "Clipboard history must disclose collection risks before opt-in"
                ui.click(history)
                ui.wait_state("clipboard_history", "on", True, panel="control_center")
                ui.wait_settled("control_center")
                assert tomllib.loads((tmp / "rediwm-config.toml").read_text())["compositor"]["clipboard_history"]
        except Exception:
            print((tmp / "compositor.log").read_text()[-6000:])
            raise
        finally:
            stop_process(process)
            log.close()
    print(f"PASS: settings reflow, scroll, disclosures and numeric input at scale {scale}")


if __name__ == "__main__":
    for scale in ("1", "1.5"):
        run(scale)
