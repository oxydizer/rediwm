#!/usr/bin/env python3
"""Battery popup with fake sysfs and a private PowerProfiles bus."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from PIL import Image, ImageChops
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from ui_driver import UIDriver
from power_profiles import start_fake, stop_fake, read_line, command, wait_for, log_text


def run(scale, gold=False, top=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-battery-") as directory:
        root = Path(directory)
        hook = root / "battery.so"
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", str(Path(__file__).with_name("battery_hook.c")), "-ldl", "-o", str(hook)], check=True)
        for state, percent, details in (("Full", 100, True), ("Discharging", 10, False), ("Charging", 72, True)):
            tmp = root / state
            tmp.mkdir(mode=0o700)
            supply = tmp / "power_supply" / "BAT0"
            supply.mkdir(parents=True)
            (supply / "scope").write_text("System\n")
            readings = f"POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_CAPACITY={percent}\nPOWER_SUPPLY_STATUS={state}\n" + (
                "POWER_SUPPLY_ENERGY_FULL=57000000\nPOWER_SUPPLY_ENERGY_FULL_DESIGN=90000000\nPOWER_SUPPLY_CYCLE_COUNT=482\n" if details else "")
            if state == "Charging":
                readings += "POWER_SUPPLY_ENERGY_NOW=40000000\nPOWER_SUPPLY_POWER_NOW=12000000\n"
            elif state == "Discharging":
                readings += "POWER_SUPPLY_CHARGE_NOW=3000000\nPOWER_SUPPLY_CURRENT_NOW=2000000\n"
            (supply / "uevent").write_text(readings)
            # Pixel comparisons inside the panel run with animations on: the
            # projection's drifting smoke shows through it, so keep it off.
            config = '[compositor]\nxwayland = false\npopup_projection = false\ntaskbar_position = "' + ('top' if top else 'bottom') + '"\n'
            if gold:
                config += '[theme]\nbase = "gold"\n'
            fake = start_fake()
            process, log = spawn_compositor(tmp, outputs=int(os.environ.get("REDIWM_TEST_OUTPUTS", "1")), scale=scale, renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"), config_content=config, env_extra={
                "LD_PRELOAD": str(hook), "REDIWM_TEST_BATTERY_DIR": str(supply.parent),
                "DBUS_SYSTEM_BUS_ADDRESS": os.environ["DBUS_SESSION_BUS_ADDRESS"],
                "DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp),
            })
            try:
                with IPCClient(tmp, timeout=15) as ipc:
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                    wait_for(lambda: "active profile balanced" in log_text(tmp), "power profile baseline")
                    warnings = [n for n in ipc.get_notifications()["history"] if n["summary"] == "Low battery"]
                    assert len(warnings) == (1 if state == "Discharging" else 0), warnings
                    if warnings:
                        assert warnings[0]["body"] == "Battery is at 10%. Plug in your charger."
                        assert warnings[0]["urgency"] == 2
                        ipc.dismiss_notification(warnings[0]["id"])
                    ui = UIDriver(ipc)
                    output = ipc.get_outputs()[0]

                    def center(box):
                        return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2

                    def popup_nodes():
                        try:
                            return ipc.get_widget_tree("battery_popup")["widgets"]
                        except IPCError as exc:
                            if str(exc) == "PanelNotOpen":
                                return []
                            raise

                    def settled_popup():
                        return next((node for node in popup_nodes()
                                     if node["path"] == "battery_popup" and node["visible"]), None)

                    def open_battery():
                        ui.panel_click("taskbar", "tray_battery")
                        return wait_for(settled_popup, "settled Battery popup")["global_box"]

                    popup_box = open_battery()
                    # Sample the artwork relative to the live popup bounds.
                    origin = popup_box["x"], popup_box["y"]
                    factor = popup_box["width"] / 368

                    def capture(name):
                        ipc.wait_for_frame()
                        path = tmp / (name + ".png")
                        path.unlink(missing_ok=True)
                        ipc.screenshot(str(path))
                        with Image.open(path) as image:
                            return image.convert("RGB").copy()

                    # Keep hover outside the profile rows in all checkbox samples.
                    # The click still leaves Performance as the keyboard focus.
                    quiet_point = (round(origin[0] + popup_box["width"] / 2),
                                   round(origin[1] + 180 * factor))
                    ipc.move_cursor(*quiet_point)
                    initial = capture("initial")
                    initial.save(f"/tmp/rediwm-battery-{state}-{scale}{'-gold' if gold else ''}{'-top' if top else ''}.png")
                    if gold:
                        raster = float(scale)
                        x, y = round((origin[0] + 24 * factor) * raster), round((origin[1] + 295 * factor) * raster)
                        red, green, blue = initial.getpixel((x, y))
                        assert red > 190 and green > 180 and blue > 155, ("Gold detail card", (red, green, blue))

                    if state == "Charging":
                        # Rate changes with the same percentage must repaint an open
                        # popup on the existing minute tick, without input/events.
                        (supply / "uevent").write_text(readings.replace("POWER_SUPPLY_POWER_NOW=12000000", "POWER_SUPPLY_POWER_NOW=24000000"))
                        time.sleep(60 - time.time() % 60 + 0.2)
                        refreshed = capture("estimate-refreshed")
                        pixelscale = initial.width / output["logical_width"]
                        estimate_box = tuple(round(v * pixelscale) for v in (
                            origin[0] + 125 * factor, origin[1] + 38 * factor,
                            origin[0] + 345 * factor, origin[1] + 58 * factor))
                        assert ImageChops.difference(initial.crop(estimate_box), refreshed.crop(estimate_box)).getbbox(), "time estimate did not refresh on the minute tick"

                    # Click selection and external changes both update the check.
                    ui.panel_click("battery_popup", "performance")
                    assert read_line(fake) == {"set": "performance"}
                    wait_for(lambda: "changed to performance" in log_text(tmp), "selection confirmed")
                    ipc.move_cursor(*quiet_point)
                    pixelscale = initial.width / output["logical_width"]
                    balanced_row = ui.panel_target("battery_popup", "balanced")["global_box"]
                    # The checkbox starts 8 logical units inside the row and
                    # is centered vertically. Sample its interior, not the
                    # antialiased outline or neighboring pixels.
                    row_scale = balanced_row["height"] / 32
                    check_box = tuple(round(v * pixelscale) for v in (
                        balanced_row["x"] + 12 * row_scale,
                        balanced_row["y"] + 11 * row_scale,
                        balanced_row["x"] + 23 * row_scale,
                        balanced_row["y"] + 21 * row_scale))
                    baseline_check = initial.crop(check_box)

                    def distance(a, b):
                        # Mean absolute difference per RGB channel. Require a
                        # clear change; tiny fractional-scale raster changes
                        # are not evidence that a checkbox changed state.
                        bands = ImageChops.difference(a, b).split()
                        return sum(sum(value * count for value, count in enumerate(band.histogram()))
                                   for band in bands) / (a.width * a.height * len(bands))

                    def deselected():
                        sample = capture("selected").crop(check_box)
                        return sample if distance(baseline_check, sample) >= 12 else None

                    no_check = wait_for(deselected, "Balanced checkbox did not disappear")
                    command(fake, "external", "balanced")
                    wait_for(lambda: "changed to balanced" in log_text(tmp), "external update")
                    def restored():
                        sample = capture("external").crop(check_box)
                        return 2 * distance(baseline_check, sample) < distance(no_check, sample)

                    wait_for(restored, "external change did not restore Balanced checkbox")

                    # Keyboard navigation uses the same confirmed selection path.
                    ipc.key_down_up(103)  # Up from the focused performance row.
                    ipc.key_down_up(103)  # Power Saver.
                    ipc.key_down_up(28)
                    assert read_line(fake) == {"set": "power-saver"}

                    # Disabled choices cannot submit a request after service restart.
                    stop_fake(fake)
                    wait_for(lambda: "service left the bus" in log_text(tmp), "service loss")
                    rows_box = tuple(round(v * pixelscale) for v in (
                        origin[0] + 20 * factor, origin[1] + 366 * factor,
                        origin[0] + 348 * factor, origin[1] + 462 * factor))
                    assert ImageChops.difference(initial.crop(rows_box), capture("lost").crop(rows_box)).getbbox(), "no notice when the service is gone"
                    fake = start_fake(offered="power-saver,balanced")
                    wait_for(lambda: log_text(tmp).count("active profile balanced") == 2, "restarted service")
                    # Deliberately bypass the helper's disabled-state guard to
                    # exercise rejection by the actual pointer handler.
                    disabled, = [node for node in popup_nodes()
                                 if node.get("semantic_id") == "performance"]
                    assert disabled["visible"] and disabled["is_disabled"] and not disabled["clipped"], disabled
                    disabled_box = disabled["global_box"]
                    assert disabled_box["width"] > 0 and disabled_box["height"] > 0, disabled
                    point = center(disabled_box)
                    assert ipc.hit_test(*point)["target_type"] == "battery_popup"
                    ipc.click_at(*point)
                    ui.panel_click("battery_popup", "power-saver")
                    assert read_line(fake) == {"set": "power-saver"}, "unsupported profile was requested"

                    def click_outside():
                        panel = settled_popup()["global_box"]
                        # The panel leaves a margin inside the output. Click
                        # in that margin, level with the panel and off the bar.
                        assert panel["x"] > output["x"], (panel, output)
                        point = (output["x"] + (panel["x"] - output["x"]) // 2, center(panel)[1])
                        assert ipc.hit_test(*point)["target_type"] != "battery_popup"
                        ipc.click_at(*point)

                    for dismiss in (lambda: ipc.key_down_up(1),
                                    lambda: ui.panel_click("taskbar", "tray_battery"), click_outside):
                        dismiss()
                        assert not popup_nodes(), "Battery popup did not close"
                        open_battery()
                    ui.panel_click("taskbar", "clock")
                    assert not popup_nodes(), "Clock did not close the Battery popup"
                    open_battery()
                    # Hiding the taskbar anchor on reload closes its popup.
                    (tmp / "rediwm-config.toml").write_text('[compositor]\nxwayland = false\npopup_projection = false\ntaskbar_items = ["-battery", "volume", "network", "clock"]\n')
                    wait_for(lambda: not popup_nodes(), "hidden battery closes popup")
                    print(f"PASS: {state}, details={details}, scale={scale}: popup, checkbox, keyboard, service loss and dismissal")
            finally:
                stop_process(process)
                log.close()
                stop_fake(fake)


if __name__ == "__main__":
    if not os.environ.get("REDIWM_BATTERY_PRIVATE_BUS"):
        os.execvpe("dbus-run-session", ["dbus-run-session", "--", sys.executable, __file__, *sys.argv[1:]], {**os.environ, "REDIWM_BATTERY_PRIVATE_BUS": "1"})
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", default="1")
    parser.add_argument("--gold", action="store_true")
    parser.add_argument("--top", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    run(args.scale, args.gold, args.top)
