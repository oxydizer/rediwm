#!/usr/bin/env python3
"""Check XDG popup placement and visible bounds on a transformed Canvas."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

from PIL import Image, ImageChops

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process

APP_ID = "rediwm.zoom-fixture"
POPUP_Y = 40
POPUP_SIZE = (100, 60)
POPUP_CONFIGURE = re.compile(r"^popup (-?\d+) (-?\d+) (\d+) (\d+)", re.M)


def popup_raster(ipc, output, path):
    path.unlink(missing_ok=True)
    ipc.wait_for_frame(output=output)
    ipc.screenshot(path=str(path), output=output)
    with Image.open(path) as capture:
        red, green, blue = capture.convert("RGB").split()
        # The fixture paints the popup yellow. The wallpaper and toplevel
        # are different colors, so only the popup contributes to this mask.
        yellow = ImageChops.multiply(
            red.point(lambda value: 255 if value > 248 else 0),
            green.point(lambda value: 255 if value > 248 else 0),
        )
        marker = ImageChops.multiply(yellow, blue.point(lambda value: 255 if value < 6 else 0))
        bounds = marker.getbbox()
        return (bounds, capture.size) if bounds else None


def run_case(client_binary, name, *, zoom, pan_fraction, popup_at, expect_slide):
    with tempfile.TemporaryDirectory(prefix="rediwm-popup-test-") as directory:
        tmp = Path(directory)
        wallpaper = tmp / "wallpaper.png"
        Image.new("RGB", (8, 8), "black").save(wallpaper)
        config = f"""[compositor]
