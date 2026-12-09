#!/usr/bin/env python3
"""Popup background materials on the Start menu, without the laser projection.

Checks that a material replaces the root fill (empty space changes, back to
the theme's when turned off), that input is unchanged, that a still material
schedules no frames, that a drifting one redraws without repainting the menu,
and that reduced motion stops it. Needs the GLES2 ribbon program.
"""
import argparse
import time
from pathlib import Path
import tempfile
from ipc_client import IPCClient, spawn_compositor, stop_process

BASE = ('[compositor]\nxwayland = false\ntaskbar_previews = false\n'
        'popup_projection = false\nstart_projection = false\n')


def material(enabled, preset="smoke", animated=False, reduced=False):
    text = BASE + (f'popup_material_enabled = {str(enabled).lower()}\n'
                   f'popup_material = "{preset}"\npopup_material_intensity = 1.0\n'
                   f'popup_material_animated = {str(animated).lower()}\n')
    if reduced:
        text += '[animations]\nreduced_motion = "on"\n'
    return text


def run(binary, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-popup-material-") as directory:
        tmp = Path(directory)
        config_path = tmp / "rediwm-config.toml"
        process, log = spawn_compositor(tmp, scale=scale, config_content=material(False), binary=binary)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)

                def reopen(config):
                    if ipc.get_shell_state()["start_menu"] is not None:
                        ipc.close_panel("start_menu")
                        ipc.wait_for("menu_closed", timeout_ms=5000)
                    config_path.write_text(config)
                    ipc.reload_config()
                    ipc.wait_for_frame()
                    ipc.open_start_menu()
                    ipc.wait_for("menu_opened", timeout_ms=5000)
                    ipc.wait_for_panel_settled("start_menu", timeout_ms=5000)
                    return ipc.get_shell_state()["start_menu"]["box"]

                def probe_points(box):
                    return [(box["x"] + round(box["width"] * fx), box["y"] + round(box["height"] * fy))
                            for fx in (0.1, 0.5, 0.9) for fy in (0.1, 0.5, 0.9)]

                def hits(box):
                    return [{k: hit.get(k) for k in ("target_type", "local_x", "local_y")}
                            for hit in (ipc.hit_test(x, y) for x, y in probe_points(box))]

                def empty_pixel(box):
                    # Inside the border, before any content padding: layout space.
                    x = round((box["x"] + 3) * float(scale))
                    y = round((box["y"] + box["height"] // 2) * float(scale))
                    res = ipc.sample_pixels(x, y)
                    return res.get("SamplePixels", res)["pixels"][0]

                def idle(seconds=1.5):
                    ipc.reset_perf()
                    time.sleep(seconds)
                    stats = ipc.get_perf()
                    return stats["frame_work"]["cpu_frame"]["total_samples"], stats["panel_paints"]

                box = reopen(material(False))
                theme_hits, theme_pixel = hits(box), empty_pixel(box)

                # A still material: the fill is replaced, input is not.
                box = reopen(material(True))
                assert hits(box) == theme_hits, "a material changed where input lands"
                assert empty_pixel(box) != theme_pixel, "the material did not replace the root fill"
                frames, paints = idle()
                assert frames <= 1 and paints == 0, f"a still material kept drawing: {frames} frames, {paints} paints"

                # Drifting smoke redraws on its own, without repainting the menu.
                box = reopen(material(True, animated=True))
                assert hits(box) == theme_hits
                frames, paints = idle()
                assert frames >= 10, f"drifting smoke scheduled only {frames} frames"
                assert paints == 0, f"the menu repainted {paints} times while its material drifted"

                # Reduced motion holds it still.
                reopen(material(True, animated=True, reduced=True))
                # Reloading animation settings schedules a final frame and can
                # leave an already queued frame. Measure the settled idle state.
                time.sleep(0.25)
                frames, paints = idle()
                assert frames <= 1 and paints == 0, f"reduced motion still drifted: {frames} frames"

                # Clear air and frosted glass keep input too.
                for preset in ("clear", "frosted"):
                    box = reopen(material(True, preset=preset))
                    assert hits(box) == theme_hits, preset

                # Off again: the theme's own background, as before.
                box = reopen(material(False))
                assert hits(box) == theme_hits
                assert empty_pixel(box) == theme_pixel, "turning materials off did not restore the theme fill"
                print("popup material: ok")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.binary, args.scale)
