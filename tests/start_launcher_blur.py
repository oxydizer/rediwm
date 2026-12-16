#!/usr/bin/env python3
"""Check Clear Air backdrop blur on Start and the centered launcher."""
import argparse
import json
from pathlib import Path
import tempfile
import time

from PIL import Image

from ipc_client import IPCClient, spawn_compositor, stop_process
from popup_material import material


def run(binary, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-start-launcher-blur-") as directory:
        tmp = Path(directory)
        config_path = tmp / "rediwm-config.toml"
        wallpaper = tmp / "launcher-blur-edge.png"

        def config(blur):
            base = material(True, projected=True, preset="clear")
            settings = f"projection_blur = {blur}\nwallpaper = {json.dumps(str(wallpaper))}\n"
            return base.replace("[compositor]\n", "[compositor]\n" + settings, 1)

        process, log = spawn_compositor(tmp, scale=scale, config_content=material(False), binary=binary)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ipc.move_cursor(0, 0)
                output = ipc.get_outputs()[0]
                width, height = output["logical_width"], output["logical_height"]
                split = height // 2
                image = Image.new("RGB", (width, height), (24, 24, 24))
                image.paste((216, 216, 216), (0, split, width, height))
                image.save(wallpaper)
                ipc.action("set_wallpaper", {"path": str(wallpaper), "persist": False})
                deadline = time.monotonic() + 10
                while ipc.query("get_wallpaper").get("displayed_path") != str(wallpaper):
                    assert time.monotonic() < deadline, "blur fixture wallpaper did not present"
                    time.sleep(0.05)

                def reopen(blur, launcher):
                    if ipc.get_shell_state()["start_menu"] is not None:
                        ipc.close_panel("start_menu")
                        ipc.wait_for("menu_closed", timeout_ms=5000)
                    # Keep the fixture in config so reloading does not restore the default.
                    config_path.write_text(config(blur))
                    ipc.reload_config()
                    ipc.wait_for_frame()
                    if launcher:
                        ipc.key(125, True)  # Super+Space
                        ipc.key_down_up(57)
                        ipc.key(125, False)
                    else:
                        ipc.open_start_menu()
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    ipc.wait_for_panel_settled("start_menu", timeout_ms=5000)
                    return ipc.get_shell_state()["start_menu"]["box"]

                def edge_jump(rect):
                    factor = float(scale)
                    x = round((rect["x"] - output["x"] + 6) * factor)
                    assert rect["y"] < output["y"] + split - 16
                    assert rect["y"] + rect["height"] > output["y"] + split + 16
                    # Read the wallpaper edge inside the menu's blank left gutter.
                    path = tmp / "surface.png"
                    path.unlink(missing_ok=True)
                    ipc.screenshot(str(path))
                    with Image.open(path) as capture:
                        rgb = capture.convert("RGB")
                        line = [rgb.getpixel((x, y))[0]
                                for y in range(round((split - 16) * factor),
                                               round((split + 16) * factor))]
                    return max(abs(a - b) for a, b in zip(line, line[1:]))

                for launcher in (False, True):
                    name = "Launcher" if launcher else "Start"
                    sharp = edge_jump(reopen(0, launcher))
                    blurred = edge_jump(reopen(18, launcher))
                    print(f"{name}: edge jump {sharp} without blur, {blurred} with blur", flush=True)
                    assert sharp > 100 and blurred < sharp / 2, (name, sharp, blurred)
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.binary, args.scale)
