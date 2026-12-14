#!/usr/bin/env python3
"""Widget projection on the projected Start menu.

The laser lights the control under the pointer as soon as the menu has
grown open, even with emitter smoke and popup materials off. A faint cone
reaches the control, an outline appears outside it, and input lands where
it did. The effect does not repaint the menu or remain after the pointer
leaves. Needs the GLES2 ribbon program.
"""
import argparse
import time
from pathlib import Path
import tempfile
from ipc_client import IPCClient, spawn_compositor, stop_process

# Isolate hover projection from emitter smoke and the animated outer trace.
BASE = ('[compositor]\nxwayland = false\ntaskbar_previews = false\npopup_projection = false\n'
        'start_projection = true\nprojection_opening = "grow"\nprojection_motion = "off"\n'
        'taskbar_position = "bottom"\nprojection_beams = false\npopup_material_enabled = false\n'
        'projection_haze = 1.0\nprojection_outline_trace = false\ntext_field_focus_trace = false\n')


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
                    ipc.wait_for_frame()
                    return {w["path"]: w for w in ipc.get_widget_tree("start_menu")["widgets"] if w["path"]}

                def edge_pixels(box):
                    # Sample the thin rim and its falloff rather than one
                    # pixel at the edge of the softer glow.
                    mid = box["x"] + box["width"] // 2
                    return [pixel(mid + dx, box["y"] - dy) for dx in (-2, 0, 2) for dy in (1, 2, 3)]

                def look_at(box, outside):
                    ipc.move_cursor(*centre(box))
                    # Eased in within 140 ms.
                    time.sleep(0.3)
                    ipc.wait_for_frame()
                    # Just outside the control's top edge, and its middle.
                    return edge_pixels(box), pixel(*centre(box)), \
                        [ipc.hit_test(*p).get("target_type") for p in outside]

                widgets = open_menu(False)
                button = widgets["start_menu/footer/views/view_all"]["global_box"]
                other = widgets["start_menu/footer/views/view_home"]["global_box"]
                shell = ipc.get_shell_state()
                menu = shell["start_menu"]["box"]
                start = shell["taskbars"][0]["start_button_box"]
                menu_bottom = menu["y"] + menu["height"]
                assert start["y"] - menu_bottom >= 6, "no clear gap below the menu"
                src_x = start["x"] + start["width"] / 2
                dst_x, dst_y = centre(button)

                def cone_pixels():
                    # Read outside both the menu and the taskbar. Only the
                    # independent hover cone can change these pixels.
                    pixels = []
                    for y in range(menu_bottom + 3, start["y"] - 1):
                        t = (start["y"] - y) / (start["y"] - dst_y)
                        x = src_x + t * (dst_x - src_x)
                        width = max(2, round(t * button["width"] / 2 * factor))
                        res = ipc.sample_pixels(round(x * factor) - width // 2,
                                                round(y * factor), width, 1)
                        pixels.extend(res.get("SamplePixels", res)["pixels"])
                    return pixels

                probes = [centre(button), centre(other), (menu["x"] + 10, menu["y"] + 10)]
                plain_edge, plain_middle, plain_hits = look_at(button, probes)
                plain_cone = cone_pixels()

                open_menu(True)
                lit_edge, lit_middle, lit_hits = look_at(button, probes)
                assert cone_pixels() != plain_cone, "no hover cone with emitter smoke off"
                assert lit_hits == plain_hits, "widget projection changed where input lands"
                assert lit_edge != plain_edge, "no outline around the hovered control"
                # No fill over the control: its middle keeps its colour.
                channels = lambda p: [(p >> s) & 0xFF for s in (16, 8, 0)]
                worst = max(abs(a - b) for a, b in zip(channels(lit_middle), channels(plain_middle)))
                assert worst <= 24, f"the effect washed over the control ({worst})"

                # A settled focus outline should not repaint the menu.
                ipc.reset_perf()
                time.sleep(1)
                assert ipc.get_perf()["panel_paints"] == 0, "the menu repainted with a settled hover outline"

                # Move to the next control, then away. The outline retracts.
                ipc.move_cursor(*centre(other))
                time.sleep(0.5)
                ipc.move_cursor(menu["x"] + menu["width"] + 40, menu["y"] + 10)
                time.sleep(0.6)
                ipc.wait_for_frame()
                assert edge_pixels(button) == plain_edge, "the outline stayed after the pointer left"
                assert cone_pixels() == plain_cone, "the hover cone stayed after the pointer left"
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
