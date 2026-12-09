#!/usr/bin/env python3
"""Widget projection on the projected Start menu.

The laser lights the control under the pointer as soon as the menu has
grown open (with the emitter's own beams off): an outline appears just
outside it, nothing washes over it, input lands where it did, the beams
animate without repainting the menu, and they retract when the pointer
leaves. Needs the GLES2 ribbon program.
"""
import argparse
import time
from pathlib import Path
import tempfile
from ipc_client import IPCClient, spawn_compositor, stop_process

# Emitter beams off: widget projection must not depend on them, and the
# opening's tracing rays then cannot cross the sampled pixels.
BASE = ('[compositor]\nxwayland = false\ntaskbar_previews = false\npopup_projection = false\n'
        'start_projection = true\nprojection_opening = "grow"\nprojection_motion = "off"\n'
        'projection_beams = false\n')


def config(focus):
    return BASE + f'projection_widget_focus = {str(focus).lower()}\n'


def centre(box):
    return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2


def run(binary, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-widget-projection-") as directory:
        tmp = Path(directory)
        config_path = tmp / "rediwm-config.toml"
        process, log = spawn_compositor(tmp, scale=scale, config_content=config(True), binary=binary)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                factor = float(scale)

                def pixel(x, y):
                    res = ipc.sample_pixels(round(x * factor), round(y * factor))
                    return res.get("SamplePixels", res)["pixels"][0]

                def open_menu(focus):
                    if ipc.get_shell_state()["start_menu"] is not None:
                        ipc.close_panel("start_menu")
                        ipc.wait_for("menu_closed", timeout_ms=5000)
                    config_path.write_text(config(focus))
                    ipc.reload_config()
                    ipc.wait_for_frame()
                    ipc.open_start_menu()
                    ipc.wait_for_panel_settled("start_menu")
                    # Hover answers once the menu has grown open, while its
                    # outline is still tracing (about 1.4 s): no long wait.
                    time.sleep(0.1)
                    return {w["path"]: w for w in ipc.get_widget_tree("start_menu")["widgets"] if w["path"]}

                def look_at(box, outside):
                    ipc.move_cursor(*centre(box))
                    # Eased in within 140 ms.
                    time.sleep(0.3)
                    ipc.wait_for_frame()
                    # Just outside the control's top edge, and its middle.
                    return pixel(box["x"] + box["width"] // 2, box["y"] - 2), pixel(*centre(box)), \
                        [ipc.hit_test(*p).get("target_type") for p in outside]

                widgets = open_menu(False)
                button = widgets["start_menu/footer/views/view_all"]["global_box"]
                other = widgets["start_menu/footer/views/view_home"]["global_box"]
                menu = ipc.get_shell_state()["start_menu"]["box"]
                probes = [centre(button), centre(other), (menu["x"] + 10, menu["y"] + 10)]
                plain_edge, plain_middle, plain_hits = look_at(button, probes)

                widgets = open_menu(True)
                lit_edge, lit_middle, lit_hits = look_at(button, probes)
                assert lit_hits == plain_hits, "widget projection changed where input lands"
                assert lit_edge != plain_edge, "no outline around the hovered control"
                # No fill over the control: its middle keeps its colour.
                channels = lambda p: [(p >> s) & 0xFF for s in (16, 8, 0)]
                worst = max(abs(a - b) for a, b in zip(channels(lit_middle), channels(plain_middle)))
                assert worst <= 24, f"the beams washed over the control ({worst})"

                # Settled on a control, the beams drift without repainting the menu.
                ipc.reset_perf()
                time.sleep(1)
                assert ipc.get_perf()["panel_paints"] == 0, "the menu repainted while only the beams moved"

                # To the next control, then away: the beams retract.
                ipc.move_cursor(*centre(other))
                time.sleep(0.5)
                ipc.move_cursor(menu["x"] + menu["width"] + 40, menu["y"] + 10)
                time.sleep(0.6)
                ipc.wait_for_frame()
                assert pixel(button["x"] + button["width"] // 2, button["y"] - 2) == plain_edge, "the outline stayed after the pointer left"
                print("widget projection: ok")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.binary, args.scale)
