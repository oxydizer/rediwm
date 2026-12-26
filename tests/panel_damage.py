#!/usr/bin/env python3
"""Isolated panel invalidation and repaint-history checks, including fractional scale."""
import argparse
from itertools import count
import json
from pathlib import Path
import tempfile
import time

from PIL import Image, ImageChops
from desktop_zoom import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


def settings_tab(page):
    # The content pane can also contain a widget named after the page.
    return f"control_center/settings_sidebar/nav/{page}"


def wait_for_wallpaper_thumbnails(ipc, tmp, scale, colors):
    """Compare paints with the same decoded thumbnails, not with placeholders."""
    nodes = ipc.get_widget_tree("control_center")["widgets"]
    points = []
    for index in range(len(colors)):
        name = f"wallpaper_tile_{index}"
        matches = [node for node in nodes if node.get("name") == name]
        assert len(matches) == 1 and matches[0]["visible"], (name, matches)
        tile = matches[0]["global_box"]
        # Sample inside the image, above the checkbox, even when the bottom
        # of the tile is clipped by the Appearance viewport.
        points.append((round((tile["x"] + 12) * float(scale)),
                       round((tile["y"] + 12) * float(scale))))
    shots = count()

    def decoded():
        path = tmp / f"settings-wallpaper-{next(shots)}.png"
        ipc.screenshot(str(path))
        with Image.open(path) as image:
            rgb = image.convert("RGB")
            return all(rgb.getpixel(point) == color for point, color in zip(points, colors))

    wait_for(decoded, "Appearance did not paint both fixture wallpaper thumbnails")


