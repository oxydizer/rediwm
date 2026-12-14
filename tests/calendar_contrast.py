#!/usr/bin/env python3
"""Clear Air Calendar uses the live backdrop without recoloring its body."""
import argparse
from pathlib import Path
import tempfile
import time

from PIL import Image

from ipc_client import IPCClient, spawn_compositor, stop_process


CONFIG = """[compositor]
xwayland = false
taskbar_position = "bottom"
taskbar_items = ["left:start", "right:clock"]
popup_projection = {projected}
projection_blur = 0
projection_outline_trace = false
popup_material_enabled = true
popup_material = "clear"
popup_material_animated = false
[animations]
enabled = false
[night_light]
enabled = false
"""


def run(binary, scale, projected):
    with tempfile.TemporaryDirectory(prefix="rediwm-calendar-contrast-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, binary=binary, scale=scale, config_content=CONFIG.format(
            projected=str(projected).lower()))
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                taskbar = ipc.get_shell_state()["taskbars"][0]
                bar = taskbar["box"]
                clock = next(item["box"] for item in taskbar["right_items"] if item["name"] == "clock")
                center = (clock["x"] + clock["width"] // 2, clock["y"] + clock["height"] // 2)
                ipc.click_at(*center)
                ipc.wait_for_frame()
                probe = (center[0], bar["y"] - 50)
                hit = ipc.hit_test(*probe)
                assert hit["target_type"] == "calendar", hit
                x, y = probe[0] - hit["local_x"], probe[1] - hit["local_y"]
                # Month title only. No border, selected date, or hover glow.
                crop = tuple(round(v * float(scale)) for v in (x + 24, y + 116, x + 210, y + 149))

                def capture(wallpaper):
                    ipc.action("set_wallpaper", {"path": str(wallpaper), "persist": False})
                    deadline = time.monotonic() + 10
                    while ipc.query("get_wallpaper").get("displayed_path") != str(wallpaper):
                        assert time.monotonic() < deadline, "new wallpaper did not present"
                        time.sleep(0.05)
                    try:
                        ipc.wait_for_frame(timeout_ms=500)
                    except TimeoutError:
                        pass  # The backdrop can already be presented and idle.
                    screenshot = tmp / f"capture-{wallpaper.stem}.png"
                    ipc.screenshot(str(screenshot))
                    assert ipc.hit_test(*probe)["target_type"] == "calendar", "contrast layers took input"
                    with Image.open(screenshot) as image:
                        return image.convert("RGB")

                def solid(gray):
                    wallpaper = tmp / f"gray-{gray}.png"
                    Image.new("RGB", (64, 64), (gray,) * 3).save(wallpaper)
                    return capture(wallpaper)

                dark = list(solid(24).crop(crop).getdata())
                light_image = solid(235)
                light = list(light_image.crop(crop).getdata())
                assert sum(min(p) > 170 for p in dark) >= 12, "month title did not turn light on dark"
                assert sum(max(p) < 85 for p in light) >= 12, "month title did not turn dark on light"
                # A sample-only capture must not draw over the clear body.
                assert sum(max(abs(v - 24) for v in p) <= 5 for p in dark) > len(dark) * 0.85, "clear backdrop changed"
                # A split wallpaper requires different text colors in one popup
                # and one frame; a single median for the panel cannot pass.
                split_at = round((x + 180) * float(scale))
                split = Image.new("RGB", light_image.size, (235,) * 3)
                split.paste((24,) * 3, (0, 0, split_at, split.height))
                wallpaper = tmp / "split.png"
                split.save(wallpaper)
                image = capture(wallpaper)

                def grid(left, right):
                    box = tuple(round(v * float(scale)) for v in (x + left, y + 193, x + right, y + 332))
                    return list(image.crop(box).getdata())

                def neutral(pixel):
                    return max(pixel) - min(pixel) < 15

                assert sum(neutral(p) and min(p) > 170 for p in grid(26, 135)) >= 12, "dark half lost its day numbers"
                assert sum(neutral(p) and max(p) < 85 for p in grid(229, 344)) >= 12, "light half lost its day numbers"
                ipc.key_down_up(1)
                ipc.wait_for_frame()
                assert ipc.hit_test(*probe)["target_type"] != "calendar", "closed calendar left an input surface"
                print(f"PASS: Calendar Clear Air contrast, projected={projected}, scale={scale}")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    for projected in (False, True):
        run(args.binary, args.scale, projected)
