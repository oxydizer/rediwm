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
from ipc_client import IPCClient, spawn_compositor, stop_process

BASE = ('[compositor]\nxwayland = false\ntaskbar_previews = false\n'
        'popup_projection = false\nprojection_beams = false\n'
        'projection_motion = "off"\n')


def material(enabled, projected=False, preset="smoke", animated=False, reduced=False):
    text = BASE + (f'start_projection = {str(projected).lower()}\n'
                   f'popup_material_enabled = {str(enabled).lower()}\n'
                   f'popup_material = "{preset}"\npopup_material_intensity = 1.0\n'
                   f'popup_material_animated = {str(animated).lower()}\n'
                   '[input]\ncaret_blink_ms = 0\n')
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

                def box():
                    return ipc.get_shell_state()["start_menu"]["box"]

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

                def empty_pixel(rect):
                    x = round((rect["x"] + 3) * float(scale))
                    y = round((rect["y"] + rect["height"] // 2) * float(scale))
                    res = ipc.sample_pixels(x, y)
                    return res.get("SamplePixels", res)["pixels"][0]

                def idle(seconds=1.5):
                    ipc.reset_perf()
                    time.sleep(seconds)
                    stats = ipc.get_perf()
                    # Unchanged output callbacks are not evidence of smoke
                    # movement: frame loops may be driven independently by
                    # a client or by the vblank callback path.
                    return (stats["frame_work"]["cpu_frame"]["total_samples"],
                            stats["panel_paints"], stats["output_commits"],
                            stats["output_skipped_commits"])

                # Start projection OFF: its own material must not render or
                # schedule frames even when popup smoke is enabled globally.
                rect = reopen(material(False))
                normal_hits, normal_pixel = hits(rect), empty_pixel(rect)
                for animated in (False, True):
                    rect = reopen(material(True, animated=animated))
                    assert hits(rect) == normal_hits, "Start-off input changed"
                    assert empty_pixel(rect) == normal_pixel, "Start-off material replaced the theme fill"
                    frames, paints, commits, skipped = idle()
                    assert commits == 0 and paints == 0, (f"Start-off material kept drawing: {commits} commits, "
                                                       f"{paints} paints, {frames} frames, {skipped} skipped")

                # Projection ON with material OFF: conventional projected fill.
                rect = reopen(material(False, projected=True))
                projected_hits, projected_pixel = hits(rect), empty_pixel(rect)
                # Projection ON with material ON: the configured material works
                # independently of emitter beams, which are disabled above.
                rect = reopen(material(True, projected=True))
                assert hits(rect) == projected_hits, "projected material changed input"
                assert empty_pixel(rect) != projected_pixel, "projected material did not replace fill"
                # Projection-on may animate its outline independently of
                # the static material. Its output commits cannot establish
                # whether the material itself moves. Confirm unchanged
                # material pixels and no panel rasterization instead.
                still_pixel = empty_pixel(rect)
                frames, paints, commits, skipped = idle()
                assert paints == 0, f"still material repainted the menu: {paints} paints"
                assert empty_pixel(rect) == still_pixel, "still material changed its sampled pixel"

                rect = reopen(material(True, projected=True, animated=True))
                assert hits(rect) == projected_hits
                frames, paints, commits, skipped = idle()
                assert frames >= 10, f"projected smoke received only {frames} frame callbacks"
                assert paints == 0, f"the menu repainted {paints} times during drift"

                # Disable Start projection while its smoke is running. The old
                # material must leave the frame hub; the theme fill returns.
                rect = live_reload(material(True, projected=False, animated=True))
                assert hits(rect) == normal_hits, "live projection-off changed input"
                assert empty_pixel(rect) == normal_pixel, "live projection-off kept smoke"
                time.sleep(.25)
                frames, paints, commits, skipped = idle()
                assert commits == 0 and paints == 0, f"retired smoke kept drawing: {commits} commits, {paints} paints"

                # Re-enable projection on the same surface: smoke resumes.
                rect = live_reload(material(True, projected=True, animated=True))
                assert hits(rect) == projected_hits
                frames, paints, commits, skipped = idle()
                assert frames >= 10, "live projection-on did not receive frame callbacks"
                assert paints == 0, "live projection-on rebuilt the menu during drift"

                # A focused search caret normally keeps the output awake for
                # ten seconds. Blink is disabled above so this isolates drift.
                # Reduced motion stops the drift but does not remove the fill.
                reopen(material(True, projected=True, animated=True, reduced=True))
                time.sleep(.25)
                assert ipc.get_perf()["anim_reduced_motion"], "reduced motion config not active"
                frames, paints, commits, skipped = idle()
                if commits or paints:
                    print("REDUCED MOTION DIAGNOSTICS:", ipc.get_perf(), flush=True)
                    print("LIVE ANIMATIONS:", ipc.query("get_animations"), flush=True)
                assert commits == 0 and paints == 0, (f"reduced motion still drew: {commits} commits, "
                                                       f"{paints} paints, {frames} frames, {skipped} skipped")

                for preset in ("clear", "frosted"):
                    rect = reopen(material(True, projected=True, preset=preset))
                    assert hits(rect) == projected_hits, preset

                rect = reopen(material(False))
                assert hits(rect) == normal_hits
                assert empty_pixel(rect) == normal_pixel
                print("popup material / Start projection policy: ok")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.binary, args.scale)
