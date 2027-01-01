#!/usr/bin/env python3
"""Paint document tabs, layers, modal commands and export preservation."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from PIL import Image
from files_browser import wait_for
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver


WHITE = (255, 255, 255)
RED = (180, 35, 55)
BLUE = (76, 111, 224)


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-paint-v2-") as directory:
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
            with IPCClient(tmp, timeout=20) as ipc, (tmp / "paint-v2.log").open("w") as app_log:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if p.is_socket())
                app_env = dict(os.environ, **env, XDG_RUNTIME_DIR=directory,
                               WAYLAND_DISPLAY=display, REDIWM_CONFIG=str(tmp / "rediwm-config.toml"))
                binary = os.environ.get("REDIWM_TEST_PAINT", str(ROOT / "zig-out/bin/rediwm-paint"))
                app = subprocess.Popen([binary], env=app_env, cwd=tmp, stdout=app_log, stderr=app_log)
                win = ui.client_window("rediwm-paint")
                ui.client_focus(win)
                ipc.wait_for("window_geometry_settled", window_id=win["id"])

                def controls():
                    return {item["id"]: item for item in ui.client_snapshot(win)["toolbar"]}

                def click(identity, **kwargs):
                    ui.client_click(win, identity, **kwargs)

                def chord(keycode, shift=False):
                    mods = [29] + ([42] if shift else [])
                    for mod in mods:
                        ipc.key(mod, True)
                    try:
                        ipc.key_down_up(keycode)
                    finally:
                        for mod in reversed(mods):
                            ipc.key(mod, False)

                exports = 0

                def image():
                    nonlocal exports
                    exports += 1
                    path = tmp / f"rediwm-paint-{exports}.png"
                    chord(18, shift=True)  # Ctrl+Shift+E: quick PNG export.
                    def ready():
                        try:
                            with Image.open(path) as im:
                                return im.convert("RGB")
                        except (FileNotFoundError, OSError):
                            return None
                    return wait_for(ready, f"missing exported PNG {path.name}")

                def middle(im):
                    return im.getpixel((im.width // 2, im.height // 2))

                click("swatch_4")
                click("brush")
                click("canvas", at={"x": .5, "y": .5})
                assert middle(image()) == RED
                click("layers_tab")
                assert {"layer_1", "layer_2"} <= controls().keys()
                click("add_layer")
                wait_for(lambda: "layer_3" in controls(), "new layer did not appear")
                click("color_tab")
                click("swatch_11")
                click("fill")
                click("canvas", at={"x": .5, "y": .5})
                assert middle(image()) == BLUE
                click("layers_tab")
                click("layer_visible")
                assert middle(image()) == RED
                click("layer_visible")
                assert middle(image()) == BLUE

                chord(49)  # Ctrl+N: new document.
                assert middle(image()) == WHITE
                # Native titlebar publishes stable tab IDs. Ctrl+Shift+Tab cycles.
                chord(15, shift=True)
                assert middle(image()) == BLUE

                # Searchable commands open the native resize dialog.
                click("commands")
                for char in "resize":
                    ipc.key_press(char)
                wait_for(lambda: "palette_resize" in controls(), "resize command absent")
                click("palette_resize")
                click("resize_width")
                chord(30)  # Ctrl+A
                for char in "360":
                    ipc.key_press(char)
                click("resize_apply")
                resized = image()
                assert resized.size == (360, 240), resized.size
                assert middle(resized) == BLUE

                chord(18)  # Ctrl+E: export settings.
                wait_for(lambda: "export_png" in controls(), "export dialog absent")
                assert not controls()["export_quality"].get("enabled", True)
                click("export_jpeg")
                wait_for(lambda: controls()["export_quality"].get("enabled", True),
                         "JPEG quality remained disabled")
                click("export_webp")
                click("export_cancel")
                assert "export_apply" not in controls()

                ipc.close_window(win["id"])
                wait_for(lambda: "confirm_close" in controls(), "dirty close was not confirmed")
                click("cancel_close")
                assert app.poll() is None
                ipc.close_window(win["id"])
                wait_for(lambda: "confirm_close" in controls(), "dirty close confirmation absent")
                click("confirm_close")
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0
                print(f"PASS: Paint v2 layers, tabs, resize, export modal and dirty-close at {scale}x")
        except Exception:
            # Keep startup and runtime failures diagnosable before the
            # disposable fixture directory is removed.
            log.flush()
            for path in (Path(log.name), tmp / "paint-v2.log"):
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
