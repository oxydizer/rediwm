#!/usr/bin/env python3
"""Basic settings, start-menu shortcuts and SVGs on an isolated desktop.

Uses private PipeWire sinks and a fake brightnessctl; never changes host settings.
"""
import argparse
import json
import subprocess
import os
from pathlib import Path
import tempfile
import time
import tomllib

from PIL import Image, ImageChops
from control_center_services import systemd_services
from hardware_keys import private_audio, wait
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import UIDriver


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-settings-") as directory:
        tmp = Path(directory)
        with private_audio(tmp) as (audio_env, pactl):
            pactl("load-module", "module-null-sink", "sink_name=settings_test", "sink_properties=device.description=Studio")
            helpers = tmp / "bin"
            helpers.mkdir()
            brightness = helpers / "brightnessctl"
            brightness.write_text('''#!/usr/bin/env python3
import os, sys, time
from pathlib import Path
root = Path(os.environ['SETTINGS_TEST_DIR'])
if (root / 'fail-brightness').exists(): sys.exit(1)
state = root / 'brightness'
value = int(state.read_text()) if state.exists() else 60
if sys.argv[-2] == 'set':
    value = int(sys.argv[-1].rstrip('%'))
    state.write_text(str(value))
time.sleep(.04)
print(f'fixture,backlight,{value},{value}%,100')
''')
            brightness.chmod(0o755)
            env = {key: audio_env[key] for key in ("PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER", "DBUS_SESSION_BUS_ADDRESS")}
            # A translucent window background: only the chrome may show it.
            (tmp / "theme.toml").write_text('[theme]\nwindow_bg = "rgba(16,18,21,0.5)"\napp_bg = "#101215"\n')
            env.update(PATH=str(helpers) + os.pathsep + os.environ["PATH"], SETTINGS_TEST_DIR=str(tmp), REDIWM_THEME=str(tmp / "theme.toml"))
            process, log = spawn_compositor(tmp, scale=scale, renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"), config_content="[input]\n", env_extra=env)
            try:
                with IPCClient(tmp, timeout=15) as ipc:
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                    ipc.wait_for("catalog_published", timeout_ms=10000)

                    ui = UIDriver(ipc)

                    def widgets(panel="control_center"):
                        return ui.widgets(panel)

                    def named(name, panel="control_center"):
                        role = "button" if panel == "start_menu" else None
                        return ui.find(name, panel=panel, role=role)

                    def click(widget, panel="control_center", fraction=.5):
                        ui.click(widget, panel=panel, fraction=fraction)

                    def page(name):
                        click(named(name))
                        wait(lambda: ipc.get_shell_state()["control_center"]["category"] == name.lower(), "page " + name)

                    def settings_window():
                        return next((w for w in ipc.get_windows() if w.get("app_id") == "rediwm-settings"), None)

                    def close_settings():
                        ipc.close_window(settings_window()["id"])
                        ui.wait_absent("control_center")

                    def capture(name):
                        path = tmp / (name + ".png")
                        ipc.screenshot(str(path))
                        with Image.open(path) as image:
                            result = image.convert("RGB")
                        if dest := os.environ.get("REDIWM_SETTINGS_PREVIEW"):
                            Path(dest).mkdir(parents=True, exist_ok=True)
                            result.save(Path(dest) / (name + "-" + scale + ".png"))
                        return result

                    ipc.action('open_start_menu')
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    settings = named("Settings", "start_menu")
                    power = named("Power", "start_menu")
                    assert settings["box"]["x"] < power["box"]["x"]
                    capture("start-menu")
                    click(settings, "start_menu")
                    ipc.wait_for("menu_closed", timeout_ms=5000)
                    ui.wait_settled("control_center")
                    wait(lambda: any(w["label"] == "60%" for w in widgets()), "brightness query")
                    box = ipc.get_shell_state()["control_center"]["box"]
                    assert box["width"] > 380 and box["x"] >= 0 and box["y"] >= 0
                    assert box["y"] + box["height"] <= 720 - 64
                    # It is an ordinary, focused window with an opaque body.
                    window = settings_window()
                    assert window is not None and window["is_focused"], ipc.get_windows()
                    # Search navigates as you type, filters categories and keeps
                    # focus in the field. It never activates the matching control.
                    def categories():
                        nav = named('nav')['path'] + '/'
                        return [w['name'] for w in widgets() if w['role'] == 'row' and (w['path'] or '').startswith(nav)]

                    def search(value):
                        ipc.key(29, True)
                        ipc.key_press('f')
                        ipc.key(29, False)
                        ipc.type_text(value)
                        ui.wait_settled('control_center')

                    click('settings_search')
                    ipc.type_text('natura')
                    ui.wait_settled('control_center')
                    assert named('settings_search')['text_length'] == 6
                    assert ipc.get_shell_state()['control_center']['category'] == 'input'
                    assert categories() == ['input']
                    target = named('natural_scroll')
                    assert target['role'] == 'toggle' and target['visible'] and not target['clipped']
                    initial_toggle = target['checked']
                    ipc.type_text('l scroll')
                    ui.wait_settled('control_center')
                    assert named('settings_search')['text_length'] == 14
                    ipc.key_press('Down')
                    ipc.key_press('Up')
                    ipc.key_press('Return')
                    ui.wait_settled('control_center')
                    assert named('natural_scroll')['checked'] == initial_toggle
                    assert not any(w['label'] == 'Search results' for w in widgets())
                    highlighted = capture('search-section')
                    tree = widgets()
                    target = next(w for w in tree if w['name'] == 'natural_scroll')
                    row = tree[target['parent_index']]['global_box']
                    crop = tuple(round(v * float(scale)) for v in (row['x'] + 2, row['y'] + 2, row['x'] + 65, row['y'] + row['height'] - 2))
                    click('Natural scroll')
                    ui.wait_settled('control_center')
                    unmarked = capture('search-section-dismissed')
                    assert ImageChops.difference(highlighted.crop(crop), unmarked.crop(crop)).getbbox(), 'matching section is highlighted'
                    assert named('natural_scroll')['checked'] == initial_toggle
                    # Multiple matching categories remain selectable in the sidebar
                    # without clearing the query, each revealing its first match.
                    search('volume')
                    ipc.key_press('Tab')
                    ipc.key_press('Return')
                    ui.wait_settled('control_center')
                    assert named('settings_search')['text_length'] == 0
                    assert len(categories()) >= 12
                    search('volume')
                    assert categories() == ['appearance', 'shortcuts', 'audio'], categories()
                    assert ipc.get_shell_state()['control_center']['category'] == 'audio'
                    ipc.key_press('Up')
                    ui.wait_settled('control_center')
                    assert ipc.get_shell_state()['control_center']['category'] == 'shortcuts'
                    ipc.key_press('Down')
                    ui.wait_settled('control_center')
                    assert ipc.get_shell_state()['control_center']['category'] == 'audio'
                    click('shortcuts')
                    ui.wait_settled('control_center')
                    assert ipc.get_shell_state()['control_center']['category'] == 'shortcuts'
                    assert named('settings_search')['text_length'] == 6
                    click('audio')
                    ui.wait_settled('control_center')
                    assert named('output_volume')['role'] == 'slider'
                    search('background')
                    assert named('settings_search')['text_length'] == 10
                    assert categories() == ['appearance', 'desktop']
                    assert ipc.get_shell_state()['control_center']['category'] == 'appearance'
                    wallpaper = next(w for w in widgets() if w['role'] == 'text' and w['label'] == 'Wallpaper')
                    assert wallpaper['visible'] and not wallpaper['clipped']
                    # A distant control is scrolled into view automatically.
                    search('scrollbar width')
                    assert ipc.get_shell_state()['control_center']['category'] == 'appearance'
                    target = next(w for w in widgets() if w['role'] == 'text' and w['label'] == 'Scrollbar width')
                    assert target['visible'] and not target['clipped']
                    assert named('settings_content')['scroll_offset'] > 0
                    capture('search-scrolled')
                    field_box = named('settings_search')['global_box']
                    clear_box = named('settings_search_clear')['global_box']
                    assert field_box['x'] < clear_box['x']
                    assert clear_box['x'] + clear_box['width'] < field_box['x'] + field_box['width']
                    assert field_box['y'] <= clear_box['y'] and clear_box['y'] + clear_box['height'] <= field_box['y'] + field_box['height']
                    click('settings_search_clear')
                    ui.wait_settled('control_center')
                    assert named('settings_search')['text_length'] == 0
                    assert ipc.get_shell_state()['control_center']['category'] == 'appearance'
                    assert len(categories()) >= 12
                    scroll_before = named('settings_content')['scroll_offset']
                    click('settings_search')
                    ipc.type_text('#nosuchsetting')
                    ui.wait_settled('control_center')
                    assert any(w['label'] == 'No settings found' for w in widgets())
                    assert categories() == []
                    ipc.key_press('Escape')
                    ui.wait_settled('control_center')
                    assert named('settings_search')['text_length'] == 0
                    scroll_after = named('settings_content')['scroll_offset']
                    assert scroll_before == scroll_after, (scroll_before, scroll_after)
                    page('General')
                    ui.wait_settled('control_center')
                    # Settings which depend on a different desktop mode still
                    # lead to their page with an explicit availability message.
                    click('settings_search')
                    ipc.type_text('floating apps')
                    ui.wait_settled('control_center')
                    assert ipc.get_shell_state()['control_center']['category'] == 'desktop'
                    assert any(w['label'] == 'This setting is unavailable on this device or in the current mode.' for w in widgets())
                    ipc.key_press('Escape')
                    ui.wait_settled('control_center')
                    page('General')
                    ui.wait_settled('control_center')
                    # The compact sidebar opens a full-width field above the
                    # content. Escape clears the filter before hiding the field.
                    edge_x, edge_y = box['x'] + box['width'], box['y'] + box['height'] // 2
                    ipc.move_cursor(edge_x, edge_y)
                    ipc.pointer_button(272, True)
                    ipc.move_cursor(box['x'] + 600, edge_y)
                    ipc.pointer_button(272, False)
                    ipc.wait_for('window_geometry_settled', window_id=window['id'])
                    ui.wait_settled('control_center')
                    click('settings_search_open')
                    ui.wait_settled('control_center')
                    field_box = named('settings_search')['global_box']
                    assert field_box['width'] > 300
                    assert field_box['y'] < named('nav')['global_box']['y']
                    ipc.type_text('volume')
                    ui.wait_settled('control_center')
                    assert named('output_volume')['role'] == 'slider'
                    capture('search-compact')
                    ipc.action('set_window_size', {'id': window['id'], 'width': 600, 'height': 360})
                    ipc.wait_for('window_geometry_settled', window_id=window['id'])
                    ui.wait_settled('control_center')
                    assert named('nav')['role'] == 'scroll_container'
                    assert named('settings_search')['text_length'] == 6
                    assert categories() == ['appearance', 'shortcuts', 'audio'], categories()
                    assert ui.scroll_into_view('shortcuts')['visible']
                    ipc.action('set_window_size', {'id': window['id'], 'width': 600, 'height': box['height']})
                    ipc.wait_for('window_geometry_settled', window_id=window['id'])
                    ui.wait_settled('control_center')
                    ipc.key_press('Escape')
                    ui.wait_settled('control_center')
                    assert named('settings_search')['text_length'] == 0
                    ipc.key_press('Escape')
                    ui.wait_settled('control_center')
                    assert not any(w['name'] == 'settings_search' for w in widgets())
                    ipc.move_cursor(box['x'] + 600, edge_y)
                    ipc.pointer_button(272, True)
                    ipc.move_cursor(edge_x, edge_y)
                    ipc.pointer_button(272, False)
                    ipc.wait_for('window_geometry_settled', window_id=window['id'])
                    ui.wait_settled('control_center')
                    assert ipc.get_shell_state()['control_center']['box'] == box
                    # Check the first frame while the resize is held: waiting
                    # for settlement hides a body painted one size behind chrome.
                    title = next(w for w in widgets(f"window/{window['id']}") if w["role"] == "titlebar")["global_box"]
                    for horizontal, vertical in ((1, 0), (0, 1), (-1, 0), (0, -1), (-1, -1), (1, -1), (-1, 1), (1, 1)):
                        x = box["x"] + ({-1: -1, 0: box["width"] // 2, 1: box["width"]}[horizontal])
                        y = {-1: title["y"] + 2, 0: box["y"] + box["height"] // 2, 1: box["y"] + box["height"] + 2}[vertical]
                        ipc.move_cursor(x, y)
                        ipc.pointer_button(272, True)
                        assert ipc.get_input_state()["cursor_mode"] == "resize"
                        for delta in (-32, -64, -96, -48):
                            ipc.move_cursor(x + horizontal * delta, y + vertical * delta)
                            ipc.wait_for_frame()
                            raster = ipc.dump_buffer("control_center")
                            expected = dict(box)
                            if horizontal:
                                expected["width"] += delta
                                if horizontal < 0:
                                    expected["x"] -= delta
                            if vertical:
                                expected["height"] += delta
                                if vertical < 0:
                                    expected["y"] -= delta
                            # Top/left resizes must keep the opposite edge fixed.
                            actual = ipc.get_shell_state()["control_center"]["box"]
                            assert actual == expected, (horizontal, vertical, delta, actual, expected)
                            for axis in ("width", "height"):
                                pixels = round(expected[axis] * float(scale))
                                assert raster[axis] == pixels, (axis, delta, raster[axis], pixels)
                        # Release before another frame applies the final motion:
                        # the next one must, which the panel's settled state
                        # does not wait for.
                        ipc.move_cursor(x, y)
                        ipc.pointer_button(272, False)
                        ipc.wait_for_frame()
                        ui.wait_settled("control_center")
                        assert ipc.get_shell_state()["control_center"]["box"] == box
                    body = capture("opaque-body").getpixel((round((box["x"] + box["width"] - 30) * float(scale)), round((box["y"] + box["height"] - 12) * float(scale))))
                    assert body == (16, 18, 21), body
                    # Outside clicks, Escape and opening another shell panel leave settings alive.
                    ipc.move_cursor(4, 4)
                    ipc.pointer_button(272, True)
                    ipc.pointer_button(272, False)
                    ipc.key_down_up(1)
                    assert ipc.get_shell_state()["control_center"]["state"] == "open"
                    ipc.action('open_start_menu')
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    assert ipc.get_shell_state()["control_center"]["state"] == "open"
                    click(named("Settings", "start_menu"), "start_menu")
                    ipc.wait_for("menu_closed", timeout_ms=5000)
                    ui.wait_settled("control_center")
                    # Drag by the window titlebar and preserve the position across page changes.
                    ipc.move_cursor(box["x"] + 120, box["y"] - 12)
                    ipc.pointer_button(272, True)
                    ipc.move_cursor(box["x"] + 200, box["y"] + 48)
                    ipc.pointer_button(272, False)
                    ipc.wait_for_frame()
                    moved = ipc.get_shell_state()["control_center"]["box"]
                    assert moved["x"] == box["x"] + 80 and moved["y"] == box["y"] + 60, (box, moved)
                    page("Input")
                    assert ipc.get_shell_state()["control_center"]["box"] == moved
                    page("General")
                    # Return to the initial position for the remaining pixel checks.
                    ipc.move_cursor(moved["x"] + 120, moved["y"] - 12)
                    ipc.pointer_button(272, True)
                    ipc.move_cursor(box["x"] + 120, box["y"] - 12)
                    ipc.pointer_button(272, False)
                    ipc.wait_for_frame()
                    assert ipc.get_shell_state()["control_center"]["box"] == box
                    # Minimize and restore like any window.
                    ipc.minimize(settings_window()["id"])
                    wait(lambda: ipc.get_shell_state()["control_center"]["state"] == "minimized", "minimized")
                    ipc.open_control_center()
                    wait(lambda: ipc.get_shell_state()["control_center"]["state"] == "open", "restored")
                    ui.wait_settled("control_center")
                    assert ipc.get_shell_state()["control_center"]["box"] == box
                    assert settings_window()["is_focused"]
                    sliders = [w for w in widgets() if w["role"] == "slider"]
                    assert len(sliders) == 2 and all(w["box"]["width"] > 300 and w["box"]["height"] >= 20 for w in sliders)
                    click(sliders[0], fraction=.78)
                    wait(lambda: abs(ipc.action('get_audio_state')["master_volume"] - .8) < .01, "master volume changed")
                    click([w for w in widgets() if w["role"] == "slider"][1], fraction=.6)
                    wait(lambda: (tmp / "brightness").exists(), "absolute brightness applied")
                    assert int((tmp / "brightness").read_text()) in (60, 61)
                    ipc.wait_for_frame()
                    capture("general")

                    page("Input")
                    assert any(w["label"] == "Natural scroll" for w in widgets())
                    click(next(w for w in widgets() if w["role"] == "toggle"))
                    capture("input")
                    page("Displays")
                    assert any(w["label"] == "Resolution" for w in widgets())
                    assert not any(w["label"] == "Duplicate" for w in widgets())
                    # Headless cannot run variable refresh: the row says so
                    # instead of offering Off/Automatic/Always.
                    assert any(w["label"] == "Variable refresh rate" for w in widgets())
                    assert any(w["label"] == "Not supported by this display" for w in widgets())
                    assert not any(w.get("name") == "adaptive_sync" for w in widgets())
                    # Nor HDR: the HDR card says so, with no switch.
                    assert any(w["label"] == "HDR" for w in widgets())
                    assert not any(w.get("name") in ("hdr", "sdr_white") for w in widgets())
                    ui.open_disclosure("display_advanced")
                    assert ui.scroll_into_view("renderer_auto")["checked"]
                    radio = ui.scroll_into_view("renderer_gles2")
                    assert radio["role"] == "radio" and not radio["checked"]
                    active = ipc.get_runtime()["renderer"]

                    def check_active_renderer_label():
                        labels = [w for w in widgets() if w.get("name") == "active_label"]
                        assert len(labels) == 1, labels
                        assert labels[0]["label"] == "(in use)", labels
                        assert labels[0]["path"].split("/")[-2:] == [f"renderer_{active}", "active_label"], labels

                    check_active_renderer_label()
                    ui.panel_click("control_center", radio["path"])
                    wait(lambda: ipc.get_runtime()["renderer_setting"] == "gles2", "renderer setting saved")
                    # Config reload schedules the Settings tree rebuild for a later frame.
                    ui.wait_settled("control_center")
                    assert ipc.get_runtime()["renderer"] == active
                    assert ui.scroll_into_view("renderer_gles2")["checked"]
                    check_active_renderer_label()
                    ui.panel_click("control_center", ui.scroll_into_view("renderer_auto")["path"])
                    wait(lambda: ipc.get_runtime()["renderer_setting"] == "auto", "renderer reset")
                    ui.wait_settled("control_center")
                    assert ui.scroll_into_view("renderer_auto")["checked"]
                    # Tearing is off by default; the switch saves and applies it.
                    assert ui.scroll_into_view("allow_tearing")["on"] is False
                    click(ui.scroll_into_view("allow_tearing"))
                    config = tmp / "rediwm-config.toml"
                    wait(lambda: tomllib.loads(config.read_text()).get("compositor", {}).get("allow_tearing") is True, "allow_tearing saved")
                    click(ui.scroll_into_view("allow_tearing"))
                    wait(lambda: tomllib.loads(config.read_text())["compositor"]["allow_tearing"] is False, "allow_tearing cleared")
                    capture("displays")
                    page("Appearance")
                    assert not any(w["role"] == "swatch" or w.get("label") == "Accent color" for w in widgets())
                    assert any(w.get("name") == "theme" for w in widgets())
                    capture("appearance")
                    # A held scrollbar keeps working beyond the window edge.
                    def content_scroll():
                        return next(w for w in widgets() if w["role"] == "scroll_container")

                    viewport = content_scroll()["global_box"]
                    assert content_scroll()["content_size"] > viewport["height"]
                    bar_x = viewport["x"] + viewport["width"] - 7
                    bar_y = viewport["y"] + 8
                    outside_x = box["x"] - 40
                    ipc.move_cursor(bar_x, bar_y)
                    ipc.pointer_button(272, True)
                    ipc.move_cursor(outside_x, bar_y + 30)
                    first_offset = content_scroll()["scroll_offset"]
                    assert first_offset > 0, "scrollbar stopped outside Settings"
                    ipc.move_cursor(outside_x, bar_y + 60)
                    assert content_scroll()["scroll_offset"] > first_offset
                    ipc.pointer_button(272, False)
                    released_offset = content_scroll()["scroll_offset"]
                    ipc.move_cursor(bar_x, bar_y + 90)
                    assert content_scroll()["scroll_offset"] == released_offset, "scrollbar kept dragging after release"
                    page("Audio")
                    ipc.move_cursor(box["x"] + box["width"] - 80, box["y"] + box["height"] - 80)
                    ipc.scroll(0, 600)
                    ipc.wait_for_frame()
                    capture("audio-before-selection")
                    click(named("Studio"))
                    # This private server has no session manager. Verify the
                    # requested default, then publish its effective selection
                    # as a session manager would and check the live UI update.
                    def requested_default():
                        metadata = subprocess.check_output(["pw-metadata", "-n", "default"], env=audio_env, text=True)
                        return any("default.configured.audio.sink" in line and "settings_test" in line for line in metadata.splitlines())
                    wait(requested_default, "output device request")
                    subprocess.run(["pw-metadata", "0", "default.audio.sink", json.dumps({"name": "settings_test"}), "Spa:String:JSON"],
                                   env=audio_env, check=True, capture_output=True)
                    wait(lambda: "Default Sink: settings_test" in pactl("info"), "effective output device")
                    ipc.wait_for_frame()
                    capture("audio")
                    # Switching defaults externally must refresh the open panel.
                    subprocess.run(["pw-metadata", "0", "default.audio.sink", json.dumps({"name": "osd_test"}), "Spa:String:JSON"],
                                   env=audio_env, check=True, capture_output=True)
                    ipc.wait_for_frame()
                    page("General")
                    assert any(w["label"] == "Master volume" for w in widgets())
                    # Widget damage must restore the same pixels after hover.
                    ipc.move_cursor(box["x"] + 10, box["y"] + 10)
                    ui.wait_settled("control_center")
                    baseline = capture("before-hover")
                    nav = named("Audio")["box"]
                    ipc.move_cursor(box["x"] + nav["x"] + 8, box["y"] + nav["y"] + 8)
                    ipc.wait_for_frame()
                    ipc.move_cursor(box["x"] + 10, box["y"] + 10)
                    ui.wait_settled("control_center")
                    # The taskbar clock can cross a minute during this check.
                    # Compare the panel's retained pixels, not the whole output.
                    crop = tuple(round(v * float(scale)) for v in (box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"]))
                    assert ImageChops.difference(baseline.crop(crop), capture("after-hover").crop(crop)).getbbox() is None
                    close_settings()
                    ipc.action('open_appearance')
                    wait(lambda: ipc.get_shell_state()["control_center"]["category"] == "appearance", "appearance shortcut")
                    # Compositor shortcuts work while settings has the keyboard.
                    ui.wait_settled("control_center")
                    ipc.key(125, True)
                    ipc.key_down_up(16)  # Super+Q: close_window
                    ipc.key(125, False)
                    ui.wait_absent("control_center")
                    # A failed helper is an unavailable control, never a fake 0%.
                    (tmp / "fail-brightness").touch()
                    ipc.action('open_control_center')
                    wait(lambda: any(w["label"] == "No supported backlight" for w in widgets()), "backlight failure")
                    assert len([w for w in widgets() if w["role"] == "slider"]) == 1
                    close_settings()
                    ipc.action('open_start_menu')
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    click(named("Power", "start_menu"), "start_menu")
                    wait(lambda: ipc.get_shell_state().get("power_menu") is not None, "power button")
                    assert ipc.get_perf()["output_failed_commits"] == 0
                print(f"PASS: basic settings, isolated audio/backlight, menu shortcuts and repaint history at {scale}x")
            except Exception:
                log.flush()
                print((tmp / "compositor.log").read_text()[-5000:])
                raise
            finally:
                stop_process(process)
                log.close()


def unavailable_services(scale):
    """Missing audio must not read an uninitialized device-name length."""
    with tempfile.TemporaryDirectory(prefix="rediwm-settings-unavailable-") as directory:
        tmp = Path(directory)
        helper = tmp / "brightnessctl"
        helper.write_text("#!/bin/sh\nexit 1\n")
        helper.chmod(0o755)
        process, log = spawn_compositor(tmp, scale=scale, renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"), env_extra={
            "PULSE_SERVER": "unix:" + str(tmp / "no-audio"), "DBUS_SESSION_BUS_ADDRESS": "",
            "PATH": str(tmp) + os.pathsep + os.environ["PATH"],
        })
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                def audio_started():
                    try:
                        return ipc.action('get_audio_state')
                    except IPCError:
                        return None
                # Audio control starts after the first frame and waits for a
                # server: that must still read as unavailable.
                wait(audio_started, "audio manager")
                ipc.action('open_control_center')
                wait(lambda: any(w["label"] == "No supported backlight"
                                 for w in ipc.get_widget_tree("control_center")["widgets"]), "unavailable backlight")
                tree = ipc.get_widget_tree("control_center")["widgets"]
                assert any(w["label"] == "Audio unavailable" for w in tree)
                assert not any(w["role"] == "slider" for w in tree)
                ipc.key_down_up(1)
            print(f"PASS: settings without audio or backlight at {scale}x")
        finally:
            stop_process(process)
            log.close()


def default_applications(scale):
    """Installed-app choices persist and drive shortcuts and folder launches."""
    import tomllib
    with tempfile.TemporaryDirectory(prefix="rediwm-default-apps-") as directory:
        tmp = Path(directory)
        apps = tmp / "data/applications"
        apps.mkdir(parents=True)
        desktop = tmp / "Desktop"
        folder = desktop / "Folder #1"
        folder.mkdir(parents=True)
        helper = tmp / "record launch"
        helper.write_text("#!/usr/bin/python3\nimport json, sys\nfrom pathlib import Path\n"
                          f"Path({str(tmp)!r}, sys.argv[1]).write_text(json.dumps(sys.argv[2:]))\n")
        helper.chmod(0o755)
        for kind, category in (("files", "FileManager"), ("terminal", "TerminalEmulator")):
            (apps / f"test-{kind}.desktop").write_text(
                f'[Desktop Entry]\nType=Application\nName=Test {kind}\nCategories={category};\n'
                f'Exec="{helper}" {kind} --fixture %f\nMimeType=inode/directory;\n')
        (apps / "test-cli.desktop").write_text(
            '[Desktop Entry]\nType=Application\nName=CLI\nExec=echo "hello world"\nTerminal=true\n')
        env = {"XDG_DATA_HOME": str(tmp / "data"), "XDG_DATA_DIRS": str(tmp / "empty"),
               "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_CACHE_HOME": str(tmp / "cache"),
               "REDIWM_DESKTOP_DIR": str(desktop), "DBUS_SESSION_BUS_ADDRESS": "",
               "PULSE_SERVER": "unix:" + str(tmp / "no-audio")}
        association_path = tmp / "config/mimeapps.list"
        association_path.parent.mkdir(parents=True)
        association_path.write_text(
            '[Default Applications]\nx-scheme-handler/file=test-terminal.desktop;\n'
            'text/plain=test-terminal.desktop;\n'
            '[Added Associations]\nx-scheme-handler/file=test-terminal.desktop;\n')
        process, log = spawn_compositor(tmp, scale=scale, env_extra=env,
                                        config_content='[desktop]\nenabled = true\n')
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.require_renderer()
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ipc.wait_for("catalog_published", timeout_ms=10000)
                ipc.open_control_center()
                ui = UIDriver(ipc)
                ui.wait_settled("control_center")
                for kind, app in (("file_manager", "files"), ("terminal", "terminal")):
                    ui.click(ui.scroll_into_view("default_" + kind), panel="control_center")
                    ipc.key_press("Down")
                    ipc.key_press("Return")
                    def saved():
                        cfg = tomllib.loads((tmp / "rediwm-config.toml").read_text())
                        return cfg.get("compositor", {}).get("default_" + kind) == f"test-{app}.desktop"
                    wait(saved, "saved default " + kind)
                    ipc.wait_for_frame()
                association = (tmp / "config/mimeapps.list").read_text()
                assert "inode/directory=test-files.desktop" in association, association
                # Transmission opens file: URIs through GIO. A stale scheme
                # handler must not override the selected folder application.
                assert "x-scheme-handler/file=" not in association, association
                launch_env = dict(os.environ, **env)
                subprocess.run(['gio', 'open', folder.as_uri()], env=launch_env, check=True)
                wait(lambda: (tmp / "files").exists(), "file URI uses selected manager")
                assert json.loads((tmp / "files").read_text()) == ["--fixture", str(folder)]
                (tmp / "files").unlink()
                document = tmp / "sample.txt"
                document.write_text("fixture")
                subprocess.run(['gio', 'open', document.as_uri()], env=launch_env, check=True)
                wait(lambda: (tmp / "terminal").exists(), "file URI keeps document association")
                assert json.loads((tmp / "terminal").read_text()) == ["--fixture", str(document)]
                (tmp / "terminal").unlink()
                # Reapply the current choice after another app changes the association.
                association_path = tmp / "config/mimeapps.list"
                association_path.write_text(association.replace(
                    "inode/directory=test-files.desktop", "inode/directory=test-terminal.desktop"))
                ui.click(ui.scroll_into_view("default_file_manager"), panel="control_center")
                ipc.key_press("Return")
                wait(lambda: "inode/directory=test-files.desktop" in association_path.read_text(),
                     "reselecting the file manager restores the folder association")
                window = next(w for w in ipc.get_windows() if w.get("app_id") == "rediwm-settings")
                ipc.close_window(window["id"])
                ui.wait_absent("control_center")
                for key, marker in ((18, "files"), (20, "terminal")):
                    ipc.key(125, True)
                    ipc.key_down_up(key)
                    ipc.key(125, False)
                    wait(lambda: (tmp / marker).exists(), "default shortcut " + marker)
                    assert json.loads((tmp / marker).read_text()) == ["--fixture"]
                ipc.action('launch_app', {"desktop_id": "test-cli.desktop"})
                wait(lambda: json.loads((tmp / "terminal").read_text()) ==
                     ["--fixture", "-e", "echo", "hello world"], "preferred terminal wraps CLI")
                (tmp / "files").unlink()
                # The only desktop icon is the folder, in the top-right cell.
                ipc.move_cursor(1200, 60)
                for _ in range(2):
                    ipc.pointer_button(272, True)
                    ipc.pointer_button(272, False)
                    time.sleep(.08)
                wait(lambda: (tmp / "files").exists(), "folder uses selected file manager")
                assert json.loads((tmp / "files").read_text()) == ["--fixture", str(folder)]
                ipc.open_control_center()
                ui.wait_settled("control_center")
                for kind, app in (("file_manager", "files"), ("terminal", "terminal")):
                    widget = ui.find("default_" + kind, panel="control_center")
                    assert widget["selected_index"] == 1, widget
                print("PASS: default app dropdowns, persistence, folder association, shortcuts and terminal wrapping")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", default="1")
    parser.add_argument("--services-only", action="store_true")
    args = parser.parse_args()
    systemd_services(args.scale)
    if args.services_only:
        raise SystemExit(0)
    default_applications(args.scale)
    run(args.scale)
    unavailable_services(args.scale)
