#!/usr/bin/env python3
"""Start projection owns its material; other popup effects remain independent.

Exercises all four Start projection/material combinations, live configuration
changes, drift frame pacing, reduced motion and unchanged hit targets. Needs
the GLES2 ribbon program; never touches a real D-Bus bus or physical devices.
"""
import argparse
import time
from pathlib import Path
import tempfile
from PIL import Image
from ipc_client import IPCClient, spawn_compositor, stop_process

BASE = """[compositor]
xwayland = false
taskbar_previews = false
taskbar_items = ["left:start", "-left:windows", "-right:capture", "-right:tray", "-right:transfers", "-right:battery", "-right:wifi", "-right:wired", "-right:desktop_mode", "-right:input_source", "-right:volume", "-right:clock", "-right:power"]
popup_projection = false
projection_beams = false
projection_haze = 0
projection_sheen = false
projection_outline_trace = false
text_field_focus_trace = false
projection_widget_focus = false
[input]
caret_blink_ms = 0
[night_light]
enabled = false
"""

# Keep the animation hub running for the smoke positive controls. Turn off
# only the regular animation targets this fixture can exercise.
ANIMATION_TARGETS = ("panel_slide", "start_button", "start_glide",
                     "start_glide_fade", "taskbar_hover", "wheel_scroll",
                     "session_reveal")


def material(enabled, projected=False, preset="smoke", animated=False, reduced=False, blur=18):
    popup = (f'start_projection = {str(projected).lower()}\n'
             f'projection_blur = {blur}\n'
             f'popup_material_enabled = {str(enabled).lower()}\n'
             f'popup_material = "{preset}"\npopup_material_intensity = 1.0\n'
             f'popup_material_animated = {str(animated).lower()}\n')
    text = BASE.replace("[compositor]\n", "[compositor]\n" + popup, 1)
    mode = "on" if reduced else "off"
    text += f'[animations]\nenabled = true\nreduced_motion = "{mode}"\n'
    for target in ANIMATION_TARGETS:
        text += f"[animations.{target}]\noff = true\n"
    return text