def settings_resize(ipc, tmp, scale, wallpaper_colors):
    """Resize once per frame, including navigation and page breakpoints."""
    ui = UIDriver(ipc)
    ipc.open_control_center()
    ui.wait_settled("control_center")
    window = next(w for w in ipc.get_windows() if w.get("app_id") == "rediwm-settings")
    ipc.move_cursor(2, 2)
    for page in ("general", "appearance", "input", "desktop", "shortcuts", "network", "bluetooth"):
        ui.panel_click("control_center", settings_tab(page))
        ipc.move_cursor(2, 2)
        ui.wait_settled("control_center")
        assert ipc.get_shell_state()["control_center"]["category"] == page
        # Warm both released-buffer slots at the largest size first.
        for width in (1120, 1119, 1120):
            ipc.action("set_window_size", {"id": window["id"], "width": width, "height": 560})
            ui.wait_settled("control_center")
        if page == "appearance":
            wait_for_wallpaper_thumbnails(ipc, tmp, scale, wallpaper_colors)
        ipc.action("reset_panel_stats")
        sizes = (1100, 1050, 1020, 990, 920, 890, 770, 740, 670, 650, 630, 660, 760, 900, 1000, 1100)
        for width in sizes:
            ipc.action("set_window_size", {"id": window["id"], "width": width, "height": 540})
            ui.wait_settled("control_center")
        ipc.wait_for("window_geometry_settled", window_id=window["id"])
        time.sleep(.4)  # The frame grows into the last size.
        stats = ipc.action("get_panel_stats")
        assert stats["paints"] <= len(sizes), (page, "duplicate resize paints", stats)
        assert stats["allocated_bytes"] == 0, (page, "resize discarded reusable storage", stats)
        box = ipc.get_shell_state()["control_center"]["box"]
        assert box["width"] == 1100 and box["height"] == 540, (page, box)
        def pixels(name):
            path = tmp / (page + "-" + name + ".png")
            ipc.screenshot(str(path))
            with Image.open(path) as image:
                return image.convert("RGB").crop(tuple(round(v * float(scale)) for v in (
                    box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])))
        def widget_layout():
            return {node["path"]: (node["box"], node["visible"], node["clipped"])
                    for node in ui.widgets("control_center") if node.get("path")}

        retained = pixels("resized")
        retained_layout = widget_layout()
        # Selecting the same page forces a complete tree rebuild. Its pixels
        # must match the tree retained through all the resize breakpoints.
        ui.panel_click("control_center", settings_tab(page))
        ipc.move_cursor(2, 2)
        ui.wait_settled("control_center")
        rebuilt = pixels("rebuilt")
        delta = ImageChops.difference(retained, rebuilt)
        bounds = delta.getbbox()
        if bounds is not None:
            fresh_layout = widget_layout()
            changed_paths = sorted(path for path in retained_layout.keys() | fresh_layout.keys()
                                   if retained_layout.get(path) != fresh_layout.get(path))
            raise AssertionError(
                f"{page} resize differs from fresh layout: bbox={bounds}, "
                f"changed_pixels={sum(pixel != (0, 0, 0) for pixel in delta.getdata())}, "
                f"changed_widgets={len(changed_paths)} {changed_paths[:4]}"
            )
    ipc.close_window(window["id"])
    ui.wait_absent("control_center")


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-panel-damage-") as directory:
        tmp = Path(directory)
        pictures = tmp / "pictures"
        pictures.mkdir()
        wallpaper_colors = ((24, 112, 176), (180, 66, 108))
        for index, color in enumerate(wallpaper_colors):
            Image.new("RGB", (64, 36), color).save(pictures / f"wallpaper-{index}.png")
        wallpaper = json.dumps(str(pictures / "wallpaper-0.png"))
        process, log = spawn_compositor(
            tmp, scale=scale,
            # Moving over padding can still light a nearby control. This
            # fixture tests no-op motion and ordinary hover, not proximity.
            config_content=(f"[compositor]\nwallpaper = {wallpaper}\n[input]\n"
                            "[theme]\nbutton_hover_glow_enabled = false\n"),
            env_extra={"DBUS_SESSION_BUS_ADDRESS": ""},
        )
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("catalog_published", timeout_ms=10000)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                settings_resize(ipc, tmp, scale, wallpaper_colors)
                ipc.action('set_anim_time', {"ms": 1000})
                for panel, action in (("start_menu", "open_start_menu"), ("control_center", "open_control_center"), ("power_menu", "open_power_menu")):
                    ipc.action(action)
                    ipc.action('set_anim_time', {"ms": 2000})
                    ipc.wait_for_frame()
                    box = ipc.get_shell_state()[panel]["box"]
                    padding = (box["x"] + 10, box["y"] + 10)
                    ipc.move_cursor(*padding)
                    # Allow the real icon worker to finish. Start the power
                    # menu snapshots just after its first one-second uptime
                    # refresh, which runs independently of the pinned clock.
                    time.sleep(1.1 if panel == "power_menu" else .8)

                    def stats():
                        return ipc.action('get_panel_stats')["paints"]

                    def capture(name):
                        path = tmp / f"{panel}-{name}.png"
                        ipc.screenshot(str(path))
                        with Image.open(path) as image:
                            s = float(scale)
                            return image.convert("RGB").crop(tuple(round(v * s) for v in (
                                box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])))

                    baseline = capture("baseline")
                    ipc.action('reset_panel_stats')
                    for n in range(30):
                        ipc.move_cursor(padding[0] + n % 3, padding[1])
                        time.sleep(.005)
                    ipc.move_cursor(*padding)
                    time.sleep(.1)
                    assert stats() == 0, (panel, "unchanged padding repainted", stats())
                    assert ImageChops.difference(baseline, capture("padding")).getbbox() is None, (panel, "unchanged padding pixels differ")

                    # Traverse controls/rows and reverse to the original
                    # state using recycled buffers with different histories.
                    for fraction in (.25, .5, .75, .5, .25):
                        ipc.move_cursor(round(box["x"] + box["width"] * (.3 if panel == "power_menu" else .5)),
                                        round(box["y"] + box["height"] * fraction))
                        time.sleep(.04)
                        ipc.move_cursor(*padding)
                        time.sleep(.04)
                    ipc.wait_for_frame()
                    restored = capture("restored")
                    assert ImageChops.difference(baseline, restored).getbbox() is None, (panel, "hover left stale pixels")
                    if panel != "control_center":
                        assert stats() > 0, (panel, "hover fixture did not change any controls")
                    if panel != "power_menu":
                        ipc.action('reset_panel_stats')
                        ipc.scroll(0, -40)
                        time.sleep(.1)
                        assert stats() == 0, (panel, "clamped scroll repainted")
                        for delta in (40, 80, -80, -40):
                            ipc.scroll(0, delta)
                            time.sleep(.05)
                        if panel == "control_center":
                            # Its glide and wheel acceleration run on its own
                            # clock: go all the way back.
                            ipc.scroll(0, -400)
                            ipc.wait_for_panel_settled("control_center")
                            time.sleep(1.5)  # The bar's highlight fades.
                        assert ImageChops.difference(baseline, capture("scroll-restored")).getbbox() is None, (panel, "scroll left stale pixels")
                    ipc.key_down_up(1)  # Escape
                    ipc.action('set_anim_time', {"ms": 3000})
                    ipc.wait_for_frame()
                    ipc.action('set_anim_time', {"ms": 1000})
                assert ipc.get_perf()["output_failed_commits"] == 0
            print(f"PASS: panel no-op motion and exact repaint history at scale {scale}")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-3000:])
            raise
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", default="1")
    scale = parser.parse_args().scale
    run(scale)
