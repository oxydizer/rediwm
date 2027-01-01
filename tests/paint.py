#!/usr/bin/env python3
"""Paint stroke alignment, history, color sampling and PNG round-trip."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from PIL import Image, ImageChops
from files_browser import wait_for
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver


WHITE = (255, 255, 255)
RED = (180, 35, 55)  # Paint's swatch_4


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-paint-") as directory:
        tmp = Path(directory)
        env = dict(HOME=directory, XDG_CONFIG_HOME=str(tmp / "config"),
                   XDG_DATA_HOME=str(tmp / "data"), XDG_CACHE_HOME=str(tmp / "cache"),
                   XDG_STATE_HOME=str(tmp / "state"), DBUS_SESSION_BUS_ADDRESS="",
                   WLR_RENDERER_ALLOW_SOFTWARE="1", LANG="C", LC_ALL="C")
        compositor, log = spawn_compositor(
            tmp, scale=str(scale), env_extra=env,
            config_content=('[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                            '[animations]\nenabled = false\n'),
            binary=os.environ.get("REDIWM_TEST_BINARY"))
        app = None
        try:
            with IPCClient(tmp, timeout=20) as ipc, (tmp / "paint.log").open("w") as app_log:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if p.is_socket())
                app_env = dict(os.environ, **env, XDG_RUNTIME_DIR=directory,
                               WAYLAND_DISPLAY=display, REDIWM_CONFIG=str(tmp / "rediwm-config.toml"))
                binary = os.environ.get("REDIWM_TEST_PAINT", str(ROOT / "zig-out/bin/rediwm-paint"))

                def launch(*args):
                    return subprocess.Popen([binary, *map(str, args)], env=app_env, cwd=tmp,
                                            stdout=app_log, stderr=app_log)

                def mapped():
                    win = ui.client_window("rediwm-paint")
                    ui.client_focus(win)
                    ipc.wait_for("window_geometry_settled", window_id=win["id"])
                    return win

                index = 0

                def exported(win):
                    nonlocal index
                    index += 1
                    dest = tmp / f"rediwm-paint-{index}.png"
                    ui.client_focus(win)
                    ipc.key(29, True)  # Left Ctrl
                    ipc.key(42, True)  # Left Shift
                    try:
                        ipc.key_down_up(18)  # E
                    finally:
                        ipc.key(42, False)
                        ipc.key(29, False)

                    def open_if_ready():
                        try:
                            with Image.open(dest) as image:
                                return image.convert("RGB")
                        except (FileNotFoundError, OSError):
                            return None

                    return wait_for(open_if_ready, f"Paint did not produce {dest.name}")

                def raster_target(win, point, size):
                    # Convert the actual rounded IPC point back from compositor
                    # logical pixels to image pixels, not from device scale.
                    rect = ui.client_locate(win, "canvas")["rect"]
                    box = ipc.get_window_debug(win["id"])["client_box"]
                    return (int((point[0] - box["x"] - rect["x"]) * size[0] / rect["w"]),
                            int((point[1] - box["y"] - rect["y"]) * size[1] / rect["h"]))

                def canvas_point(win, x, y):
                    return ui.client_point(win, ui.client_locate(win, "canvas"), at={"x": x, "y": y})

                app = launch()
                win = mapped()

                def toolbar_ids():
                    return {item["id"] for item in ui.client_snapshot(win)["toolbar"]}

                assert {"open", "save"}.isdisjoint(toolbar_ids())
                def titlebar_menu():
                    nodes = ipc.get_widget_tree(f"window/{win['id']}")["widgets"]
                    # Paint v2 publishes document tabs. RediWM identifies the
                    # leading icon of a populated strip as tab_leading, not
                    # the standalone app_menu used by Paint v1.
                    matches = [node for node in nodes if node["name"] == "tab_leading" and node["visible"]]
                    assert len(matches) <= 1, matches
                    return matches[0] if matches else None

                app_icon = wait_for(titlebar_menu, "Paint did not expose its titlebar app icon")
                assert "file_menu" not in toolbar_ids(), "Paint also had a redundant toolbar menu"
                box = app_icon["global_box"]
                ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                wait_for(lambda: {"open", "save"} <= toolbar_ids(), "The titlebar icon did not open Paint's file menu")
                ipc.key_press("Escape")
                wait_for(lambda: {"open", "save"}.isdisjoint(toolbar_ids()), "Escape did not dismiss Paint's menu")
                ui.client_click(win, "swatch_4")
                start = canvas_point(win, 0.25, 0.5)
                end = canvas_point(win, 0.75, 0.5)
                ipc.drag(*start, *end)
                painted = exported(win)
                assert painted.size == (720, 480), painted.size
                sample = raster_target(win, ((start[0] + end[0]) // 2, start[1]), painted.size)
                x, y = sample
                assert all(painted.getpixel((px, y)) == RED for px in range(x - 100, x + 101)), sample
                assert painted.getpixel((x, y + 16)) == WHITE, "stroke shifted away from the pointer"

                ui.client_click(win, "undo")
                blank = exported(win)
                assert blank.getextrema() == ((255, 255),) * 3, "Undo did not restore the blank canvas"
                ui.client_click(win, "redo")
                restored = exported(win)
                assert ImageChops.difference(restored, painted).getbbox() is None

                ui.client_click(win, "swatch_11")
                ui.client_click(win, "picker")
                ui.client_click(win, "canvas", at={"x": 0.5, "y": 0.5})
                sampled = canvas_point(win, 0.5, 0.65)
                ui.client_click(win, "canvas", at={"x": 0.5, "y": 0.65})
                copied = exported(win)
                assert copied.getpixel(raster_target(win, sampled, painted.size)) == RED

                ui.client_click(win, "eraser")
                ui.client_click(win, "canvas", at={"x": 0.5, "y": 0.5})
                erased = exported(win)
                assert erased.getpixel(sample) == WHITE
                ipc.close_window(win["id"])
                wait_for(lambda: "confirm_close" in toolbar_ids(),
                         "Raster export must not silently discard editable layers")
                ui.client_click(win, "confirm_close")
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0

                app = launch(tmp / "rediwm-paint-1.png")
                win = mapped()
                reopened = exported(win)
                assert reopened.size == painted.size
                assert ImageChops.difference(reopened, painted).getbbox() is None

                ui.client_click(win, "hex_color")
                for key in "1a2b3c":
                    ipc.key_press(key)
                ipc.key_press("Return")
                hex_dot = canvas_point(win, 0.5, 0.8)
                ui.client_click(win, "canvas", at={"x": 0.5, "y": 0.8})
                assert exported(win).getpixel(raster_target(win, hex_dot, painted.size)) == (26, 43, 60)

                ui.client_click(win, "hex_color")
                for key in "abcdef":
                    ipc.key_press(key)
                ipc.key_press("Escape")
                canceled_dot = canvas_point(win, 0.5, 0.9)
                ui.client_click(win, "canvas", at={"x": 0.5, "y": 0.9})
                assert exported(win).getpixel(raster_target(win, canceled_dot, painted.size)) == (26, 43, 60)
                ipc.close_window(win["id"])
                wait_for(lambda: "confirm_close" in toolbar_ids(),
                         "Raster export must not silently discard editable layers")
                ui.client_click(win, "confirm_close")
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0
                print(f"PASS: Paint file menu, editable hex, alignment, history, tools, and PNG round-trip at {scale}x")
        except Exception:
            # Keep startup and runtime failures diagnosable before the
            # disposable fixture directory is removed.
            log.flush()
            for path in (Path(log.name), tmp / "paint.log"):
                if path.is_file():
                    print(f"== {path.name} ==", file=sys.stderr)
                    print(path.read_text(errors="replace")[-12000:], file=sys.stderr)
            raise
        finally:
            if app is not None and app.poll() is None:
                stop_process(app)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    os.umask(0o077)
    run(float(os.environ.get("REDIWM_TEST_SCALE", "1.25")))