desktop_mode = "canvas"
camera_zoom_min = 0.25
focus_zoom = "keep"
xwayland = false
wallpaper = "{wallpaper}"
[desktop]
enabled = false
[input]
pan_speed = 1.0
[animations]
enabled = false
"""
        private = {key: str(tmp / key) for key in (
            "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME"
        )}
        private["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={tmp}/no-session-bus"
        compositor, log = spawn_compositor(
            tmp, config_content=config, scale=os.environ.get("REDIWM_TEST_SCALE", "1"), env_extra=private
        )
        client = None
        client_log = tmp / "client.log"
        try:
            with IPCClient(tmp) as ipc:
                ipc.require_renderer()
                status = ipc.get_config()
                assert status["last_reload_result"] == "ok", (name, status)
                ipc.wait_for("wallpaper_presented")
                display = next(path.name for path in tmp.glob("wayland-*") if not path.name.endswith(".lock"))
                with client_log.open("w") as out:
                    client = subprocess.Popen([str(client_binary)], stdout=out, stderr=out, env={
                        **os.environ, **private, "XDG_RUNTIME_DIR": str(tmp), "WAYLAND_DISPLAY": display,
                        "REDIWM_TEST_POPUP_SLIDE": "1", "REDIWM_TEST_POPUP_AT": f"{popup_at},{POPUP_Y}",
                        "REDIWM_TEST_DECORATION": "server",
                    })

                ipc.wait_for("window_mapped", app_id=APP_ID)
                window, = ipc.get_windows()
                window_id = window["id"]
                output, = ipc.get_outputs()
                logical_width, logical_height = output["logical_width"], output["logical_height"]
                window_size = (520, 330) if expect_slide else (400, 260)
                ipc.action("set_window_size", {"id": window_id, "width": window_size[0], "height": window_size[1]})
                ipc.wait_for("window_geometry_settled", window_id=window_id)

                ipc.action("reset_camera")
                initial = ipc.query("get_camera")
                assert (initial["zoom_percent"], initial["x"], initial["y"]) == (100, 0, 0), (name, initial)

                # These are spatial probes. The zoom anchor stays clear of
                # the output edge so edge panning cannot affect the camera.
                factor = zoom / 100
                expected_x = expected_y = 0
                if zoom != 100:
                    anchor = 80
                    ipc.move_cursor(anchor, anchor)
                    ipc.action("set_zoom", {"percent": zoom})
                    expected_x = expected_y = anchor - anchor / factor
                if pan_fraction:
                    pan = round(logical_width * pan_fraction)
                    start = round(logical_width * 0.94)
                    ipc.move_cursor(start, logical_height // 2)
                    ipc.key(125, True)
                    ipc.key(56, True)
                    try:
                        ipc.move_cursor(start - pan, logical_height // 2)
                    finally:
                        ipc.key(56, False)
                        ipc.key(125, False)
                    expected_x = pan
                camera = ipc.query("get_camera")
                assert camera["zoom_percent"] == zoom, (name, zoom, camera)
                assert abs(camera["x"] - expected_x) <= 1 and abs(camera["y"] - expected_y) <= 1, (
                    name, (expected_x, expected_y), camera
                )

                target_x = logical_width - 425 * factor if expect_slide else logical_width / 3
                ipc.action("move_window_to", {
                    "id": window_id, "x": round(camera["x"] + target_x / factor),
                    "y": round(camera["y"] + logical_height / (6 * factor)),
                })
                ipc.wait_for("window_geometry_settled", window_id=window_id)
                assert ipc.query("get_camera") == camera, f"{name}: the prepared camera moved"
                debug = ipc.get_window_debug(window_id)
                frame, content = debug["chrome_box"], debug["client_box"]
                scale = debug["effective_zoom"]
                assert (content["width"], content["height"]) == window_size, (name, content, window_size)
                assert abs(scale - factor) < 0.001, (name, scale, factor)
                client_x = (frame["x"] - camera["x"] - output["x"]) * factor + (content["x"] - frame["x"]) * scale
                client_y = (frame["y"] - camera["y"] - output["y"]) * factor + (content["y"] - frame["y"]) * scale
                requested_right = client_x + (popup_at + POPUP_SIZE[0]) * scale
                assert (requested_right > logical_width) == expect_slide, (name, requested_right, output)

                ipc.click_at(round(client_x + 200 * scale), round(client_y + 180 * scale), button=273)
                match = wait_for(
                    lambda: POPUP_CONFIGURE.search(client_log.read_text()), f"{name}: popup did not configure"
                )
                x, y, width, height = map(int, match.groups())
                assert (y, width, height) == (POPUP_Y, *POPUP_SIZE), (name, match.groups())
                left, top = client_x + x * scale, client_y + y * scale
                right, bottom = left + width * scale, top + height * scale
                if expect_slide:
                    assert x < popup_at and abs(right - logical_width) <= 2, (name, x, right, output)
                else:
                    assert x == popup_at, (name, x, popup_at)

                observed, (pixel_width, pixel_height) = wait_for(
                    lambda: popup_raster(ipc, output["name"], tmp / "popup.png"),
                    f"{name}: no yellow popup pixels reached the output",
                )
                density_x, density_y = pixel_width / logical_width, pixel_height / logical_height
                expected = tuple(round(value * density) for value, density in zip(
                    (left, top, right, bottom), (density_x, density_y, density_x, density_y)
                ))
                assert all(abs(actual - want) <= 2 for actual, want in zip(observed, expected)), (
                    name, observed, expected, match.groups(), camera
                )
                if expect_slide:
                    assert observed[2] >= pixel_width - 1, (name, observed, pixel_width)
                print(f"PASS: {name}, {window_size[0]}×{window_size[1]} client, popup pixels {observed}")
        except Exception:
            if client_log.exists():
                print(client_log.read_text()[-2000:])
            raise
        finally:
            if client is not None:
                stop_process(client)
            stop_process(compositor)
            log.close()


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-popup-client-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        run_case(tmp / "client", "zoomed", zoom=55, pan_fraction=0, popup_at=50, expect_slide=False)
        run_case(tmp / "client", "zoomed edge", zoom=55, pan_fraction=0, popup_at=390, expect_slide=True)
        run_case(tmp / "client", "panned", zoom=100, pan_fraction=0.85, popup_at=50, expect_slide=False)
        run_case(tmp / "client", "panned edge", zoom=100, pan_fraction=0.4, popup_at=390, expect_slide=True)


if __name__ == "__main__":
    run()