def run(binary, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-popup-material-") as directory:
        tmp = Path(directory)
        config_path = tmp / "rediwm-config.toml"
        process, log = spawn_compositor(tmp, scale=scale, config_content=material(False), binary=binary)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ipc.move_cursor(0, 0)

                def box():
                    return ipc.get_shell_state()["start_menu"]["box"]

                def reopen(config, launcher=False):
                    if ipc.get_shell_state()["start_menu"] is not None:
                        ipc.close_panel("start_menu")
                        ipc.wait_for("menu_closed", timeout_ms=5000)
                    config_path.write_text(config)
                    ipc.reload_config()
                    ipc.wait_for_frame()
                    if launcher:
                        ipc.key(125, True)  # Super+Space opens the centered launcher.
                        ipc.key_down_up(57)
                        ipc.key(125, False)
                    else:
                        ipc.open_start_menu()
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    ipc.wait_for_panel_settled("start_menu", timeout_ms=5000)
                    return box()

                def live_reload(config):
                    # Unlike reopen(), this retains the existing Start surface.
                    config_path.write_text(config)
                    ipc.reload_config()
                    ipc.wait_for_frame()
                    ipc.wait_for_panel_settled("start_menu", timeout_ms=5000)
                    return box()

                def probe_points(rect):
                    return [(rect["x"] + round(rect["width"] * fx), rect["y"] + round(rect["height"] * fy))
                            for fx in (0.1, 0.5, 0.9) for fy in (0.1, 0.5, 0.9)]

                def hits(rect):
                    return [{k: hit.get(k) for k in ("target_type", "local_x", "local_y")}
                            for hit in (ipc.hit_test(x, y) for x, y in probe_points(rect))]

                def material_pixels(rect):
                    # Inspect the gutter beside the controls, away from the
                    # rounded corners. A patch is more sensitive than one pixel.
                    factor = float(scale)
                    x = round((rect["x"] + 3) * factor)
                    y = round((rect["y"] + rect["height"] // 2 - 12) * factor)
                    res = ipc.sample_pixels(x, y, max(1, round(2 * factor)),
                                            max(1, round(24 * factor)))
                    return res.get("SamplePixels", res)["pixels"]

                def observe(rect):
                    before = material_pixels(rect)
                    ipc.reset_perf()
                    time.sleep(1.5)
                    stats = ipc.get_perf()
                    # Read performance before the second capture, which
                    # itself asks the compositor to build an output buffer.
                    after = material_pixels(rect)
                    assert stats["panel_paints"] == 0, (
                        f'menu repainted {stats["panel_paints"]} times: {stats}'
                    )
                    return before, after, stats

                def still_pixels(rect, label):
                    before, after, stats = observe(rect)
                    # A global output commit does not prove the material moved.
                    assert before == after, (
                        f'{label} changed during observation '
                        f'(commits={stats["output_commits"]}, '
                        f'reblurs={stats["glass_reblurs"]}, '
                        f'animation_frames={stats["anim_frames_scheduled"]})'
                    )
                    return after

                def check_still(rect, expected, label):
                    assert still_pixels(rect, label) == expected, (
                        f"{label} differed from its reference before observation"
                    )

                def check_drift(rect, label):
                    before, after, stats = observe(rect)
                    assert stats["output_commits"] >= 10, (
                        f'{label} received only {stats["output_commits"]} output commits'
                    )
                    assert before != after, f"{label} did not change sampled material pixels"

                # Start projection OFF: global popup materials may not
                # replace or animate this menu's ordinary theme background.
                rect = reopen(material(False))
                normal_hits, normal_pixels = hits(rect), material_pixels(rect)
                for animated in (False, True):
                    rect = reopen(material(True, animated=animated))
                    assert hits(rect) == normal_hits, "Start-off input changed"
                    check_still(rect, normal_pixels, "unprojected Start")

                # Projection ON with material OFF: conventional projected fill.
                rect = reopen(material(False, projected=True))
                projected_hits, projected_pixels = hits(rect), material_pixels(rect)
                # The configured material works independently of emitter beams.
                rect = reopen(material(True, projected=True))
                assert hits(rect) == projected_hits, "projected material changed input"
                static_smoke = material_pixels(rect)
                assert static_smoke != projected_pixels, "projected material did not replace fill"
                check_still(rect, static_smoke, "static smoke")

                rect = reopen(material(True, projected=True, animated=True))
                assert hits(rect) == projected_hits
                check_drift(rect, "projected smoke")

                # Keep the existing Start surface through both reloads.
                rect = live_reload(material(True, projected=False, animated=True))
                assert hits(rect) == normal_hits, "live projection-off changed input"
                check_still(rect, normal_pixels, "projection switched off live")

                rect = live_reload(material(True, projected=True, animated=True))
                assert hits(rect) == projected_hits
                check_drift(rect, "projection switched on live")

                # Compare within reduced motion. Reopening under a different
                # motion policy can change the backdrop without moving smoke.
                rect = reopen(material(False, projected=True, reduced=True))
                ipc.wait_for_frame()  # Present the new menu before sampling.
                assert ipc.get_perf()["anim_reduced_motion"], "reduced motion config not active"
                reduced_fill = still_pixels(rect, "reduced-motion reference fill")

                rect = reopen(material(True, projected=True, animated=True, reduced=True))
                ipc.wait_for_frame()
                reduced_smoke = still_pixels(rect, "reduced-motion smoke")
                assert reduced_smoke != reduced_fill, "reduced motion removed the material"

                for preset in ("clear", "frosted"):
                    rect = reopen(material(True, projected=True, preset=preset))
                    assert hits(rect) == projected_hits, preset

                rect = reopen(material(False))
                assert hits(rect) == normal_hits
                assert material_pixels(rect) == normal_pixels
                ipc.close_panel("start_menu")
                ipc.wait_for("menu_closed", timeout_ms=5000)

                # A hard wallpaper edge in a blank menu gutter makes blur
                # measurable without relying on theme colors or text pixels.
                out = ipc.get_outputs()[0]
                width, height = out["logical_width"], out["logical_height"]
                split = height // 2
                wallpaper = tmp / "launcher-blur-edge.png"
                image = Image.new("RGB", (width, height), (24, 24, 24))
                image.paste((216, 216, 216), (0, split, width, height))
                image.save(wallpaper)
                ipc.action("set_wallpaper", {"path": str(wallpaper), "persist": False})
                deadline = time.monotonic() + 10
                while ipc.query("get_wallpaper").get("displayed_path") != str(wallpaper):
                    assert time.monotonic() < deadline, "blur fixture wallpaper did not present"
                    time.sleep(0.05)

                def edge_jump(rect):
                    factor = float(scale)
                    x = round((rect["x"] - out["x"] + 6) * factor)
                    assert rect["y"] < out["y"] + split - 16
                    assert rect["y"] + rect["height"] > out["y"] + split + 16
                    # Screenshot waits for a rendered frame, including blur.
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
                    normal = reopen(material(False), launcher)
                    conventional_pixels = material_pixels(normal)
                    normal = live_reload(material(True, preset="clear"))
                    assert material_pixels(normal) == conventional_pixels, name
                    clear = reopen(material(True, projected=True, preset="clear", blur=0), launcher)
                    sharp = edge_jump(clear)
                    blurred = edge_jump(live_reload(material(True, projected=True, preset="clear")))
                    assert sharp > 100 and blurred < sharp / 2, (name, sharp, blurred)
                print("popup material / shared Start and Launcher surface: ok")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.binary, args.scale)
