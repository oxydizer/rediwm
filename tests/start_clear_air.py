#!/usr/bin/env python3
"""Check that Start adapts tile and row labels without recoloring the search field."""
import argparse
from pathlib import Path
import tempfile
import time

from PIL import Image, ImageChops

from calendar_contrast import CONFIG, rgb_pixels
from ipc_client import IPCClient, spawn_compositor, stop_process


def run(binary, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-start-clear-air-") as directory:
        tmp = Path(directory)
        data = tmp / "data"
        applications = data / "applications"
        applications.mkdir(parents=True)
        label = "Zebra Contrast"
        (applications / "fixture.desktop").write_text(
            f"[Desktop Entry]\nType=Application\nName={label}\nExec=/usr/bin/true\n")
        launcher = tmp / "state" / "rediwm" / "launcher"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("P\tfixture.desktop\n")
        env = {
            "LC_ALL": "C",
            "XDG_DATA_HOME": str(data),
            "XDG_DATA_DIRS": str(tmp / "empty"),
            "XDG_STATE_HOME": str(tmp / "state"),
            "DBUS_SESSION_BUS_ADDRESS": "",
        }
        config = CONFIG.format(projected="false").replace(
            "xwayland = false\n", "xwayland = false\nstart_projection = true\n")
        config += "[input]\ncaret_blink_ms = 0\n"
        process, log = spawn_compositor(tmp, binary=binary, scale=scale, config_content=config, env_extra=env)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("catalog_published", timeout_ms=10000)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                status = ipc.query("get_config_status")
                assert status.get("config_path") == str(tmp / "rediwm-config.toml"), status

                def backdrop(gray):
                    wallpaper = tmp / f"{gray}.png"
                    Image.new("RGB", (64, 64), (gray,) * 3).save(wallpaper)
                    ipc.action("set_wallpaper", {"path": str(wallpaper), "persist": False})
                    deadline = time.monotonic() + 10
                    while ipc.query("get_wallpaper").get("displayed_path") != str(wallpaper):
                        assert time.monotonic() < deadline, "wallpaper did not present"
                        time.sleep(.05)

                def snapshot(name):
                    path = tmp / (name + ".png")
                    ipc.screenshot(str(path))
                    with Image.open(path) as image:
                        return image.convert("RGB")

                def crop(widget, dx=0, dy=0):
                    b = widget["global_box"]
                    return tuple(round(v * float(scale)) for v in (
                        b["x"] + dx, b["y"] + dy, b["x"] + b["width"] - dx, b["y"] + b["height"] - dy))

                def switched(dark, light, box):
                    return sum(min(a) > 170 and max(b) < 85 for a, b in zip(
                        rgb_pixels(dark.crop(box)), rgb_pixels(light.crop(box))))

                backdrop(24)
                ipc.move_cursor(0, 0)
                ipc.open_start_menu()
                ipc.wait_for("menu_opened", timeout_ms=5000)
                ipc.wait_for_panel_settled("start_menu", timeout_ms=5000)
                widgets = ipc.get_widget_tree("start_menu")["widgets"]
                tile_label = next(w for w in widgets if w["role"] == "text" and w.get("label") == label and w["visible"])
                assert not any(w.get("name") == "tile_launch" and w["role"] == "button" and w["visible"] for w in widgets)
                tile_label_box = crop(tile_label)
                tile_dark = snapshot("tile-dark")
                backdrop(235)
                tile_light = snapshot("tile-light")
                tile_matches = switched(tile_dark, tile_light, tile_label_box)
                assert tile_matches >= 8, f"only {tile_matches} tile label pixels switched from light to dark"
                backdrop(24)
                # A controlled single match gives the same row on every host.
                ipc.key_down_up(44)
                ipc.wait_for_panel_settled("start_menu", timeout_ms=5000)
                widgets = ipc.get_widget_tree("start_menu")["widgets"]
                app = next((w for w in widgets if w["role"] == "text" and w.get("label") == label and w["visible"]), None)
                assert app is not None, widgets
                field = next(w for w in widgets if w.get("name") == "search_input")
                app_box = crop(app)
                field_box = crop(field, dx=20, dy=8)
                box = app["global_box"]
                probe = (box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                hit = ipc.hit_test(*probe)
                dark = snapshot("dark")

                backdrop(235)
                light = snapshot("light")
                matched = switched(dark, light, app_box)
                assert matched >= 12, f"only {matched} Start name pixels switched from light to dark"
                assert ImageChops.difference(dark.crop(field_box), light.crop(field_box)).getbbox() is None, (
                    "the opaque search field changed with the wallpaper")
                assert ipc.hit_test(*probe) == hit, "the foreground layer changed Start hit testing"
                print(f"PASS: Start Clear Air contrast at scale {scale} ({matched} switched glyph pixels)")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--scale", default="1")
    args = parser.parse_args()
    run(args.binary, args.scale)
