#!/usr/bin/env python3
"""Clear Air Calendar uses the live backdrop without recoloring its body."""
import argparse
import calendar
from datetime import datetime, timezone
from pathlib import Path
import tempfile
import time

from PIL import Image

from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


CONFIG = """[compositor]
xwayland = false
taskbar_position = "bottom"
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
[region]
first_day_of_week = "sunday"
timezone = "UTC"
"""


def rgb_pixels(image):
    data = image.tobytes()
    return list(zip(data[0::3], data[1::3], data[2::3]))


def run(binary, scale, projected, captures):
    with tempfile.TemporaryDirectory(prefix="rediwm-calendar-contrast-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, binary=binary, scale=scale, config_content=CONFIG.format(
            projected=str(projected).lower()))
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                status = ipc.query("get_config_status")
                assert status.get("config_path") == str(tmp / "rediwm-config.toml"), f"fixture config fell back to defaults: {status}"
                taskbar = ipc.get_shell_state()["taskbars"][0]
                bar = taskbar["box"]
                clock = next(item["box"] for item in taskbar["right_items"] if item["name"] == "clock")
                probe = (clock["x"] + clock["width"] // 2, bar["y"] - 50)

                errors = []

                def check(condition, message):
                    if not condition:
                        errors.append(message)

                def settle():
                    try:
                        ipc.wait_for_frame(timeout_ms=500)
                    except TimeoutError:
                        pass  # Already settled and idle.
                    time.sleep(0.12)

                def screenshot(name):
                    output = captures or tmp
                    image_path = output / f"calendar-{scale}-{'projected' if projected else 'plain'}-{name}.png"
                    image_path.unlink(missing_ok=True)
                    ipc.screenshot(str(image_path))
                    with Image.open(image_path) as image:
                        return image.convert("RGB")

                def set_wallpaper(wallpaper):
                    ipc.action("set_wallpaper", {"path": str(wallpaper), "persist": False})
                    deadline = time.monotonic() + 10
                    while ipc.query("get_wallpaper").get("displayed_path") != str(wallpaper):
                        assert time.monotonic() < deadline, "new wallpaper did not present"
                        time.sleep(0.05)
                    settle()

                def solid(gray):
                    wallpaper = tmp / f"gray-{gray}.png"
                    Image.new("RGB", (64, 64), (gray,) * 3).save(wallpaper)
                    set_wallpaper(wallpaper)

                # Measure the output's own color transform before opening
                # Calendar. A raw wallpaper channel value is not a screen value.
                solid(24)
                dark_before = screenshot("before-calendar")
                UIDriver(ipc).panel_click("taskbar", "taskbar/clock")
                ipc.move_cursor(2, 2)
                settle()
                hit = ipc.hit_test(*probe)
                assert hit["target_type"] == "calendar", hit
                x, y = probe[0] - hit["local_x"], probe[1] - hit["local_y"]

                def rect(left, top, right, bottom):
                    return tuple(round(v * float(scale)) for v in (x + left, y + top, x + right, y + bottom))

                dark_image = screenshot("dark")
                # Upper right of the time row is empty even for a long time.
                blank = rect(278, 24, 326, 56)
                before = rgb_pixels(dark_before.crop(blank))
                after = rgb_pixels(dark_image.crop(blank))
                deltas = sorted(max(abs(a - b) for a, b in zip(first, second)) for first, second in zip(before, after))
                p95 = deltas[len(deltas) * 95 // 100]
                print(f"Backdrop blank patch: before center={before[len(before)//2]}, "
                      f"open center={after[len(after)//2]}, p95 delta={p95}, max={deltas[-1]}")
                check(p95 <= 5, f"clear backdrop changed in blank area: p95 channel delta {p95}")

                # Measure month-title ink, not its background or the colored day marker.
                crop = rect(24, 116, 210, 149)
                dark = rgb_pixels(dark_image.crop(crop))
                solid(235)
                light_image = screenshot("light")
                light = rgb_pixels(light_image.crop(crop))
                light_ink = sum(min(p) > 170 for p in dark)
                # Require the same glyph pixels to reverse color. A dark
                # fallback fill would otherwise count as dark ink.
                dark_ink = sum(min(a) > 170 and max(b) < 85 for a, b in zip(dark, light))
                light_blank = rgb_pixels(light_image.crop(blank))
                check(sum(min(p) > 200 for p in light_blank) * 20 >= len(light_blank) * 19,
                      "light backdrop is not visible through the blank Calendar surface")
                print(f"Month ink: light/dark counts={light_ink}/{dark_ink}; "
                      f"dark-crop peak={max(map(min, dark))}; light-crop low={min(map(max, light))}; "
                      f"origin=({x},{y}), crop={crop}")
                check(light_ink >= 12, "month title did not turn light on dark")
                check(dark_ink >= 12, "month title did not turn dark on light")
                check(ipc.hit_test(*probe)["target_type"] == "calendar", "contrast layers took input")

                # A split wallpaper requires different text colors in one popup
                # and one frame; a single median for the panel cannot pass.
                split_at = round((x + 180) * float(scale))
                split = Image.new("RGB", light_image.size, (235,) * 3)
                split.paste((24,) * 3, (0, 0, split_at, split.height))
                wallpaper = tmp / "split.png"
                split.save(wallpaper)
                set_wallpaper(wallpaper)
                # Calendar's today marker is an intentional opaque accent, not
                # fallback fill. Use the fixture's Sunday-first UTC date grid.
                today = datetime.now(timezone.utc).date()
                image = screenshot("split")
                assert datetime.now(timezone.utc).date() == today, "Calendar fixture crossed UTC midnight"
                first = (calendar.monthrange(today.year, today.month)[0] + 1) % 7
                row, column = divmod(first + today.day - 1, 7)
                tx, ty = 25 + column * 47, 188 + row * 38
                marker = rect(tx, ty, tx + 37, ty + 37)

                def grid(left, right):
                    return rgb_pixels(image.crop(rect(left, 193, right, 332)))

                def neutral(pixel):
                    return max(pixel) - min(pixel) < 15

                split_light = sum(neutral(p) and min(p) > 170 for p in grid(26, 135))
                bright_grid = grid(229, 344)
                left, top, right, _ = rect(229, 193, 344, 332)
                width = right - left
                bright_background = [
                    pixel for i, pixel in enumerate(bright_grid)
                    if not (marker[0] <= left + i % width < marker[2] and
                            marker[1] <= top + i // width < marker[3])
                ]
                split_dark = sum(neutral(p) and max(p) < 85 for p in bright_background)
                check(sum(min(p) > 200 for p in bright_background) * 10 >= len(bright_background) * 9,
                      "light half is covered by a fallback fill")
                print(f"Split wallpaper day ink: light/dark counts={split_light}/{split_dark}")
                check(split_light >= 12, "dark half lost its day numbers")
                check(split_dark >= 12, "light half lost its day numbers")
                ipc.key_down_up(1)
                ipc.wait_for_frame()
                check(ipc.hit_test(*probe)["target_type"] != "calendar", "closed calendar left an input surface")
                assert not errors, f"projected={projected}, scale={scale}: {'; '.join(errors)}"
                print(f"PASS: Calendar Clear Air contrast, projected={projected}, scale={scale}")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    parser.add_argument("--captures", type=Path, help="Keep the synthetic before/after screenshots in this directory")
    args = parser.parse_args()
    if args.captures:
        args.captures = args.captures.expanduser().resolve()
        args.captures.mkdir(parents=True, exist_ok=True)
    failures = []
    for projected in (False, True):
        try:
            run(args.binary, args.scale, projected, args.captures)
        except AssertionError as error:
            failures.append(str(error))
    if failures:
        raise SystemExit("FAIL: " + "\nFAIL: ".join(failures))
