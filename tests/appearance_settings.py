#!/usr/bin/env python3
"""Appearance settings: window chrome opacity, inactive window opacity, file-drag dodge, flame effect toggles, animations controls, Start button logo preview and Start menu size.

Verifies UI controls, live compositor updates, and persistence to config.toml.
"""
from pathlib import Path
import tempfile
import time
import tomllib
import re
import os
import json
import subprocess
import sys

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver
from desktop_zoom import wait_for
from PIL import Image


def parse_alpha(rgba_str: str) -> float:
    m = re.match(r"rgba\(\s*\d+\s*,\s*\d+\s*,\s*\d+\s*,\s*([0-9.]+)\s*\)", rgba_str)
    assert m, f"invalid rgba string: {rgba_str}"
    return float(m.group(1))


def test_appearance_settings():
    with tempfile.TemporaryDirectory(prefix="rediwm-appearance-") as directory:
        tmp = Path(directory)
        config_path = tmp / "rediwm-config.toml"
        initial_config = (
            "[input]\npointer_speed = 0.4\n"
            "[compositor]\ninactive_opacity = 0.8\n"
            "[animations]\nenabled = true\nspeed = 1.0\nreduced_motion = \"auto\"\n"
            "[theme]\nfont = \"Manrope\"\nmono_font = \"JetBrains Mono\"\nwindow_bg = \"rgba(16,18,21,0.980)\"\n"
        )
        env = {"DBUS_SESSION_BUS_ADDRESS": "", "DBUS_SYSTEM_BUS_ADDRESS": "unix:path=/nonexistent",
               "REDIWM_FILES_DEVICES": "0", "XDG_DATA_HOME": str(tmp / "data"),
               "XDG_CACHE_HOME": str(tmp / "cache")}

        process, log = spawn_compositor(tmp, config_content=initial_config, env_extra=env)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.action('open_control_center')
                time.sleep(0.3)

                ui = UIDriver(ipc)

                def widgets():
                    return ipc.get_widget_tree("control_center")["widgets"]

                def click_widget(widget, fraction=0.5):
                    panel = ipc.get_shell_state()["control_center"]["box"]
                    box = widget["box"]
                    if fraction >= 1.0:
                        target_x = panel["x"] + box["x"] + box["width"] - 1
                    else:
                        target_x = panel["x"] + box["x"] + box["width"] * fraction
                    ipc.click_at(
                        round(target_x),
                        round(panel["y"] + box["y"] + box["height"] * 0.5)
                    )
                    time.sleep(0.2)

                def appearance_page():
                    click_widget(next(w for w in widgets() if w.get("label") == "Appearance"))

                def read_config():
                    return tomllib.loads(config_path.read_text())

                # A field formerly omitted by themeEql must repaint the UI
                # even when no window_bg/font/accent value changed.
                config_path.write_text(config_path.read_text() + 'shell_on_accent = "#12ab34"\ncontrol_thumb = "#12ab34"\nsettings_radius = 7\napp_text_size = 15\napp_bg = "#123456"\n')
                ipc.reload_config()
                ipc.wait_for_frame()
                tokens = ipc.action("get_theme")["tokens"]
                assert abs(tokens["control_thumb"][1] - 171 / 255) < 0.001
                assert tokens["settings_radius"] == 7
                assert tokens["app_text_size"] == 15
                ipc.move_cursor(2, 2)
                ipc.wait_for_panel_settled("control_center")
                capture = tmp / "themed-settings.png"
                ipc.screenshot(str(capture))
                with Image.open(capture) as image:
                    assert sum(n for n, color in image.convert("RGB").getcolors(image.width * image.height) if color == (18, 52, 86)) > 20, "app_bg reload did not repaint Settings"
                appearance_page()

                # Pick a real image through Files, persist a long path, and
                # check the taskbar's pixels before and after restoring R.
                logo_dir = tmp / ("custom logo " + "a" * 140)
                logo_dir.mkdir()
                logo = logo_dir / "logo.png"
                Image.new("RGBA", (32, 32), (18, 231, 73, 255)).save(logo)

                def chooser():
                    return next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-file-chooser"), None)

                logo_shots = iter(range(10000))

                def logo_visible():
                    shot = tmp / f"logo-shot-{next(logo_shots)}.png"
                    ipc.screenshot(str(shot))
                    with Image.open(shot) as image:
                        colors = image.convert("RGB").crop((0, image.height - 80, 100, image.height)).getdata()
                        return sum(1 for c in colors if c == (18, 231, 73)) > 100

                def logo_preview():
                    """(green pixels, pixels differing from the tile color) inside Settings' logo preview."""
                    ipc.wait_for_frame()
                    box = ui.scroll_into_view("start_logo_tile")["global_box"]
                    shot = tmp / f"preview-shot-{next(logo_shots)}.png"
                    ipc.screenshot(str(shot))
                    with Image.open(shot) as image:
                        crop = image.convert("RGB").crop((box["x"] + 6, box["y"] + 6, box["x"] + box["width"] - 6, box["y"] + box["height"] - 6))
                    pixels = list(crop.getdata())
                    return sum(1 for c in pixels if c == (18, 231, 73)), sum(1 for c in pixels if c != pixels[0])

                assert ui.scroll_into_view("start_logo_reset")["is_disabled"]
                click_widget(ui.scroll_into_view("start_logo_choose"))
                window = wait_for(chooser, "logo file chooser")
                assert next(w for w in widgets() if w["name"] == "start_logo_choose")["is_disabled"]
                ipc.focus_window(window["id"])
                time.sleep(.3)
                ipc.key(29, True)
                ipc.key_down_up(38)  # Ctrl+L
                ipc.key(29, False)
                ipc.type_text(str(logo_dir))
                ipc.key_press("Return")
                time.sleep(.5)
                ipc.key_press("Home")
                ipc.key_press("Return")
                wait_for(lambda: chooser() is None, "logo chooser accepted")
                wait_for(lambda: read_config()["theme"].get("start_button_icon") == str(logo), "saved logo path")
                wait_for(logo_visible, "custom taskbar logo")
                wait_for(lambda: logo_preview()[0] > 100, "Settings previews the chosen logo")
                assert not read_config()["theme"].get("start_button_icon_adaptive", False)
                click_widget(ui.scroll_into_view("start_logo_adaptive"))
                wait_for(lambda: read_config()["theme"].get("start_button_icon_adaptive") is True, "adaptive logo enabled")
                ipc.reload_config()
                ipc.wait_for_panel_settled("control_center")
                click_widget(ui.scroll_into_view("start_logo_adaptive"))
                wait_for(lambda: not read_config()["theme"].get("start_button_icon_adaptive", False), "adaptive logo disabled")
                def choose_material(name, index):
                    click_widget(ui.scroll_into_view(name))
                    ipc.key_press("Home")
                    for _ in range(index):
                        ipc.key_press("Down")
                    ipc.key_press("Return")
                    ipc.wait_for_panel_settled("control_center")
                    assert ui.scroll_into_view(name)["selected_index"] == index

                assert ui.scroll_into_view("taskbar_material_intensity")["is_disabled"]
                choose_material("taskbar_material", 1)
                assert not ui.scroll_into_view("taskbar_material_intensity")["is_disabled"]
                assert read_config()["compositor"]["taskbar_material_enabled"]
                assert read_config()["compositor"]["taskbar_material"] == "frosted"
                choose_material("popup_material", 1)
                assert read_config()["compositor"]["popup_material"] == "smoke"
                assert read_config()["compositor"]["taskbar_material"] == "frosted"
                assert not ui.scroll_into_view("popup_material_animated")["is_disabled"]
                def material_intensity(name, fraction):
                    click_widget(ui.scroll_into_view(name), fraction)
                    ipc.wait_for_panel_settled("control_center")
                    value = read_config()["compositor"][name]
                    assert abs(value - fraction) <= .03, (name, value)
                    return value

                taskbar_intensity = material_intensity("taskbar_material_intensity", .30)
                popup_intensity = material_intensity("popup_material_intensity", .80)
                assert read_config()["compositor"]["taskbar_material_intensity"] == taskbar_intensity
                choose_material("popup_material", 2)
                assert ui.scroll_into_view("popup_material_animated")["is_disabled"]
                choose_material("popup_material", 1)
                assert not ui.scroll_into_view("popup_material_animated")["is_disabled"]
                choose_material("taskbar_material", 2)
                assert read_config()["compositor"]["taskbar_material"] == "clear"
                assert read_config()["compositor"]["popup_material"] == "smoke"
                choose_material("taskbar_material", 0)
                assert not read_config()["compositor"]["taskbar_material_enabled"]
                assert read_config()["compositor"]["taskbar_material"] == "clear"
                choose_material("popup_material", 0)
                assert not read_config()["compositor"]["popup_material_enabled"]
                ipc.reload_config()
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("taskbar_material")["selected_index"] == 0
                assert ui.scroll_into_view("popup_material")["selected_index"] == 0
                assert ui.scroll_into_view("taskbar_material_intensity")["is_disabled"]
                assert ui.scroll_into_view("popup_material_intensity")["is_disabled"]
                assert ui.scroll_into_view("popup_material_animated")["is_disabled"]
                assert read_config()["compositor"]["taskbar_material_intensity"] == taskbar_intensity
                assert read_config()["compositor"]["popup_material_intensity"] == popup_intensity
                assert not ui.scroll_into_view("start_logo_reset")["is_disabled"]

                click_widget(ui.scroll_into_view("start_logo_choose"))
                window = wait_for(chooser, "logo chooser reopened")
                ipc.focus_window(window["id"])
                time.sleep(.3)
                ipc.key_press("Escape")
                wait_for(lambda: chooser() is None, "logo chooser canceled")
                assert read_config()["theme"]["start_button_icon"] == str(logo)
                assert logo_visible()

                click_widget(ui.scroll_into_view("start_logo_reset"))
                wait_for(lambda: not read_config()["theme"].get("start_button_icon"), "default logo saved")
                wait_for(lambda: not logo_visible(), "default logo restored")
                assert ui.scroll_into_view("start_logo_reset")["is_disabled"]
                ipc.reload_config()
                ipc.wait_for_panel_settled("control_center")
                assert not logo_visible()
                wait_for(lambda: logo_preview()[0] == 0 and logo_preview()[1] > 50, "Settings previews the default logo")

                def menu_slider(name, fraction):
                    box = ui.scroll_into_view(name)["global_box"]
                    ipc.click_at(round(box["x"] + min(box["width"] - 1, box["width"] * fraction)), round(box["y"] + box["height"] / 2))
                    ipc.wait_for_panel_settled("control_center")

                # Untouched, the menu is sized to the output (start_menu/size.zig):
                # 432x570 from about 1706x1066 logical pixels up, the same share
                # of the screen below that, never under 400x360.
                output = ipc.get_outputs()[0]
                auto_w = round(min(432, max(400, 432 * output["logical_width"] / 1706)))
                auto_h = round(min(570, max(360, 570 * output["logical_height"] / 1066)))
                assert ui.scroll_into_view("start_menu_width")["value"] == auto_w
                assert ui.scroll_into_view("start_menu_height")["value"] == auto_h
                assert ui.scroll_into_view("start_menu_size_auto")["is_disabled"]
                assert "start_menu_width" not in read_config()["theme"]

                def start_menu_box():
                    ipc.action("open_start_menu")
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    box = ipc.get_shell_state()["start_menu"]["box"]
                    ipc.close_panel("start_menu")
                    ipc.wait_for("menu_closed", timeout_ms=5000)
                    return box["width"], box["height"]

                assert start_menu_box() == (auto_w, auto_h)
                for fraction, width, height in ((1, 900, 900), (0, 400, 360)):
                    menu_slider("start_menu_width", fraction)
                    menu_slider("start_menu_height", fraction)
                    saved = read_config()["theme"]
                    assert saved["start_menu_width"] == width and saved["start_menu_max_height"] == height, saved
                    assert ui.scroll_into_view("start_menu_width")["value"] == width
                    assert ui.scroll_into_view("start_menu_height")["value"] == height
                    if fraction == 0:
                        # Exactly the chosen size: it is below any output's cap.
                        ipc.action("open_start_menu")
                        ipc.wait_for("menu_opened", timeout_ms=5000)
                        box = ipc.get_shell_state()["start_menu"]["box"]
                        assert (box["width"], box["height"]) == (width, height), box
                        ipc.close_panel("start_menu")
                        ipc.wait_for("menu_closed", timeout_ms=5000)

                # Size to screen hands both back to the output.
                assert not ui.scroll_into_view("start_menu_size_auto")["is_disabled"]
                click_widget(ui.scroll_into_view("start_menu_size_auto"))
                ipc.wait_for_panel_settled("control_center")
                theme_saved = read_config()["theme"]
                assert "start_menu_width" not in theme_saved and "start_menu_max_height" not in theme_saved, theme_saved
                assert ui.scroll_into_view("start_menu_width")["value"] == auto_w
                assert ui.scroll_into_view("start_menu_height")["value"] == auto_h
                assert ui.scroll_into_view("start_menu_size_auto")["is_disabled"]
                assert start_menu_box() == (auto_w, auto_h)

                focus_zoom = ui.scroll_into_view("focus_zoom")
                assert focus_zoom.get("selected_index") == 1, "boost should be the default"
                for index, mode in ((0, "keep"), (2, "camera"), (1, "boost")):
                    click_widget(ui.scroll_into_view("focus_zoom"), fraction=(index + 0.5) / 3)
                    assert read_config()["compositor"]["focus_zoom"] == mode
                    assert ui.scroll_into_view("focus_zoom").get("selected_index") == index

                assert ui.scroll_into_view("switcher_style").get("selected_index") == 0
                for index, style in ((2, "cover_flow"), (0, "linear"), (1, "circular")):
                    click_widget(ui.scroll_into_view("switcher_style"), fraction=(index + 0.5) / 3)
                    assert read_config()["compositor"]["switcher_style"] == style
                    ipc.reload_config()
                    ipc.wait_for_panel_settled("control_center")
                    assert ui.scroll_into_view("switcher_style").get("selected_index") == index

                # --- 1. Titlebar opacity slider ---
                ui.open_disclosure("window_chrome")
                chrome_slider = ui.scroll_into_view("chrome_opacity")
                assert chrome_slider is not None
                assert any(w.get("label") == "Titlebar opacity" for w in widgets())
                assert any(w.get("label") == "98%" for w in widgets())
                assert abs(parse_alpha(read_config()["theme"]["window_bg"]) - 0.98) < 0.02

                # Click ~50%
                click_widget(chrome_slider, fraction=0.5)
                time.sleep(0.2)
                alpha_50 = parse_alpha(read_config()["theme"]["window_bg"])
                assert 0.40 <= alpha_50 <= 0.60
                saved_theme = read_config()["theme"]
                assert saved_theme["control_thumb"].startswith("rgba(18,171,52,")
                assert saved_theme["shell_on_accent"].startswith("rgba(18,171,52,")
                assert saved_theme["settings_radius"] == 7
                assert saved_theme["app_text_size"] == 15
                assert any(w.get("label") == f"{round(alpha_50 * 100)}%" for w in widgets())

                # --- 2. Inactive window opacity slider ---
                inactive_slider = ui.scroll_into_view("inactive_opacity")
                assert inactive_slider is not None
                assert any(w.get("label") == "Inactive window opacity" for w in widgets())
                assert any(w.get("label") == "80%" for w in widgets()), "Initial 80% not found"
                assert abs(read_config()["compositor"]["inactive_opacity"] - 0.8) < 0.02

                # Click at ~60% of the slider track width
                click_widget(inactive_slider, fraction=0.6)
                time.sleep(0.2)
                inact_val = read_config()["compositor"]["inactive_opacity"]
                assert 0.50 <= inact_val <= 0.70
                assert any(w.get("label") == f"{round(inact_val * 100)}%" for w in widgets())

                # Drag / click at 100%
                click_widget(inactive_slider, fraction=1.0)
                time.sleep(0.2)
                assert abs(read_config()["compositor"]["inactive_opacity"] - 1.0) < 0.02
                assert any(w.get("label") == "100%" for w in widgets())

                # --- 2b. Terminal opacity slider (unset until moved) ---
                assert "terminal_opacity" not in read_config()["compositor"]
                terminal_slider = ui.scroll_into_view("terminal_opacity")
                assert terminal_slider is not None
                assert any(w.get("label") == "Terminal opacity (new windows)" for w in widgets())
                click_widget(terminal_slider, fraction=0.5)
                time.sleep(0.2)
                terminal_val = read_config()["compositor"]["terminal_opacity"]
                assert 0.40 <= terminal_val <= 0.60
                assert any(w.get("label") == f"{round(terminal_val * 100)}%" for w in widgets())

                # --- 3. Animations toggle ---
                anim_toggle = ui.scroll_into_view("animations")
                assert anim_toggle is not None
                assert anim_toggle.get("on") is True
                assert read_config()["animations"]["enabled"] is True

                # Toggle animations off
                click_widget(anim_toggle)
                time.sleep(0.2)
                assert read_config()["animations"]["enabled"] is False
                anim_toggle = ui.scroll_into_view("animations")
                assert anim_toggle.get("on") is False

                # Toggle animations back on
                click_widget(anim_toggle)
                time.sleep(0.2)
                assert read_config()["animations"]["enabled"] is True
                anim_toggle = ui.scroll_into_view("animations")
                assert anim_toggle.get("on") is True

                # --- 3b. Move file manager aside while dragging (default on) ---
                dodge_toggle = ui.scroll_into_view("dodge_file_drags")
                assert dodge_toggle is not None
                assert dodge_toggle.get("on") is True, "the setting should default to on"
                assert "dodge_file_drags" not in read_config()["compositor"], "an untouched default is not written"
                click_widget(dodge_toggle)
                assert read_config()["compositor"]["dodge_file_drags"] is False
                dodge_toggle = ui.scroll_into_view("dodge_file_drags")
                assert dodge_toggle.get("on") is False
                click_widget(dodge_toggle)
                assert read_config()["compositor"]["dodge_file_drags"] is True
                assert ui.scroll_into_view("dodge_file_drags").get("on") is True

                # --- 3c. Dim inactive windows (default on) ---
                dim_toggle = ui.scroll_into_view("inactive_dim")
                assert dim_toggle is not None
                assert dim_toggle.get("on") is True, "the setting should default to on"
                assert "inactive_dim" not in read_config()["compositor"], "an untouched default is not written"
                click_widget(dim_toggle)
                assert read_config()["compositor"]["inactive_dim"] is False
                dim_toggle = ui.scroll_into_view("inactive_dim")
                assert dim_toggle.get("on") is False
                click_widget(dim_toggle)
                assert read_config()["compositor"]["inactive_dim"] is True
                assert ui.scroll_into_view("inactive_dim").get("on") is True

                # --- 3d. Flame effects: off by default, independent, saved as they run ---
                names = ("effect_window_move", "effect_window_resize", "effect_window_minimize")
                for name in names:
                    toggle = ui.scroll_into_view(name)
                    assert toggle is not None, name
                    assert toggle.get("on") is False, f"{name} should default to off"
                assert "effects" not in read_config(), "untouched defaults are not written"
                click_widget(ui.scroll_into_view("effect_window_resize"))
                effects = read_config()["effects"]
                assert effects["window_resize"]["enabled"] is True
                assert "window_move" not in effects and "window_minimize" not in effects, effects
                assert [ui.scroll_into_view(n).get("on") for n in names] == [False, True, False]
                # Turning movement on must not drag minimizing along with it.
                click_widget(ui.scroll_into_view("effect_window_move"))
                effects = read_config()["effects"]
                assert effects["window_move"]["enabled"] is True
                assert effects["window_resize"]["enabled"] is True
                assert effects["window_minimize"]["enabled"] is False, effects
                assert [ui.scroll_into_view(n).get("on") for n in names] == [True, True, False]
                click_widget(ui.scroll_into_view("effect_window_minimize"))
                click_widget(ui.scroll_into_view("effect_window_move"))
                effects = read_config()["effects"]
                assert effects["window_move"]["enabled"] is False
                assert effects["window_resize"]["enabled"] is True
                assert effects["window_minimize"]["enabled"] is True
                ipc.reload_config()
                assert [ui.scroll_into_view(n).get("on") for n in names] == [False, True, True]
                for name in names:
                    if ui.scroll_into_view(name).get("on"):
                        click_widget(ui.scroll_into_view(name))
                effects = read_config()["effects"]
                assert not any(effects[k]["enabled"] for k in ("window_move", "window_resize", "window_minimize")), effects
                assert [ui.scroll_into_view(n).get("on") for n in names] == [False, False, False]

                # Motion and close effects remain independent of the flame presets.
                motion = ("window_cloth", "ghost_trails", "move_smoke", "liquid_collisions", "underwater", "open_smoke", "close_smoke", "crt_power_on", "crt_shutdown")
                for name in motion:
                    assert not ui.scroll_into_view(name)["on"]
                    ui.click(name, panel="control_center")
                    wait_for(lambda: read_config()["compositor"].get(name), name)
                assert ui.scroll_into_view("move_smoke_color")["selected_index"] == 4
                ui.click("move_smoke_color", panel="control_center")
                ipc.key_press("Home")
                ipc.key_press("Return")
                wait_for(lambda: read_config()["compositor"].get("move_smoke_color") == "foreground", "drag smoke tint")
                ui.scroll_into_view("smoke_color")
                ui.click("smoke_color", panel="control_center")
                ipc.key_press("End")
                ipc.key_press("Return")
                wait_for(lambda: read_config()["compositor"].get("smoke_color") == "black", "smoke tint")
                ipc.reload_config()
                assert ui.scroll_into_view("smoke_color")["selected_index"] == 4
                assert ui.scroll_into_view("move_smoke_color")["selected_index"] == 0
                for name in motion:
                    assert ui.scroll_into_view(name)["on"]
                    ui.click(name, panel="control_center")
                    wait_for(lambda: read_config()["compositor"][name] is False, name)
                assert read_config()["effects"] == effects

                # --- 4. Animation speed segmented control ---
                # Options: 0.5× (idx 0), 1.0× (idx 1), 1.5× (idx 2), 2.0× (idx 3)
                ui.open_disclosure("animation")
                speed_seg = ui.scroll_into_view("anim_speed")
                assert speed_seg is not None
                assert speed_seg.get("selected_index") == 1  # 1.0× default

                # Click 1.5× (idx 2, fraction = 2.5 / 4 = 0.625)
                click_widget(speed_seg, fraction=0.625)
                time.sleep(0.2)
                assert abs(read_config()["animations"]["speed"] - 1.5) < 0.01
                ui.open_disclosure("animation")
                speed_seg = ui.scroll_into_view("anim_speed")
                assert speed_seg.get("selected_index") == 2

                # Click 0.5× (idx 0, fraction = 0.5 / 4 = 0.125)
                click_widget(speed_seg, fraction=0.125)
                time.sleep(0.2)
                assert abs(read_config()["animations"]["speed"] - 0.5) < 0.01
                ui.open_disclosure("animation")
                speed_seg = ui.scroll_into_view("anim_speed")
                assert speed_seg.get("selected_index") == 0

                # --- 5. Reduced motion segmented control ---
                # Options: Auto (idx 0), On (idx 1), Off (idx 2)
                motion_seg = ui.scroll_into_view("reduced_motion")
                assert motion_seg is not None
                assert motion_seg.get("selected_index") == 0  # Auto default

                # Click On (idx 1, fraction = 1.5 / 3 = 0.5)
                click_widget(motion_seg, fraction=0.5)
                time.sleep(0.2)
                assert read_config()["animations"]["reduced_motion"] == "on"
                motion_seg = ui.scroll_into_view("reduced_motion")
                assert motion_seg.get("selected_index") == 1

                # Click Off (idx 2, fraction = 2.5 / 3 = 0.833)
                click_widget(motion_seg, fraction=0.833)
                time.sleep(0.2)
                assert read_config()["animations"]["reduced_motion"] == "off"
                motion_seg = ui.scroll_into_view("reduced_motion")
                assert motion_seg.get("selected_index") == 2

                # --- 6. Persistence across Control Center close & reopen ---
                ipc.close_panel("control_center")
                ipc.wait_for("control_center_closed", timeout_ms=5000)
                ipc.action('open_control_center')
                time.sleep(0.3)
                appearance_page()

                # Verify speed is still 0.5x
                assert ui.scroll_into_view("focus_zoom").get("selected_index") == 1
                assert ui.scroll_into_view("switcher_style").get("selected_index") == 1
                ui.open_disclosure("animation")
                speed_seg = ui.scroll_into_view("anim_speed")
                assert speed_seg.get("selected_index") == 0

                # Verify reduced motion is still Off
                motion_seg = ui.scroll_into_view("reduced_motion")
                assert motion_seg.get("selected_index") == 2

                # Verify inactive opacity is still 100%
                ui.open_disclosure("window_chrome")
                _ = ui.scroll_into_view("inactive_opacity")
                assert any(w.get("label") == "100%" for w in widgets())

                # Picking a theme preserves personal edits, including the
                # opacity set above. Only Reset discards those overrides.
                # IPC lists every pack; the picker leaves out the retired ones (picker_hidden)
                # unless one is active, so positions are counted over the rest.
                shown_packs = [pack for pack in ipc.query("theme.list")["packs"] if pack["id"] not in ("monolith", "redi-mocha", "gold")]
                theme_indices = {pack["id"]: i for i, pack in enumerate(shown_packs)}
                light_index = theme_indices["rediwm-light"]
                dark_index = theme_indices["rediwm-dark"]
                before_switch = read_config()
                previous_tokens = ipc.action("get_theme")["tokens"]
                click_widget(ui.scroll_into_view("theme"))
                ipc.key_press("Home")
                for _ in range(light_index):
                    ipc.key_press("Down")
                ipc.key_press("Return")
                # The worker can still be loading the theme after the picker settles.
                wait_for(lambda: ipc.query("theme.list")["active"] == "rediwm-light", "rediwm-light did not load")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("theme")["selected_index"] == light_index
                expected_config = dict(before_switch, theme=dict(before_switch["theme"], base="rediwm-light"))
                actual_config = read_config()
                assert actual_config == expected_config, (actual_config, expected_config)
                assert ipc.action("get_theme")["tokens"]["window_bg"] == previous_tokens["window_bg"]
                ui.open_disclosure("theme_actions")
                click_widget(ui.scroll_into_view("theme_reset"))
                ipc.wait_for_panel_settled("control_center")
                tokens = ipc.action("get_theme")["tokens"]
                for name, expected in {
                    "window_bg": [246 / 255, 247 / 255, 249 / 255, 0.75],
                    "window_fg": [31 / 255, 36 / 255, 48 / 255, 1],
                    "app_bg": [244 / 255, 246 / 255, 248 / 255, 1],
                    "shell_accent": [14 / 255, 165 / 255, 160 / 255, 1],
                    "scrollbar_thumb_active": [152 / 255, 164 / 255, 178 / 255, 1],
                    "shadow": [0, 0, 0, 0.12],
                    "window_close_hover": [14 / 255, 165 / 255, 160 / 255, 1],
                    "danger": [22 / 255, 133 / 255, 121 / 255, 1],
                    "accent_3": [107 / 255, 191 / 255, 138 / 255, 1],
                    "file_broken": [22 / 255, 133 / 255, 121 / 255, 1],
                    "battery_critical": [22 / 255, 133 / 255, 121 / 255, 1],
                    "app_item_selected": [217 / 255, 240 / 255, 237 / 255, 1],
                    "app_nav_selected": [199 / 255, 233 / 255, 228 / 255, 1],
                    "start_menu_selected_border": [14 / 255, 165 / 255, 160 / 255, 0.28],
                    "start_button_logo_color": [31 / 255, 36 / 255, 48 / 255, 1],
                }.items():
                    assert all(abs(a - b) < 0.001 for a, b in zip(tokens[name], expected)), (name, tokens[name])
                for name, alpha in {
                    "start_menu_selected_marker": 1, "switcher_border": 0.65,
                    "switcher_selected_border": 1,
                    "desktop_selected": 0.12, "desktop_selection": 0.15,
                    "desktop_selection_border": 1, "desktop_drop_border": 0.8,
                }.items():
                    assert all(abs(a - b) < 0.001 for a, b in zip(
                        tokens[name], [14 / 255, 165 / 255, 160 / 255, alpha])), (name, tokens[name])
                # An unset screenshot border follows the shell accent in both pickers.
                assert tokens["screenshot_border"] is None
                assert abs(tokens["selection_alpha"] - 0.22) < 0.001
                ui.open_disclosure("window_chrome")
                assert abs(ui.scroll_into_view("chrome_opacity")["value"] - 0.75) < 0.01
                ipc.move_cursor(2, 2)
                ipc.wait_for_frame()
                taskbar = ipc.get_shell_state()["taskbars"][0]["box"]
                capture = tmp / "light-taskbar.png"
                ipc.screenshot(str(capture))
                with Image.open(capture) as image:
                    pixel = image.convert("RGB").getpixel((taskbar["x"] + taskbar["width"] // 2,
                                                          taskbar["y"] + taskbar["height"] // 2))
                    assert min(pixel) > 200, ("taskbar did not adopt Light", pixel)
                    logo = image.convert("RGB").crop((taskbar["x"] + 8, taskbar["y"] + 8,
                                                      taskbar["x"] + 40, taskbar["y"] + 38))
                    assert sum(max(logo.getpixel((x, y))) < 100 for y in range(logo.height) for x in range(logo.width)) > 100, "Light R logo is not dark"
                light_theme = read_config()["theme"]
                assert light_theme == {"base": "rediwm-light"}, light_theme
                for name in ("caret", "selection", "selection_fg", "field_border_focus"):
                    assert name not in light_theme

                # A taskbar theme recolors only the bar: Dark on a Light desktop.
                def taskbar_pixel(name):
                    ipc.move_cursor(2, 2)
                    ipc.wait_for_frame()
                    box = ipc.get_shell_state()["taskbars"][0]["box"]
                    shot = tmp / name
                    ipc.screenshot(str(shot))
                    with Image.open(shot) as image:
                        return image.convert("RGB").getpixel((box["x"] + box["width"] // 2,
                                                              box["y"] + box["height"] // 2))

                assert ui.scroll_into_view("taskbar_theme")["selected_index"] == 0
                click_widget(ui.scroll_into_view("taskbar_theme"))
                ipc.key_press("Home")
                for _ in range(dark_index + 1):
                    ipc.key_press("Down")
                ipc.key_press("Return")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("taskbar_theme")["selected_index"] == dark_index + 1
                assert max(taskbar_pixel("dark-taskbar.png")) < 90, "taskbar did not take the Dark taskbar theme"
                tokens = ipc.action("get_theme")["tokens"]
                assert all(abs(a - b) < 0.001 for a, b in zip(tokens["taskbar_bg"], [241 / 255, 244 / 255, 247 / 255, 0.94]))
                assert all(abs(a - b) < 0.001 for a, b in zip(tokens["window_fg"], [31 / 255, 36 / 255, 48 / 255, 1]))
                assert ui.scroll_into_view("theme")["selected_index"] == light_index
                assert read_config()["taskbar_theme"] == {}
                assert read_config()["theme"] == {"base": "rediwm-light"}
                ipc.reload_config()
                ipc.close_panel("control_center")
                ipc.wait_for("control_center_closed", timeout_ms=5000)
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("taskbar_theme")["selected_index"] == dark_index + 1
                assert max(taskbar_pixel("dark-taskbar-reloaded.png")) < 90
                click_widget(ui.scroll_into_view("taskbar_theme"))
                ipc.key_press("Home")
                ipc.key_press("Return")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("taskbar_theme")["selected_index"] == 0
                assert "taskbar_theme" not in read_config()
                assert min(taskbar_pixel("light-taskbar-again.png")) > 200, "taskbar did not return to the main theme"

                ipc.reload_config()
                ipc.close_panel("control_center")
                ipc.wait_for("control_center_closed", timeout_ms=5000)
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("theme")["selected_index"] == light_index
                # Redi Blue applies every supplied token and survives reload.
                blue_index = theme_indices["redi-blue"]
                click_widget(ui.scroll_into_view("theme"))
                ipc.key_press("Home")
                for _ in range(blue_index):
                    ipc.key_press("Down")
                ipc.key_press("Return")
                wait_for(lambda: ipc.query("theme.list")["active"] == "redi-blue", "redi-blue did not load")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("theme")["selected_index"] == blue_index
                blue_theme = tomllib.loads((Path(__file__).resolve().parents[1] /
                                           "assets/themes/redi-blue.toml").read_text())["theme"]

                def check_blue():
                    tokens = ipc.action("get_theme")["tokens"]
                    for name, value in blue_theme.items():
                        if isinstance(value, str):
                            if value.startswith("#"):
                                expected = [int(value[i:i + 2], 16) / 255 for i in (1, 3, 5)] + [1]
                            else:
                                parts = [float(v) for v in value[5:-1].split(",")]
                                expected = [v / 255 for v in parts[:3]] + parts[3:]
                            assert all(abs(a - b) < 0.001 for a, b in zip(tokens[name], expected)), (name, tokens[name])
                        else:
                            assert abs(tokens[name] - value) < 0.001, (name, tokens[name])
                    for name in ("caret", "selection", "selection_fg", "field_border_focus", "start_button_logo_color"):
                        assert name not in read_config()["theme"]

                check_blue()
                ipc.reload_config()
                ipc.close_panel("control_center")
                ipc.wait_for("control_center_closed", timeout_ms=5000)
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("theme")["selected_index"] == blue_index
                check_blue()
                click_widget(ui.scroll_into_view("theme"))
                ipc.key_press("Home")
                for _ in range(dark_index):
                    ipc.key_press("Down")
                ipc.key_press("Return")
                wait_for(lambda: ipc.query("theme.list")["active"] == "rediwm-dark", "rediwm-dark did not load")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("theme")["selected_index"] == dark_index
                assert "shell_accent" not in read_config()["theme"]
                assert "scrollbar_thumb_active" not in read_config()["theme"]
                assert "start_button_logo_color" not in read_config()["theme"]
                tokens = ipc.action("get_theme")["tokens"]
                assert all(abs(a - b) < 0.001 for a, b in zip(
                    tokens["window_bg"], [7.6 / 255, 9 / 255, 11 / 255, 0.80]))
                ui.open_disclosure("window_chrome")
                assert abs(ui.scroll_into_view("chrome_opacity")["value"] - 0.80) < 0.01
                assert abs(ui.scroll_into_view("chrome_darkness")["value"] - 0.80) < 0.01


                # Radius presets update numeric tokens across controls and frames.
                defaults = ipc.action("get_theme")["tokens"]
                radius_keys = [name for name in defaults if name.startswith("radius") or name.endswith("_radius")]
                for index in (0, 1, 3, 2, 0, 2):
                    click_widget(ui.scroll_into_view("radius"), fraction=(index + 0.5) / 4)
                    ipc.reload_config()
                    ipc.wait_for_panel_settled("control_center")
                    tokens = ipc.action("get_theme")["tokens"]
                    for name in radius_keys:
                        expected = defaults[name] if name == "taskbar_radius" else (0 if index == 0 else min(defaults[name], 4) if index == 1 else defaults[name] * (1.3 if index == 3 else 1))
                        assert abs(tokens[name] - expected) < 0.001, (index, name, tokens[name], expected)
                    assert ui.scroll_into_view("radius")["selected_index"] == index
                    assert abs(read_config()["theme"].get("radius_lg", defaults["radius_lg"]) - tokens["radius_lg"]) < 0.001
                # A legacy compositor value cannot override an explicit theme radius.
                config_path.write_text(config_path.read_text().replace('base = "rediwm-dark"', 'base = "rediwm-dark"\nradius_lg = 2.5') +
                                       "\n[compositor]\nborder_radius = 24\n")
                ipc.reload_config()
                ipc.wait_for_panel_settled("control_center")
                assert ipc.action("get_theme")["tokens"]["radius_lg"] == 2.5
                click_widget(ui.scroll_into_view("radius"), fraction=2.5 / 4)
                ipc.reload_config()
                ipc.wait_for_panel_settled("control_center")
                assert ipc.action("get_theme")["tokens"]["radius_lg"] == 10

            stop_process(process)
            assert process.returncode == 0, (tmp / "compositor.log").read_text()
        finally:
            stop_process(process)


def test_gold_settings_palette():
    """Light app content and dark chrome/sidebar must keep separate palettes."""
    with tempfile.TemporaryDirectory(prefix="rediwm-settings-palette-") as directory:
        tmp = Path(directory)
        env = {"DBUS_SESSION_BUS_ADDRESS": "", "REDIWM_FILES_DEVICES": "0",
               "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data"),
               "XDG_CACHE_HOME": str(tmp / "cache")}
        process, log = spawn_compositor(tmp, config_content='[compositor]\nxwayland = false\n[animations]\nenabled = false\n', env_extra=env)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ui = UIDriver(ipc)
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled("control_center")
                ipc.action("theme.apply", {"id": "gold"})

                def capture():
                    ipc.move_cursor(2, 2)
                    ipc.wait_for_panel_settled("control_center")
                    ipc.wait_for_frame()
                    shot = tmp / "settings.png"
                    shot.unlink(missing_ok=True)
                    ipc.screenshot(str(shot))
                    with Image.open(shot) as image:
                        return image.convert("RGB")

                def contains_color(image, widget, color):
                    assert widget["visible"] and not widget["clipped"], widget
                    b = widget["global_box"]
                    crop = image.crop((b["x"], b["y"], b["x"] + b["width"], b["y"] + b["height"]))
                    count = sum(n for n, pixel in crop.getcolors(crop.width * crop.height)
                                if max(abs(a - b) for a, b in zip(pixel, color)) <= 2)
                    assert count > 10, (widget["name"], widget["label"], color, count)

                for reload in (False, True):
                    if reload:
                        ipc.reload_config()
                    ui.scroll_into_view("theme")
                    ui.scroll_into_view("general")
                    image = capture()
                    contains_color(image, ui.find("Theme", role="text"), (57, 51, 46))
                    contains_color(image, ui.find("theme", role="select"), (57, 51, 46))
                    contains_color(image, ui.find("general", role="row"), (241, 231, 219))
                    contains_color(image, ui.find("appearance", role="row"), (116, 92, 72))
                    ui.open_disclosure("app_integration")
                    ui.scroll_into_view("apply_gtk_colors")
                    image = capture()
                    contains_color(image, ui.find("apply_gtk_colors"), (57, 51, 46))
        finally:
            stop_process(process)
            log.close()
    print("PASS: Gold Settings content, controls and sidebar colors, live and reloaded")


def test_button_underglow():
    with tempfile.TemporaryDirectory(prefix="rediwm-button-underglow-") as directory:
        tmp = Path(directory)
        config = tmp / "rediwm-config.toml"
        env = {"DBUS_SESSION_BUS_ADDRESS": "", "DBUS_SYSTEM_BUS_ADDRESS": "unix:path=/nonexistent"}
        process, log = spawn_compositor(tmp, config_content='[compositor]\nxwayland = false\n'
                                       '[animations]\nenabled = false\n', env_extra=env)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                panel = "control_center"
                ui = UIDriver(ipc)
                enabled, style = "button_underglow_enabled", "button_underglow_style"
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled(panel)

                def prefs():
                    return tomllib.loads(config.read_text())["compositor"]

                def click(name):
                    widget = ui.scroll_into_view(name, panel=panel)
                    ui.panel_click(panel, widget["path"])

                assert not ui.scroll_into_view(enabled, panel=panel)["on"]
                assert ui.scroll_into_view(style, panel=panel)["selected_index"] == 0

                click(style)
                ipc.key_press("Home")
                ipc.key_press("Down")
                ipc.key_press("Return")
                wait_for(lambda: prefs().get(style) == "rainbow", "underglow style not saved")
                assert not ui.scroll_into_view(enabled, panel=panel)["on"]

                click(enabled)
                wait_for(lambda: prefs().get(enabled) is True, "underglow On not saved")
                ipc.reload_config()
                ipc.wait_for_panel_settled(panel)
                assert ui.scroll_into_view(enabled, panel=panel)["on"]
                assert ui.scroll_into_view(style, panel=panel)["selected_index"] == 1

                click(enabled)
                wait_for(lambda: prefs().get(enabled) is False, "underglow Off not saved")
                assert prefs()[style] == "rainbow"
        finally:
            stop_process(process)
            log.close()
    print("PASS: default-Off underglow and independent style persist across reload")


from app_colors import test_app_colors


if __name__ == "__main__":
    if "--button-underglow-only" in sys.argv:
        test_button_underglow()
        sys.exit(0)
    if "--app-colors-only" not in sys.argv:
        test_button_underglow()
        test_gold_settings_palette()
        test_appearance_settings()
        print("PASS: appearance settings (chrome opacity, inactive opacity, animations controls, bundled themes)")
    test_app_colors()
