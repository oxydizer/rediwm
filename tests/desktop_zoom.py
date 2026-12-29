#!/usr/bin/env python3
"""Run after zig build. Requires cc, wayland-scanner, Pillow, and a headless renderer.
Set REDIWM_TEST_RENDERER=gles2 for GPU integration.
Creates its own Wayland runtime and clients; never connects to the host desktop.
"""
from wayland_test_socket import wayland_display_name
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

from ipc_client import IPCClient, spawn_compositor, stop_process

ROOT = Path(__file__).resolve().parents[1]


def wait_for(check, message, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = check()
        if result:
            return result
        time.sleep(.03)
    raise AssertionError(message)


def build_client(tmp, *, modal_confirmation=False):
    protocol_dir = subprocess.check_output(["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip()
    protocol = Path(protocol_dir) / "stable/xdg-shell/xdg-shell.xml"
    for mode, target in [("client-header", "xdg-shell-client-protocol.h"), ("private-code", "xdg-shell-protocol.c")]:
        subprocess.run(["wayland-scanner", mode, str(protocol), str(tmp / target)], check=True)
    decoration_protocol = Path(protocol_dir) / "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml"
    for mode, target in [("client-header", "xdg-decoration-client-protocol.h"), ("private-code", "xdg-decoration-protocol.c")]:
        subprocess.run(["wayland-scanner", mode, str(decoration_protocol), str(tmp / target)], check=True)
    extra = []
    if modal_confirmation:
        dialog = Path(protocol_dir) / "staging/xdg-dialog/xdg-dialog-v1.xml"
        for mode, target in [("client-header", "xdg-dialog.h"), ("private-code", "xdg-dialog.c")]:
            subprocess.run(["wayland-scanner", mode, str(dialog), str(tmp / target)], check=True)
        extra = ["-DTEST_MODAL_CONFIRMATION", str(tmp / "xdg-dialog.c")]
    subprocess.run(["cc", "-Wall", "-Wextra", f"-I{tmp}", *extra, str(ROOT / "tests/zoom_client.c"), str(tmp / "xdg-shell-protocol.c"), str(tmp / "xdg-decoration-protocol.c"), "-lwayland-client", "-o", str(tmp / "client")], check=True)


def run():
    from PIL import Image, ImageChops

    with tempfile.TemporaryDirectory(prefix="rediwm-zoom-test-") as tmp:
        tmp = Path(tmp)
        build_client(tmp)
        wallpaper = tmp / "wallpaper.png"
        Image.new("RGB", (8, 8), "black").save(wallpaper)
        config = f"""[compositor]
desktop_mode = "canvas"
camera_zoom_min = 0.25
inactive_dim = false
xwayland = false
wallpaper = "{wallpaper}"
taskbar_items = ["left:start", "left:windows", "-right:capture", "-right:tray", "-right:transfers", "-right:notifications", "-right:battery", "-right:wifi", "-right:wired", "-right:desktop_mode", "-right:input_source", "-right:volume", "-right:clock", "-right:power"]
taskbar_material_enabled = false
popup_material_animated = false
[desktop]
enabled = false
[input]
pan_speed = 1.0
[animations.taskbar_hover]
off = true
[animations.taskbar_press]
off = true
[animations.start_button]
off = true
"""
        private = {key: str(tmp / key) for key in (
            "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"
        )}
        private["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={tmp}/no-session-bus"
        compositor, log = spawn_compositor(
            tmp, config_content=config, env_extra=private,
            scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
            outputs=os.environ.get("REDIWM_TEST_OUTPUTS", "1"),
        )
        client_log = tmp / "client.log"
        client = None
        other_client = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.require_renderer()
                status = ipc.get_config()
                assert status["last_reload_result"] == "ok", status
                ipc.wait_for("wallpaper_presented")
                action = ipc.action
                windows = ipc.get_windows
                output = ipc.get_outputs()[0]

                def geometry():
                    return [(w["id"], w["x"], w["y"], w["width"], w["height"]) for w in windows()]

                def screenshot(name):
                    path = tmp / (name + ".png")
                    path.unlink(missing_ok=True)
                    ipc.wait_for_frame(output=output["name"])
                    ipc.screenshot(path=str(path), output=output["name"])
                    with Image.open(path) as image:
                        return image.convert("RGB")

                def pointer(x, y):
                    ipc.move_cursor(round(x), round(y))

                key = ipc.key
                button = ipc.pointer_button

                def camera():
                    return ipc.query("get_camera")

                def animations():
                    return ipc.query("get_animations")

                def camera_busy():
                    return any(
                        str(item.get("site", "")).startswith("camera.") and not item.get("settled")
                        for item in animations()
                    )

                def wait_camera():
                    wait_for(lambda: not camera_busy(), "camera animation did not settle")

                def wait_window_zoom():
                    wait_for(lambda: not any(a["site"] == f"window.{win['id']}.zoom" and not a["settled"] for a in animations()), "window zoom did not settle")

                def project(x, y):
                    c = camera()
                    return ((x-c["x"])*c["zoom_percent"]/100, (y-c["y"])*c["zoom_percent"]/100)

                empty_output = screenshot("empty-output")
                display = wayland_display_name(tmp)
                env = dict(os.environ, **private, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                           REDIWM_TEST_DECORATION="server")
                env.pop("REDIWM_SOCKET", None)
                with client_log.open("w") as out:
                    client = subprocess.Popen([str(tmp / "client")], env=env, stdout=out, stderr=out)
                win = wait_for(lambda: next((w for w in windows() if w["app_id"] == "rediwm.zoom-fixture"), None), "fixture did not map")
                wait_for(lambda: client_log.exists() and "frame 8" in client_log.read_text(), "frame callbacks not delivered")
                # Per-window zoom uses the same levels without changing client
                # dimensions, the desktop camera, or a second window.
                other_client = subprocess.Popen([str(tmp / "client"), "--app-id", "rediwm.zoom-peer"],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                other = wait_for(lambda: next((w for w in windows() if w["id"] != win["id"]), None), "second fixture did not map")
                action('move_window_to', {"id": other["id"], "x": 800, "y": 300})
                other_before = next(w for w in windows() if w["id"] == other["id"])

                def current_window():
                    return next(w for w in windows() if w["id"] == win["id"])

                def window_point(x, y):
                    w = current_window()
                    z = w["zoom_percent"] / 100 * camera()["zoom_percent"] / 100
                    ox, oy = project(w["x"], w["y"])
                    return ox + x*z, oy + y*z

                def widget_box(panel, path):
                    tree = ipc.get_widget_tree(panel)["widgets"]
                    matches = [node for node in tree if node["path"] == path]
                    assert len(matches) == 1 and matches[0]["visible"] and not matches[0]["clipped"], (
                        f"expected one visible {path} widget", matches
                    )
                    box = matches[0]["global_box"]
                    assert box["width"] > 0 and box["height"] > 0, (path, box)
                    return box

                def titlebar_point():
                    panel = f"window/{win['id']}"
                    box = widget_box(panel, f"{panel}/titlebar")
                    # The window widget tree uses world coordinates.
                    return project(box["x"] + box["width"] / 4, box["y"] + box["height"] / 2)

                def wait_geometry():
                    ipc.wait_for("window_geometry_settled", window_id=win["id"])

                wait_geometry()
                pointer(*window_point(200, 220))
                ipc.wait_for_frame()
                camera_before = camera()
                configures_before = client_log.read_text().count("configure ")
                axis_before = client_log.read_text().count("axis ")
                # Plain wheel in client content remains ordinary scrolling.
                action('scroll', {"dx": 0, "dy": 40})
                wait_for(lambda: client_log.read_text().count("axis ") > axis_before, "ordinary client scrolling was swallowed")
                axis_before = client_log.read_text().count("axis ")
                key(56, True)
                for dy, percent in [(40,85),(40,70),(40,55),(40,55),(-40,70),(-40,85),(-40,100),(-40,100)]:
                    action('scroll', {"dx": 0, "dy": dy})
                    w = current_window()
                    assert w["zoom_percent"] == percent, w
                    assert (w["width"], w["height"]) == (win["width"], win["height"])
                    assert camera() == camera_before, "window wheel changed desktop camera"
                    unchanged = next(w for w in windows() if w["id"] == other["id"])
                    assert all(unchanged[k] == other_before[k] for k in ("x", "y", "width", "height", "zoom_percent")), unchanged
                key(56, False)
                assert client_log.read_text().count("axis ") == axis_before, "Alt wheel leaked to client"
                assert client_log.read_text().count("configure ") == configures_before, "window zoom reconfigured client"
                # Super+Alt wheel over a window zooms the whole desktop instead.
                key(125, True)
                key(56, True)
                for dy, percent in [(40, 85), (-40, 100)]:
                    action('scroll', {"dx": 0, "dy": dy})
                    assert camera()["zoom_percent"] == percent, "Super+Alt wheel did not zoom the desktop"
                    assert current_window()["zoom_percent"] == 100, "Super+Alt wheel zoomed the window"
                key(56, False)
                key(125, False)
                assert client_log.read_text().count("axis ") == axis_before, "Super+Alt wheel leaked to client"
                action("reset_camera")
                wait_camera()
                assert camera() == camera_before, camera()
                # Alt-wheel zoom produces a smooth animated transition over time.
                action('set_anim_time', {"ms": 1000})
                pointer(*window_point(300, 200))
                w_start = current_window()
                key(56, True)
                action('scroll', {"dx": 0, "dy": 40})
                key(56, False)
                action('wait_for_frame', {})
                assert current_window()["zoom_percent"] == 85
                action('set_anim_time', {"ms": 1080})
                action('wait_for_frame', {})
                w_mid = current_window()
                action('set_anim_time', {"ms": 1250})
                action('wait_for_frame', {})
                w_settled = current_window()
                if w_settled["x"] != w_start["x"]:
                    assert (w_start["x"] <= w_mid["x"] <= w_settled["x"]) or (w_settled["x"] <= w_mid["x"] <= w_start["x"])
                key(56, True)
                action('scroll', {"dx": 0, "dy": -40})
                key(56, False)
                action('set_anim_time', {"ms": 1500})
                action('wait_for_frame', {})
                action('set_anim_time', {"ms": None})
                assert current_window()["zoom_percent"] == 100
                # Plain titlebar wheel also zooms; horizontal wheel does not.
                pointer(*titlebar_point())
                action('scroll', {"dx": 40, "dy": 0})
                assert current_window()["zoom_percent"] == 100
                for percent in (85,70,55):
                    action('scroll', {"dx": 0, "dy": 40})
                    assert current_window()["zoom_percent"] == percent
                    assert camera() == camera_before
                wait_window_zoom()
                # Camera and window zoom multiply, without changing world geometry.
                world_before = geometry()
                pointer(80, 80)
                action('set_zoom', {"percent": 70})
                wait_camera()
                assert geometry() == world_before, "camera zoom moved/resized windows in the world"
                frame = ipc.get_window_debug(win["id"])
                client_top = frame["titlebar_height"]
                client_left = frame["client_box"]["x"] - frame["chrome_box"]["x"]
                composed = screenshot("window-and-desktop-zoom")
                density_x = composed.width / output["logical_width"]
                density_y = composed.height / output["logical_height"]
                for name, x, y, expected_x, expected_y, color in [
                    ("main",client_left+200,client_top+180,200,180,(0,0,255)),
                    ("child",client_left+120,client_top+90,20,10,(0,255,0)),
                ]:
                    pointer(80, 80)
                    start = len(client_log.read_text())
                    px, py = window_point(x,y)
                    pointer(px,py)
                    wait_for(lambda: f"enter {name} " in client_log.read_text()[start:], "combined zoom input missing")
                    match = re.search(rf"enter {name} ([\d.]+) ([\d.]+)", client_log.read_text()[start:])
                    assert abs(float(match[1])-expected_x)<4 and abs(float(match[2])-expected_y)<4, match[0]
                    pixel = composed.getpixel((round(px*density_x),round(py*density_y)))
                    assert all(abs(a-b)<5 for a,b in zip(pixel,color)), (name,pixel)
                    button(272, True)
                    start = len(client_log.read_text())
                    pointer(*window_point(x+30, y+20))
                    wait_for(lambda: "motion " in client_log.read_text()[start:], "scaled grab motion missing")
                    motions = re.findall(r"motion (-?[\d.]+) (-?[\d.]+)", client_log.read_text()[start:])
                    actual_x, actual_y = map(float, motions[-1])
                    assert abs(actual_x-expected_x-30) < 3 and abs(actual_y-expected_y-20) < 3, (name, motions)
                    button(272, False)
                # Resetting individual zoom to 100% still respects the 55% camera.
                pointer(80, 80)
                action('set_zoom', {"percent":55})
                wait_camera()
                pointer(*titlebar_point())
                for percent in (70,85,100):
                    action('scroll', {"dx":0,"dy":-40})
                    assert current_window()["zoom_percent"] == percent
                    assert camera()["zoom_percent"] == 55
                pointer(80, 80)
                wait_window_zoom()
                full_window = screenshot("full-window-small-desktop")
                # Client pixels follow the combined scale.
                px,py = window_point(380,300)
                pixel = full_window.getpixel((round(px*density_x),round(py*density_y)))
                assert pixel == (0,0,255), ("client pixel missing at combined zoom",pixel)
                pointer(*titlebar_point())
                for percent in (85,70,55):
                    action('scroll', {"dx":0,"dy":40})
                    assert current_window()["zoom_percent"] == percent
                wait_window_zoom()
                pointer(80, 80)
                action('set_zoom', {"percent":70})
                wait_camera()
                # Moving follows camera coordinates; resizing uses the combined scale.
                previous = current_window()
                x,y = titlebar_point()
                pointer(x,y); button(272,True)
                action('scroll', {"dx":0,"dy":40})
                assert current_window()["zoom_percent"] == 55, "zoom changed during a drag"
                pointer(x+35,y+21); button(272,False)
                wait_geometry()
                w = current_window()
                assert abs(w["x"]-previous["x"]-50)<=2 and abs(w["y"]-previous["y"]-30)<=2, w
                # A point just outside each live frame corner exercises the
                # resize reach and avoids ambiguity from projected rounding.
                frame = ipc.get_window_debug(win["id"])["chrome_box"]
                x,y = window_point(frame["width"]+3,frame["height"]+3)
                pointer(x,y); button(272,True)
                grab = ipc.get_input_state()
                assert grab["grabbed_window_id"] == win["id"] and grab["resize_edges"], (frame, (x, y), grab)
                pointer(x+55*.70,y+33*.70); button(272,False)
                wait_for(lambda: current_window()["width"] >= w["width"]+97, "combined zoom resize failed")
                resized = current_window()
                assert abs(resized["height"]-w["height"]-60)<=3, resized
                assert resized["x"] == w["x"] and resized["y"] == w["y"], resized
                wait_geometry()
                # Top-left resizing keeps the opposite displayed corner fixed.
                w = current_window()
                x,y = window_point(-3,-3)
                pointer(x,y); button(272,True)
                grab = ipc.get_input_state()
                assert grab["grabbed_window_id"] == win["id"] and grab["resize_edges"], ((x, y), grab)
                pointer(x-55*.70,y-33*.70); button(272,False)
                wait_for(lambda: current_window()["width"] >= w["width"]+97, "top-left zoom resize failed")
                resized = current_window()
                assert abs(resized["height"]-w["height"]-60)<=3, resized
                assert abs(resized["x"]-w["x"]+55)<=2 and abs(resized["y"]-w["y"]+33)<=2, (w,resized)
                wait_geometry()
                action("reset_camera")
                wait_camera()
                assert current_window()["zoom_percent"] == 55, "desktop reset discarded individual zoom"
                # Restore the fixture for the existing desktop-camera checks.
                pointer(*titlebar_point())
                for percent in (70,85,100):
                    action('scroll', {"dx":0,"dy":-40})
                    assert current_window()["zoom_percent"] == percent
                wait_window_zoom()
                action('move_window_to', {"id":win["id"],"x":win["x"],"y":win["y"]})
                action('close_window', {"id":other["id"]})
                other_client.wait(timeout=5)
                wait_for(lambda: len(windows()) == 1, "second fixture not removed")
                wait_geometry()
                win = current_window()
                before = geometry()

                def taskbar_layout():
                    widgets = ipc.get_widget_tree("taskbar")["widgets"]
                    boxes = {widget["path"]: widget["global_box"] for widget in widgets if widget["visible"]}
                    required = {"taskbar", "taskbar/start", f"taskbar/window/{win['id']}"}
                    assert required <= boxes.keys(), (required, boxes)
                    return boxes

                def start_is_open():
                    return any(panel["name"] == "start_menu" and panel["open"] for panel in ipc.list_panels()["panels"])

                def check_taskbar_input():
                    box = widget_box("taskbar", "taskbar/start")
                    x = box["x"] + box["width"] // 2
                    y = box["y"] + box["height"] // 2
                    hit = ipc.hit_test(x, y)
                    assert hit["target_type"] == "taskbar" and hit["widget"] == "start_button", (box, hit)
                    ipc.click_at(x, y)
                    wait_for(start_is_open, "clicking Start did not open its menu")
                    ipc.key_down_up(1)
                    wait_for(lambda: not start_is_open(), "Escape did not dismiss Start")
                    pointer(80, 80)

                def taskbar_crop(frame, box):
                    x, y = box["x"] - output["x"], box["y"] - output["y"]
                    return frame.crop((
                        round(x * density_x), round(y * density_y),
                        round((x + box["width"]) * density_x), round((y + box["height"]) * density_y),
                    ))

                check_taskbar_input()
                normal_layout = taskbar_layout()
                normal = taskbar_crop(screenshot("taskbar-100"), normal_layout["taskbar"])
                configures = client_log.read_text().count("configure ")
                for percent in [85, 70, 55, 70, 85, 100, 55]:
                    action('set_zoom', {"percent": percent})
                    assert camera()["zoom_percent"] == percent
                    assert geometry() == before, "zoom changed world geometry"
                wait_camera()
                zoomed_layout = taskbar_layout()
                assert zoomed_layout == normal_layout, ("taskbar layout changed with camera zoom", normal_layout, zoomed_layout)

                # The zoom feedback can affect the presented crop briefly.
                # A fixed wallpaper and a taskbar without clock or tray give
                # the settled pixels an independent, exact reference.
                difference = None

                def taskbar_raster_matches():
                    nonlocal difference
                    actual = taskbar_crop(screenshot("taskbar-55"), zoomed_layout["taskbar"])
                    difference = ImageChops.difference(normal, actual).getbbox()
                    return difference is None

                try:
                    wait_for(taskbar_raster_matches, "taskbar raster did not return to its baseline", timeout=4)
                except AssertionError as error:
                    raise AssertionError(f"{error}: differing pixels {difference}, bar {zoomed_layout['taskbar']}") from error
                assert client_log.read_text().count("configure ") == configures, "zoom reconfigured the client"
                check_taskbar_input()
                assert camera()["zoom_percent"] == 55, camera()
                # Pointer mapping into a main surface and a positioned subsurface.
                for name, wx, wy, expected_x, expected_y in [
                    ("main", win["x"]+client_left+200, win["y"]+client_top+220, 200, 220),
                    ("child", win["x"]+client_left+120, win["y"]+client_top+90, 20, 10),
                ]:
                    pointer(1200, 550)
                    start = len(client_log.read_text())
                    pointer(*window_point(wx-win["x"], wy-win["y"]))
                    wait_for(lambda: f"enter {name} " in client_log.read_text()[start:], f"no pointer entry into {name}")
                    match = re.search(rf"enter {name} ([\d.]+) ([\d.]+)", client_log.read_text()[start:])
                    assert abs(float(match[1])-expected_x) < 3 and abs(float(match[2])-expected_y) < 3, match[0]
                    # Held-button motion must use the same inverse transform
                    # as entry, including for positioned child surfaces.
                    button(272, True)
                    start = len(client_log.read_text())
                    pointer(*window_point(wx-win["x"]+30, wy-win["y"]+20))
                    wait_for(lambda: "motion " in client_log.read_text()[start:], "grab motion missing")
                    motions = re.findall(r"motion (-?[\d.]+) (-?[\d.]+)", client_log.read_text()[start:])
                    actual_x, actual_y = map(float, motions[-1])
                    assert abs(actual_x-expected_x-30) < 3 and abs(actual_y-expected_y-20) < 3, (name, motions)
                    button(272, False)
                # Typing is still delivered at reduced scale.
                button(272, True); button(272, False)
                key(30, True); key(30, False)
                wait_for(lambda: "key 30 1" in client_log.read_text(), "typing was lost")
                # Alt wheel over the desktop clamps and uses all four levels.
                pointer(1200, 550)
                axis_count = client_log.read_text().count("axis ")
                key(56, True)
                for dy, percent in [(-40, 70), (-40, 85), (-40, 100), (-40, 100), (40, 85), (40, 70), (40, 55), (40, 25), (40, 25), (-40, 55)]:
                    action('scroll', {"dx": 0, "dy": dy})
                    assert camera()["zoom_percent"] == percent
                key(56, False)
                wait_camera()
                assert client_log.read_text().count("axis ") == axis_count
                assert geometry() == before
                # Super alone no longer pans by default (pan_modifier = super_alt).
                pointer(900, 450)
                key(125, True)
                previous = camera()
                pointer(955, 483)
                assert camera() == previous, "Super alone panned"
                # Super+Alt pan and middle pan retain screen-space motion at 55%.
                key(56, True)
                pointer(1010, 516)
                current = camera()
                assert abs(current["x"] - previous["x"] + 100) <= 1
                assert abs(current["y"] - previous["y"] + 60) <= 1
                action('scroll', {"dx": 0, "dy": -40})
                assert camera()["zoom_percent"] == 70
                action('scroll', {"dx": 0, "dy": 40})
                key(56, False)
                key(125, False)
                pointer(955, 483)
                button(274, True)
                previous = camera()
                pointer(900, 450)
                current = camera()
                assert abs(current["x"] - previous["x"] - 100) <= 1
                key(56, True)
                action('scroll', {"dx": 0, "dy": -40})
                assert camera()["zoom_percent"] == 55, "zoom changed during middle drag"
                key(56, False)
                button(274, False)
                assert geometry() == before
                # Create and interact with a popup while zoomed out.
                pointer(*window_point(client_left+200,client_top+180))
                button(273, True); button(273, False)
                wait_for(lambda: "popup " in client_log.read_text(), "popup did not configure")
                match = re.search(r"popup (-?\d+) (-?\d+) (\d+) (\d+)", client_log.read_text())
                popup_x, popup_y = int(match[1]), int(match[2])
                start = len(client_log.read_text())
                pointer(*window_point(client_left+popup_x+20,client_top+popup_y+20))
                wait_for(lambda: "enter popup " in client_log.read_text()[start:], "popup input was not projected")
                # Clicking inside a popup belonging to the already-focused
                # window must not re-raise/reactivate that window: real
                # GTK/Chromium menus treat their own toplevel's wl_keyboard
                # leave/enter churn as "focus left the app" and silently
                # cancel the open menu in response to the very click that
                # triggered it (World.focusSurface regression).
                click_start = len(client_log.read_text())
                button(272, True); button(272, False)
                wait_for(lambda: "button 272 1" in client_log.read_text()[click_start:], "popup click was not delivered")
                assert "configure " not in client_log.read_text()[click_start:], "clicking a popup reconfigured its own toplevel"
                # Titlebar drag delta must be divided by zoom.
                x, y = titlebar_point()
                pointer(x, y)
                button(272, True)
                pointer(x+55, y+33)
                button(272, False)
                moved = windows()[0]
                assert abs(moved["x"]-win["x"]-100) <= 2 and abs(moved["y"]-win["y"]-60) <= 2, moved
                # A finished drag must not leave the move grab behind: both pan
                # triggers refuse to start while a toplevel is grabbed, while zoom
                # never consults it and so keeps working and hides the breakage.
                pointer(900, 450)
                key(125, True)
                key(56, True)
                previous = camera()
                pointer(955, 483)
                current = camera()
                assert abs(current["x"] - previous["x"] + 100) <= 1, "Super+Alt pan stopped after a window drag"
                assert abs(current["y"] - previous["y"] + 60) <= 1, "Super+Alt pan stopped after a window drag"
                key(56, False)
                key(125, False)
                button(274, True)
                previous = camera()
                pointer(900, 450)
                current = camera()
                assert abs(current["x"] - previous["x"] - 100) <= 1, "middle pan stopped after a window drag"
                button(274, False)
                # A 100% window also respects the 55% camera during resizing.
                pointer(*window_point(moved["width"]-30,moved["height"]-30))
                key(56, True)
                button(273, True)
                x, y = window_point(moved["width"]-30,moved["height"]-30)
                pointer(x+55, y+33)
                button(273, False)
                key(56, False)
                wait_for(lambda: windows()[0]["width"] >= moved["width"]+98, "resize did not reach client")
                resized = windows()[0]
                assert abs(resized["height"] - moved["height"] - 60) <= 2, resized
                assert resized["x"] == moved["x"] and resized["y"] == moved["y"]
                wait_geometry()
                # Reset returns to 100% without moving the window back.
                after_move = geometry()
                action("reset_camera")
                wait_camera()
                assert camera()["zoom_percent"] == 100 and camera()["x"] == camera()["y"] == 0
                assert geometry() == after_move
                # Decoration controls and maximizing also honor individual zoom.
                pointer(*titlebar_point())
                for percent in (85,70,55):
                    action('scroll', {"dx":0,"dy":40})
                    assert current_window()["zoom_percent"] == percent
                wait_window_zoom()
                panel = f"window/{win['id']}"
                maximize = widget_box(panel, f"{panel}/maximize")
                pointer(*project(maximize["x"] + maximize["width"] / 2, maximize["y"] + maximize["height"] / 2))
                button(272,True); button(272,False)
                wait_for(lambda: current_window()["is_maximized"], "scaled maximize control missed")
                output = ipc.get_outputs()[0]
                wait_for(lambda: abs(current_window()["width"]*.55-output["logical_width"])<=1, "maximized window did not fill output at its zoom")
                assert abs(current_window()["height"]*.55-(output["logical_height"]-output["bottom_exclusion"]))<=1

                def check_swipe(fingers, expected_dx, expected_dy):
                    start = camera()
                    action("swipe", {"phase": "begin", "fingers": fingers})
                    action("swipe", {"phase": "update", "dx": -40, "dy": -30})
                    action("swipe", {"phase": "end"})
                    wait_camera()
                    assert (camera()["x"], camera()["y"]) == (start["x"] + expected_dx, start["y"] + expected_dy), camera()

                def set_fullscreen(enabled):
                    action("fullscreen_window", {"id": win["id"]})
                    wait_for(lambda: ipc.get_window_debug(win["id"])["fullscreen"] == enabled,
                             f"fullscreen state did not become {enabled}")
                    action("wait_for", {"condition": {"window_geometry_settled": {"id": win["id"]}}, "timeout_ms": 5000})

                def check_edge_pan(should_pan):
                    start = camera()
                    now = int(time.monotonic() * 1000)
                    action("set_anim_time", {"ms": now})
                    pointer(x, output["y"])
                    action("set_anim_time", {"ms": now + 32})
                    action("wait_for_frame", {})
                    assert (camera() != start) == should_pan, (start, camera())
                    pointer(x, y)
                    action("set_anim_time", {"ms": None})

                set_fullscreen(True)
                x = output["x"] + output["logical_width"] // 2
                y = output["y"] + output["logical_height"] // 2
                pointer(x, y)
                assert ipc.hit_test(x, y)["window_id"] == win["id"]
                check_swipe(3, 0, 0)
                check_edge_pan(False)

                # Windowed clients keep two fingers, and three pan both axes again.
                set_fullscreen(False)
                check_edge_pan(True)
                action("reset_camera")
                wait_camera()
                pointer(*window_point(200, 220))
                check_swipe(2, 0, 0)
                check_swipe(3, 40, 30)

                action('close_window', {"id": win["id"]})
                wait_for(lambda: not windows(), "window/mirror cleanup failed")

                # Keyboard undo confirms a successful camera restore and an empty history.
                def super_z():
                    key(125, True)
                    key(44, True)
                    key(44, False)
                    key(125, False)

                def undo_crop(frame):
                    width, height = frame.size
                    center = width // 2
                    bottom = height - round(output["bottom_exclusion"] * density_y)
                    # The notice is in the bottom center of the work area.
                    return frame.crop((center - round(118 * density_x), bottom - round(106 * density_y),
                                       center + round(118 * density_x), bottom - round(11 * density_y)))

                def undo_label(name):
                    return undo_crop(screenshot(name))

                action("reset_camera")
                wait_camera()
                pointer(x, y)
                baseline = undo_crop(empty_output)
                wait_for(lambda: ImageChops.difference(baseline, undo_label("undo-baseline")).getbbox() is None,
                         "camera feedback did not clear before undo")
                action("set_zoom", {"percent": 70})
                wait_camera()
                assert camera()["zoom_percent"] == 70
                super_z()
                assert camera()["zoom_percent"] == 100
                restored = undo_label("undo-restored")
                super_z()
                assert camera()["zoom_percent"] == 100
                empty = undo_label("undo-empty")
                assert ImageChops.difference(restored, empty).getbbox(), "empty undo reused the success label"
                assert ImageChops.difference(restored, baseline).getbbox(), "successful undo feedback was missing"
                assert ImageChops.difference(empty, baseline).getbbox(), "empty undo feedback was missing"
                wait_for(lambda: ImageChops.difference(baseline, undo_label("undo-cleared")).getbbox() is None,
                         "undo feedback did not clear")
                print("Undo confirmations after a restore and with an empty history passed")
                print("desktop/window zoom: levels, isolation, geometry, pixels, taskbar, configure stability, frames, input, Alt-wheel, subsurface, popup, pan, dragging, resizing, fullscreen swipe and edge-pan suppression, and cleanup passed")
        except Exception:
            print(Path(log.name).read_text()[-2500:])
            if client_log.exists():
                print(client_log.read_text()[-3000:])
            raise
        finally:
            for process in (other_client, client, compositor):
                if process is not None and process.poll() is None:
                    stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
