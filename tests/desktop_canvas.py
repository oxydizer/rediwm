#!/usr/bin/env python3
"""Canvas fit zoom, Settings persistence, edge panning and its rendered cue."""
from pathlib import Path
import os
import tempfile
import time

from PIL import Image, ImageChops
from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-canvas-") as directory:
        tmp = Path(directory)
        path = tmp / "rediwm-config.toml"
        original = ('# keep me\n[input]\npan_speed = 1.0\n[theme]\nshell_accent = "rgba(255,0,217,1)"\n'
                    '[compositor]\nxwayland = false\ndesktop_switch_ms = 100\nmini_map_enabled = false\n')
        process, log = spawn_compositor(
            tmp, config_content=original, scale=os.getenv("REDIWM_TEST_SCALE", "1"),
            outputs=os.getenv("REDIWM_TEST_OUTPUTS", "1"),
            env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp / "cache"),
                       "XDG_CONFIG_HOME": str(tmp / "config")})
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                outputs = sorted(ipc.get_outputs(), key=lambda o: o["x"])
                left, right = outputs[0], outputs[-1]
                width = right["x"] + right["logical_width"] - left["x"]
                height = right["logical_height"]
                edge = right["logical_width"] - 1
                middle = height // 2

                def camera():
                    return ipc.action("get_camera")

                def move(x, y=middle, output=right):
                    ipc.move_cursor(x, y, output["name"])

                def bounds_match(floor):
                    state = camera()
                    return all(abs(state[key] - dimension * (1 / floor - 1) / 2) <= 1
                               for key, dimension in (("max_x", width), ("max_y", height)))

                def wait(check, message):
                    wait_for(check, message, timeout=5)

                def chord(key):
                    ipc.key(125, True)
                    ipc.key_press(key)
                    ipc.key(125, False)

                assert bounds_match(.60), camera()
                move(edge // 2)
                if len(outputs) > 1:
                    for output, x in ((left, left["logical_width"] - 1), (right, 0)):
                        move(x, output=output)
                        time.sleep(.2)
                        assert camera()["x"] == 0, "monitor seam panned"

                def capture():
                    shot = tmp / "edge.png"
                    shot.unlink(missing_ok=True)
                    ipc.screenshot(output=right["name"], path=str(shot))
                    with Image.open(shot) as image:
                        return image.convert("RGB")

                def crop(box):
                    return capture().crop(tuple(round(v * right["scale"]) for v in box))

                # Count accent pixels independently of the cursor or wallpaper.
                def is_accent(rgb):
                    r, g, b = rgb
                    return r > 130 and b > 110 and g < r / 2

                def chevrons():
                    pixels = crop((edge - 47, middle - 23, edge - 2, middle + 23)).tobytes()
                    return {i for i in range(0, len(pixels), 3) if is_accent(pixels[i:i+3])}

                def boundary():
                    return crop((edge + 1 - 40, middle - 110, edge + 1, middle - 60)).getchannel("B")
                clock = int(time.monotonic() * 1000)
                def tick(dt):
                    nonlocal clock
                    clock += dt
                    ipc.action("set_anim_time", {"ms": clock})
                    ipc.wait_for_frame(output=right["name"])

                tick(0)
                # The corner draws one diagonal trail. Check its ink runs
                # toward the corner and the camera travels on both axes.
                if len(outputs) == 1:
                    for dx, dy in ((1, 1), (-1, -1), (1, -1), (-1, 1)):
                        x, y = (edge if dx > 0 else 0), (height - 1 if dy > 0 else 0)
                        region = (max(0, x - 50), max(0, y - 50), min(edge + 1, x + 51), min(height, y + 51))
                        before = camera()
                        move(x, y)
                        tick(32)
                        after = camera()
                        assert dx * (after["x"] - before["x"]) == dy * (after["y"] - before["y"]) > 0
                        assert ipc.get_input_state()["cursor_source"] == "hidden", "pointer visible over corner cue"
                        image = crop(region)
                        ink = [(px, py) for py in range(image.height) for px in range(image.width)
                               if is_accent(image.getpixel((px, py)))]
                        assert len(ink) > 20, (dx, dy)
                        mean_x, mean_y = (sum(point[i] for point in ink) / len(ink) for i in (0, 1))
                        covariance = sum((px - mean_x) * (py - mean_y) for px, py in ink)
                        spread = sum((px - mean_x)**2 + (py - mean_y)**2 for px, py in ink)
                        assert dx * dy * covariance > 0.12 * spread, (dx, dy, covariance, spread)
                        move(edge // 2)
                assert not chevrons() and ipc.get_input_state()["cursor_source"] != "hidden"
                move(edge)
                tick(32)
                first = chevrons()
                assert len(first) > 20 and camera()["x"] == round(2080 * .032), (len(first), camera())
                tick(130)
                assert first != chevrons(), "chevrons did not animate"
                ipc.pointer_button(272, True)
                held = camera()
                move(edge - 5)
                move(edge)
                tick(100)
                assert camera() == held and not chevrons(), "left drag started a pan"
                ipc.pointer_button(272, False)
                move(edge - 2)
                move(edge)
                tick(32)
                assert camera()["x"] > held["x"]
                move(edge - 2)
                stopped = camera()
                # At 100% zoom the lines are 200 logical pixels apart. Sample
                # across two cells away from the shell, first in motion and
                # then at the same camera position after the grid fades.
                first_x = 200 + (-stopped["x"] - right["x"]) % 200
                region = (first_x - 3, 143, first_x + 207, 146)
                moving_grid = crop(region)
                tick(100)
                assert camera() == stopped and not chevrons()
                fading_grid = crop(region)
                tick(200)
                idle_grid = crop(region)
                def grid_peaks(image):
                    delta = ImageChops.difference(image, idle_grid)
                    return [max(delta.getpixel((x, delta.height // 2))) for x in range(delta.width)]
                peaks = grid_peaks(moving_grid)
                dimmed = grid_peaks(fading_grid)
                for at in (3, 203):
                    px = round(at * right["scale"])
                    assert max(peaks[px-2:px+3]) > max(dimmed[px-2:px+3]) > 0, (at, peaks)
                assert max(peaks[10:round(190 * right["scale"])]) == 0, "grid filled the cell interior"
                # Hit the canvas limit on a known frame, then keep the pointer
                # on the same edge. Moving along it must not restart the fade.
                move(edge)
                steps = round((stopped["max_x"] - stopped["x"]) / 104) + 1
                for _ in range(steps):
                    tick(50)
                at_limit = camera()
                assert abs(at_limit["x"] - at_limit["max_x"]) <= 1, at_limit
                assert ipc.get_input_state()["cursor_source"] != "hidden", "pointer stayed hidden at the canvas limit"
                peak = boundary()
                tick(350)
                halfway = boundary()
                move(edge, middle + 8)
                tick(750)
                background = boundary()
                assert camera() == at_limit and not chevrons()

                def brightness(image, inset):
                    x = image.width - 1 - round(inset * right["scale"])
                    return [image.getpixel((x, y)) - background.getpixel((x, y)) for y in range(image.height)]

                # Strong rim, alternating diagonal ink, and a soft inner edge.
                rim = brightness(peak, 0)
                bands = brightness(peak, 5)
                inner = brightness(peak, 21)
                assert min(rim) > max(inner) + 30
                assert max(bands) - min(bands) > 12
                assert sum(rim) > sum(brightness(halfway, 0)) > 0
                assert max(map(abs, brightness(peak, 31))) <= 2
                move(edge - 3)
                move(edge)
                tick(20)
                assert sum(brightness(boundary(), 0)) > 0, "re-entering a blocked edge gave no feedback"
                move(edge // 2)
                assert max(map(abs, brightness(boundary(), 0))) <= 2
                ipc.action("set_anim_time", {"ms": None})
                move(edge // 2, 0)
                wait(lambda: camera()["y"] < -20, "top edge did not pan")
                move(edge // 2, height - 1)
                wait(lambda: camera()["y"] > 20, "bottom edge did not pan")
                move(0, output=left)
                wait(lambda: camera()["x"] < 0, "left edge did not pan")
                move(edge // 2)
                ipc.action("set_zoom", {"percent": 60})
                wait(lambda: abs(camera()["x"] + width / 3) <= 1, "whole canvas did not fit")
                wait(lambda: all(a["settled"] for a in ipc.action("get_animations")
                                 if a["site"].startswith("camera.")), "zoom did not settle")
                move(edge)
                fitted = camera()
                time.sleep(.2)
                assert camera() == fitted, (fitted, camera())
                move(edge // 2, output=left)
                ipc.action("reset_camera")
                wait(lambda: camera()["x"] == 0 and camera()["zoom_percent"] == 100, "reset did not settle")
                chord("Right")
                wait(lambda: abs(camera()["x"] - camera()["max_x"]) <= 1, "keyboard pan did not reach edge")
                ipc.action("reset_camera")
                wait(lambda: camera()["x"] == 0, "reset did not return home")

                move(500, 320, left)
                ipc.key(125, True)
                ipc.key(56, True)
                move(450, 320, left)
                move(410, 320, left)
                ipc.key(56, False)
                ipc.key(125, False)
                released = camera()
                time.sleep(.3)
                assert camera()["x"] == released["x"], "manual pan continued after release"
                ipc.action("reset_camera")
                wait(lambda: camera()["x"] == 0, "manual pan reset")
                ipc.action("open_control_center")
                def widgets():
                    return ipc.get_widget_tree("control_center")["widgets"]
                desktop = wait_for(lambda: next((w for w in widgets() if w["label"] == "Desktop"), None), "Desktop page")
                box = desktop["global_box"]
                ipc.click_at(round(box["x"] + box["width"]/2), round(box["y"] + box["height"]/2), output=left["name"])
                def reveal(name):
                    for _ in range(20):
                        widget = next(w for w in widgets() if w.get("name") == name)
                        if widget["visible"] and not widget["clipped"]:
                            return widget
                        panel = ipc.get_shell_state()["control_center"]["box"]
                        y = round(panel["y"] + panel["height"]/2)
                        ipc.move_cursor(round(panel["x"] + panel["width"] - 90), y, left["name"])
                        ipc.scroll(0, 100 if widget["global_box"]["y"] > y else -100)
                        time.sleep(.08)
                    raise AssertionError(f"{name} outside the Settings viewport")

                wait(lambda: any(w.get("name") == "camera_zoom_min" for w in widgets()), "minimum zoom stepper")
                box = reveal("camera_zoom_min")["global_box"]
                ipc.click_at(round(box["x"] + box["width"] - 8), round(box["y"] + box["height"]/2), output=left["name"])
                wait(lambda: bounds_match(.61), "Settings did not apply 61%")
                speed = reveal("canvas_edge_scroll_speed")
                assert speed["selected_index"] == 1, "expected Normal by default"
                box = speed["global_box"]
                ipc.click_at(round(box["x"] + box["width"] * 5/6), round(box["y"] + box["height"]/2), output=left["name"])
                wait(lambda: 'canvas_edge_scroll_speed = "fast"' in path.read_text(), "Fast preset save")
                grid = reveal("canvas_scroll_grid")
                assert grid["checked"], "scroll grid should default on"
                box = grid["global_box"]
                ipc.click_at(round(box["x"] + 10), round(box["y"] + box["height"]/2), output=left["name"])
                wait(lambda: "canvas_scroll_grid = false" in path.read_text(), "scroll grid preference save")
                for enabled in (False, True):
                    toggle = reveal("desktop_icons_fixed")
                    assert toggle["checked"] is not enabled
                    box = toggle["global_box"]
                    ipc.click_at(round(box["x"] + box["width"]/2), round(box["y"] + box["height"]/2), output=left["name"])
                    wait(lambda: f"desktop_icons_fixed = {str(enabled).lower()}" in path.read_text(), f"icon setting {enabled}")
                ui = UIDriver(ipc)
                ui.click("Input", panel="control_center")
                ui.wait_settled("control_center")
                pan_toggle = ui.scroll_into_view("canvas_three_finger_pan")
                assert pan_toggle["checked"], "three-finger pan should default on"
                ui.click(pan_toggle, panel="control_center")
                wait(lambda: "canvas_three_finger_pan = false" in path.read_text(), "three-finger pan preference save")
                saved = path.read_text()
                assert "camera_zoom_min = 0.61" in saved and "# keep me" in saved
                ipc.close_panel("control_center")
                ipc.reload_config()
                move(edge // 2)
                baseline = camera()
                ipc.action("swipe", {"phase": "begin", "fingers": 3})
                ipc.action("swipe", {"phase": "update", "dx": -40, "dy": -30})
                ipc.action("swipe", {"phase": "end"})
                assert camera() == baseline, "disabled three-finger swipe panned the Canvas"
                # Measure the same 50 ms of real camera motion for each saved preset.
                for preset, distance in (("fast", 208), ("slow", 52)):
                    if preset == "slow":
                        path.write_text(saved.replace('canvas_edge_scroll_speed = "fast"', 'canvas_edge_scroll_speed = "slow"'))
                    ipc.reload_config()
                    clock = int(time.monotonic() * 1000)
                    tick(0)
                    start = camera()["x"]
                    move(edge)
                    tick(50)
                    assert camera()["x"] - start == distance, (preset, start, camera())
                    without_grid = crop(region)
                    move(edge // 2)
                    tick(300)
                    assert ImageChops.difference(crop(region), without_grid).getbbox() is None, "disabled grid drew during scroll"
                    ipc.action("set_anim_time", {"ms": None})
                ipc.action("set_zoom", {"percent": 61})
                wait(lambda: camera()["zoom_percent"] == 61, "custom floor unavailable")
                path.write_text(saved.replace("camera_zoom_min = 0.61", "camera_zoom_min = 1.0"))
                ipc.reload_config()
                wait(lambda: bounds_match(1) and camera()["zoom_percent"] == 100, "live floor change")
                move(edge)
                time.sleep(.2)
                assert camera()["x"] == camera()["y"] == 0
                print("PASS: canvas fit, scroll grid and speeds, corner chevrons and cursor, boundary fade, three-finger pan opt-out, Settings and reload")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
