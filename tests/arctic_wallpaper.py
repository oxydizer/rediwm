#!/usr/bin/env python3
"""Exercise Arctic Blue's wallpaper through theme selection and the output pass."""

from wayland_test_socket import wayland_display_name
import os
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


def run(tmp):
    base = '[compositor]\nxwayland = false\n[desktop]\nenabled = false\n'
    motion = '[animations]\nreduced_motion = "off"\n'
    config = tmp / "rediwm-config.toml"
    env = {key: str(tmp / key.lower()) for key in ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME")}
    env["DBUS_SESSION_BUS_ADDRESS"] = ""
    scale = os.environ.get("REDIWM_TEST_SCALE", "1")
    proc, log = spawn_compositor(tmp, scale=scale, config_content=base + motion, env_extra=env)

    def capture(ipc, name):
        path = tmp / f"{name}.png"
        ipc.screenshot(str(path))
        with Image.open(path) as image:
            return image.convert("RGB")

    def changes(first, second, box):
        width, height = first.size
        bounds = tuple(round(edge * size) for edge, size in zip(box, (width, height) * 2))
        return ImageChops.difference(first.crop(bounds), second.crop(bounds)).getbbox() is not None

    try:
        with IPCClient(tmp, timeout=20) as ipc:
            ipc.require_renderer()
            ipc.action("theme.apply", {"id": "arctic-blue"})
            wait_for(lambda: (ipc.query("get_wallpaper")["displayed_path"] or "").endswith("/arctic-mountains.webp"),
                     "Arctic Blue didn't load its wallpaper")
            ipc.wait_for_frame()
            sky = (0.06, 0.08, 0.94, 0.32)
            valley = (0.08, 0.53, 0.92, 0.86)
            initial = capture(ipc, "initial")
            theme = ipc.action("get_theme")["tokens"]
            assert theme["start_button_logo_color"] == theme["accent"]
            accent = tuple(round(channel * 255) for channel in theme["accent"][:3])
            bar = ipc.get_shell_state()["taskbars"][0]["box"]
            button_box = (bar["x"], bar["y"], bar["x"] + bar["height"], bar["y"] + bar["height"])
            logo = initial.crop(tuple(round(edge * float(scale)) for edge in button_box))
            colors = {color: count for count, color in logo.getcolors(logo.width * logo.height)}
            assert colors.get(accent, 0) > 30, "taskbar R didn't pick up the Arctic Blue accent"
            # Let the compositor's own wallpaper deadline drive this change.
            time.sleep(1.2)
            drifted = capture(ipc, "drifted")
            assert changes(initial, drifted, valley), "fog didn't drift"
            assert not changes(initial, drifted, sky), "sky moved with the fog"

            build_client(tmp)
            display = wayland_display_name(tmp)
            client = subprocess.Popen(
                [str(tmp / "client"), "--app-id", "arctic-drag", "--title", "Arctic drag"],
                env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                         REDIWM_TEST_DECORATION="server"),
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                window = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "arctic-drag"), None),
                                  "drag client didn't map")
                wid = window["id"]
                ipc.set_zoom(wid, 100)
                ipc.action("move_window_to", {"id": wid, "x": round(initial.width / float(scale) * .25),
                                             "y": round(initial.height / float(scale) * .48)})
                ipc.wait_for("window_geometry_settled", window_id=wid)
                frame = ipc.get_window_debug(wid)["chrome_box"]
                grab_x, grab_y = frame["x"] + 92, frame["y"] + 15
                clock = int(time.monotonic() * 1000) + 1000

                def step(ms):
                    ipc.action("set_anim_time", {"ms": clock + ms})
                    ipc.wait_for_frame()

                ipc.move_cursor(grab_x, grab_y)
                ipc.pointer_button(272, True)
                assert ipc.get_input_state()["cursor_mode"] == "move"
                step(0)
                for sample in range(1, 9):
                    ipc.move_cursor(grab_x + 21 * sample, grab_y)
                    step(sample * 70)
                ipc.pointer_button(272, False)
                ipc.wait_for("window_geometry_settled", window_id=wid)
                wake = capture(ipc, "wake")
                assert ipc.get_window_debug(wid)["chrome_box"]["x"] > frame["x"] + 100

                # Changing reduced motion at a pinned phase clears the wake
                # without advancing the ambient fog, so these backgrounds
                # isolate the drag's contribution.
                config.write_text(config.read_text().replace('reduced_motion = "off"', 'reduced_motion = "on"'))
                ipc.reload_config()
                ipc.wait_for_frame()
                still = capture(ipc, "still")
                wake_edge = (.24, .58, .36, .83)
                assert changes(wake, still, wake_edge), "drag left no wake next to the window"
                assert not changes(wake, still, sky), "drag changed the sky"
                step(980)
                assert not changes(still, capture(ipc, "reduced"), wake_edge), "reduced motion didn't hold the fog"
            finally:
                stop_process(client)

            # A user-selected wallpaper overrides the theme's default.
            config.write_text(base.replace("xwayland = false", 'xwayland = false\nwallpaper = "default.png"') +
                              motion + '[theme]\nbase = "arctic-blue"\n')
            ipc.reload_config()
            wait_for(lambda: (ipc.query("get_wallpaper")["displayed_path"] or "").endswith("/default.png"),
                     "explicit wallpaper didn't override Arctic Blue")
            step(1260)
            replacement = capture(ipc, "replacement")
            assert changes(still, replacement, valley), "replacement wallpaper didn't render"
            step(1540)
            assert not changes(replacement, capture(ipc, "replacement-still"), valley), "replacement inherited fog"
    except Exception:
        print((tmp / "compositor.log").read_text())
        raise
    finally:
        stop_process(proc)
        log.close()
    assert proc.returncode == 0


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-arctic-wallpaper-") as directory:
        run(Path(directory))
    print("PASS: Arctic Blue wallpaper selection, taskbar logo tint, cloud drift, drag wake, reduced motion and override")
