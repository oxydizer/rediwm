#!/usr/bin/env python3
"""Clock popup navigation and dismissal, isolated from the host desktop."""
import argparse
import json
import os
import subprocess
import sys
from hardware_keys import wait
from pathlib import Path
import tempfile
import time
import tomllib
from ui_driver import UIDriver
from PIL import Image, ImageChops
from ipc_client import IPCClient, spawn_compositor, stop_process


FORMAT_LOCALE = "de_DE.UTF-8"


def german_locale(tmp):
    locales = tmp / "locales"
    locales.mkdir()
    subprocess.run(["localedef", "--no-archive", "-i", "de_DE", "-f", "UTF-8",
                    str(locales / FORMAT_LOCALE)], check=True, capture_output=True)
    return locales


def regional_names(scale):
    """Private German LC_TIME data exercises formats independently of UI language."""
    with tempfile.TemporaryDirectory(prefix="rediwm-calendar-locale-") as directory:
        tmp = Path(directory)
        locales = german_locale(tmp)
        config = ('[compositor]\nxwayland = false\n[animations]\nenabled = false\n'
                  '[region]\nlanguage = "C"\nformats = "C"\n')
        process, log = spawn_compositor(tmp, scale=scale, config_content=config,
                                       env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "LOCPATH": str(locales),
                                                  "LC_ALL": "C", "LANGUAGE": "en", "TZ": "UTC"})
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                UIDriver(ipc).panel_click("taskbar", "taskbar/clock")
                ipc.wait_for_frame()
                # Some months have identical names in English and German.
                # February/Februar makes the name assertion independent of date.
                for _ in range((2 - time.gmtime().tm_mon) % 12):
                    ipc.key_down_up(106)
                ipc.wait_for_frame()

                def capture_regions():
                    taskbar = ipc.get_shell_state()["taskbars"][0]
                    clock = next(i["box"] for i in taskbar["right_items"] if i["name"] == "clock")
                    probe = (clock["x"] + clock["width"] // 2, taskbar["box"]["y"] - 50)
                    hit = ipc.hit_test(*probe)
                    assert hit["target_type"] == "calendar", hit
                    left, top = probe[0] - hit["local_x"], probe[1] - hit["local_y"]
                    path = tmp / f"regional-{time.monotonic_ns()}.png"
                    ipc.wait_for_frame()
                    ipc.screenshot(str(path))
                    with Image.open(path) as image:
                        return [image.convert("RGB").crop(tuple(round(v * float(scale)) for v in
                                      (left + x, top + y, left + x + width, top + y + height)))
                                for x, y, width, height in ((24, 65, 320, 25), (24, 116, 238, 32),
                                                          (20, 158, 329, 30), (20, 190, 329, 180))]

                english = capture_regions()
                cfg_path = tmp / "rediwm-config.toml"
                cfg_path.write_text(config.replace('formats = "C"', 'formats = "de_DE.UTF-8"'))
                ipc.reload_config()
                german = capture_regions()
                for label, before, after in zip(("long date", "month title", "weekday names"), english, german):
                    assert ImageChops.difference(before, after).getbbox(), f"calendar {label} ignored German formats"
                assert not ImageChops.difference(english[3], german[3]).getbbox(), "regional names changed the date grid"
                cfg_path.write_text(config)
                ipc.reload_config()
                for before, after in zip(english, capture_regions()):
                    assert not ImageChops.difference(before, after).getbbox(), "calendar did not restore C formats"
            print(f"PASS: private German calendar names and live formats reload at scale {scale}")
        except Exception:
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            stop_process(process)
            log.close()


def wait_region_save(ipc, cfg_path, generation, name, expected):
    # Wrap a matching value so false and empty strings are not treated as
    # pending by the test harness.
    def matches():
        status = ipc.get_config()
        value = tomllib.loads(cfg_path.read_text()).get("region", {}).get(name)
        if status["generation"] > generation and status["last_reload_result"] == "ok" and expected(value):
            return (value,)
        return None

    return wait(matches, f"applied region setting {name}")[0]


def current_clock_box(ipc):
    return next(i["box"] for i in ipc.get_shell_state()["taskbars"][0]["right_items"] if i["name"] == "clock")


def clock_crop(ipc, capture, scale):
    box = current_clock_box(ipc)
    return capture().crop(tuple(round(v * float(scale)) for v in
                                (box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])))


def ink(image):
    return image.convert("L").point(lambda value: 255 if value > 150 else 0).getbbox()


def set_date_position(ipc, ui, cfg_path, key, expected):
    ui.click(ui.scroll_into_view("clock_date_position"), panel="control_center")
    ipc.key_press(key)
    generation = ipc.get_config()["generation"]
    ipc.key_press("Return")
    wait_region_save(ipc, cfg_path, generation, "clock_date_position", lambda value: value == expected)


def check_below(image, scale):
    split = image.height // 2
    for line in (image.crop((0, 0, image.width, split)), image.crop((0, split, image.width, image.height))):
        bounds = ink(line)
        assert bounds and abs((bounds[0] + bounds[2]) / 2 - image.width / 2) <= 2 * float(scale), bounds


def check_beside(ipc, ui, cfg_path, capture, scale):
    shown = clock_crop(ipc, capture, scale)
    check_below(shown, scale)
    assert ui.find("clock_date_position")["selected_index"] == 0
    stacked_width = current_clock_box(ipc)["width"]
    set_date_position(ipc, ui, cfg_path, "End", "beside")
    wait(lambda: current_clock_box(ipc)["width"] > stacked_width + 8,
         f"live clock width grew after Beside (stacked width: {stacked_width})")
    beside_width = current_clock_box(ipc)["width"]
    beside = clock_crop(ipc, capture, scale)
    assert beside.width > shown.width + 8 * float(scale), (beside.size, shown.size)
    bounds = ink(beside)
    assert bounds and bounds[3] - bounds[1] < 22 * float(scale), "date still draws below the time"
    for half in (beside.crop((0, 0, beside.width // 2, beside.height)),
                 beside.crop((beside.width // 2, 0, beside.width, beside.height))):
        half_bounds = ink(half)
        assert half_bounds and abs((half_bounds[1] + half_bounds[3]) / 2 - beside.height / 2) <= 2 * float(scale)
    return beside_width


def check_back_below(ipc, ui, cfg_path, capture, scale, beside_width):
    set_date_position(ipc, ui, cfg_path, "Home", "below")
    wait(lambda: current_clock_box(ipc)["width"] < beside_width,
         f"live clock width shrank after Below (beside width: {beside_width})")
    check_below(clock_crop(ipc, capture, scale), scale)


def run(scale, gold=False, top=False, popup_only=False, date_position_only=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-calendar-") as directory:
        tmp = Path(directory)
        # Pixel equality checks need a settled popup, not its opening slide.
        # Pixel round trips compare whole frames. The projection's beam
        # differs by a few levels along its antialiased edge between two
        # draws of the same mesh (not yet explained), so it stays off here.
        config = '[compositor]\nxwayland = false\npopup_projection = false\n'
        config += f'taskbar_position = "{"top" if top else "bottom"}"\n'
        config += '[animations]\nenabled = false\n'
        if gold:
            config += '[theme]\nbase = "gold"\n'
        env = {"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": directory,
               "TZ": "Pacific/Auckland", "LC_ALL": "C", "LANGUAGE": "en"}
        if not (popup_only or date_position_only):
            # `locale -a` does not enumerate locale definitions under LOCPATH.
            # Supply the list explicitly in this private session and let RediWM
            # validate the generated locale with newlocale as usual.
            env["LOCPATH"] = str(german_locale(tmp))
            helpers = tmp / "bin"
            helpers.mkdir()
            locale_list = helpers / "locale"
            locale_list.write_text(f"#!/bin/sh\n[ \"$1\" = -a ] || exit 2\nprintf '%s\\n' C C.utf8 POSIX {FORMAT_LOCALE}\n")
            locale_list.chmod(0o755)
            env["PATH"] = str(helpers) + os.pathsep + os.environ["PATH"]
        process, log = spawn_compositor(tmp, scale=scale, renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                                        config_content=config, env_extra=env)
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                taskbar = ipc.get_shell_state()["taskbars"][0]
                bar = taskbar["box"]
                # Themes may move the clock (Gold centers it).
                ui = UIDriver(ipc)
                def capture():
                    ipc.wait_for_frame()
                    path = tmp / f"calendar-{time.monotonic_ns()}.png"
                    ipc.screenshot(str(path))
                    with Image.open(path) as image:
                        return image.convert("RGB").copy()

                if date_position_only:
                    ipc.action("open_control_center")
                    ui.wait_settled("control_center")
                    ui.click("region", panel="control_center")
                    ui.wait_settled("control_center")
                    cfg_path = tmp / "rediwm-config.toml"
                    beside_width = check_beside(ipc, ui, cfg_path, capture, scale)
                    check_back_below(ipc, ui, cfg_path, capture, scale, beside_width)
                    print(f"PASS: clock date position live setting and pixels at {scale}x")
                    return

                clock_box = ui.panel_target("taskbar", "taskbar/clock")["global_box"]
                clock = (clock_box["x"] + clock_box["width"] // 2, clock_box["y"] + clock_box["height"] // 2)
                assert ipc.hit_test(*clock)["widget"] == "clock"
                ipc.wait_for_widget_absent("calendar/today")
                ui.panel_click("taskbar", "taskbar/clock")
                ipc.wait_for_widget_state("calendar/today", "visible", True)
                ipc.wait_for_frame()
                point = (clock[0], bar["y"] + bar["height"] + 50 if top else bar["y"] - 50)
                hit = ipc.hit_test(*point)
                assert hit["target_type"] == "calendar", hit
                origin = (point[0] - hit["local_x"], point[1] - hit["local_y"])

                original = capture()
                ipc.key_down_up(106)
                following = capture()
                assert ImageChops.difference(original, following).getbbox(), "month did not change"
                ipc.key_down_up(105)
                assert not ImageChops.difference(original, capture()).getbbox(), "previous month did not restore calendar"
                # The painted Calendar controls expose their own widget IDs.
                # Park on the clock before image comparison to exclude hover glow.
                for destination in ("previous_month", "today"):
                    ui.panel_click("calendar", "next_month")
                    ipc.move_cursor(*clock)
                    assert ImageChops.difference(original, capture()).getbbox(), "Next did not change month"
                    ui.panel_click("calendar", destination)
                    ipc.move_cursor(*clock)
                    assert not ImageChops.difference(original, capture()).getbbox(), (
                        f"{destination} did not restore the original month"
                    )
                # Save an isolated output preview for visual inspection.
                preview = Path(f"/tmp/rediwm-calendar-{'gold-' if gold else ''}{'top-' if top else ''}{scale}.png")
                preview.unlink(missing_ok=True)
                ipc.screenshot(str(preview))
                for dismiss in (lambda: ipc.key_down_up(1), lambda: ui.panel_click("taskbar", "taskbar/clock"), lambda: ipc.click_at(20, 20)):
                    dismiss()
                    ipc.wait_for_frame()
                    assert ipc.hit_test(*point)["target_type"] != "calendar"
                    ui.panel_click("taskbar", "taskbar/clock")
                    ipc.wait_for_frame()
                    assert ipc.hit_test(*point)["target_type"] == "calendar"
                ipc.key_down_up(1)
                ipc.wait_for_widget_absent("calendar/today")
                # The calendar opens over the clock wherever the taskbar puts it.
                cfg_path = tmp / "rediwm-config.toml"
                plain_cfg = cfg_path.read_text()

                def clock_center():
                    box = next(i["box"] for i in ipc.get_shell_state()["taskbars"][0]["right_items"] if i["name"] == "clock")
                    return box["x"] + box["width"] / 2, box["y"] + box["height"] / 2

                def calendar_left(x):
                    probe = (round(x), bar["y"] + bar["height"] + 50 if top else bar["y"] - 50)
                    hit = ipc.hit_test(*probe)
                    assert hit["target_type"] == "calendar", hit
                    return probe[0] - hit["local_x"]

                status = '"right:tray", "right:battery", "right:network", "right:volume"'
                layouts = {
                    "center": f'["left:start", "left:windows", "center:clock", {status}]',
                    "left": f'["left:start", "left:clock", "left:windows", {status}]',
                    "right": f'["left:start", "left:windows", {status}, "right:clock"]',
                }
                for name, items in layouts.items():
                    cfg_path.write_text(plain_cfg.replace("[compositor]\n", f"[compositor]\ntaskbar_items = {items}\n"))
                    ipc.reload_config()
                    ipc.wait_for_frame()
                    x, y = clock_center()
                    ipc.click_at(round(x), round(y))
                    ipc.wait_for_frame()
                    left = calendar_left(x)
                    # Centered over the clock unless the output edge stops it.
                    assert left + 24 <= x <= left + 344, (name, left, x)
                    if name == "center":
                        assert abs(left + 184 - x) <= 2, (name, left, x)
                    ipc.key_down_up(1)
                    ipc.wait_for_frame()
                cfg_path.write_text(plain_cfg)
                ipc.reload_config()
                ipc.wait_for_frame()
                if popup_only:
                    print(f"PASS: calendar navigation, dismissal and repainting, gold={gold}, top={top}, scale={scale}")
                    return
                ui = UIDriver(ipc)
                ipc.action("open_control_center")
                ui.wait_settled("control_center")
                ui.click("region", panel="control_center")
                ui.wait_settled("control_center")
                assert not any(w["label"] == "Preferred Languages" for w in ui.widgets())
                assert ui.find("clock_show_seconds")["on"] is False
                assert ui.find("clock_show_day")["on"] is True
                assert ui.find("first_day_of_week", panel="control_center")["selected_index"] == 0
                ui.click(ui.scroll_into_view("first_day_of_week"), panel="control_center")
                ipc.key_down_up(108)  # Sunday -> Monday
                generation = ipc.get_config()["generation"]
                ipc.key_down_up(28)
                cfg_path = tmp / "rediwm-config.toml"
                wait_region_save(ipc, cfg_path, generation, "first_day_of_week", lambda value: value == "monday")
                generation = ipc.get_config()["generation"]
                ui.click(ui.scroll_into_view("clock_24h"), panel="control_center")
                wait_region_save(ipc, cfg_path, generation, "clock_24h", lambda value: value is True)
                wait(lambda: any(w["label"] == "15:24" for w in ui.widgets()), "applied 24-hour preview")
                window = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
                # Cross the layout breakpoint and keep the dropdown usable in
                # a narrow window, including its scroll position after rebuild.
                ipc.action("set_window_size", {"id": window["id"], "width": 760, "height": 580})
                ui.wait_settled("control_center")
                assert ui.scroll_into_view("first_day_of_week")["selected_index"] == 1
                ipc.maximize(window["id"])
                ui.wait_settled("control_center")
                settings_preview = Path(f"/tmp/rediwm-region-{scale}.png")
                settings_preview.unlink(missing_ok=True)
                ipc.screenshot(str(settings_preview))
                ipc.close_window(window["id"])
                ui.wait_absent("control_center")
                ui.panel_click("taskbar", "taskbar/clock")
                ipc.wait_for_frame()
                monday = capture()
                hit = ipc.hit_test(*point)
                monday_origin = (point[0] - hit["local_x"], point[1] - hit["local_y"])

                def crop(image, xy, rect):
                    x, y, w, h = rect
                    return image.crop(tuple(round(v * float(scale)) for v in
                                            (xy[0] + x, xy[1] + y, xy[0] + x + w, xy[1] + y + h)))

                # The calendar heading AND dates must move, not just the label
                # in Settings. Compare interior pixels away from its glass edge.
                assert ImageChops.difference(crop(original, origin, (20, 158, 329, 30)),
                                            crop(monday, monday_origin, (20, 158, 329, 30))).getbbox()
                assert ImageChops.difference(crop(original, origin, (20, 190, 329, 180)),
                                            crop(monday, monday_origin, (20, 190, 329, 180))).getbbox()
                assert ImageChops.difference(crop(original, origin, (24, 17, 300, 44)),
                                            crop(monday, monday_origin, (24, 17, 300, 44))).getbbox()
                # A file edit must update an already-open popup immediately.
                cfg_path.write_text(cfg_path.read_text().replace('"monday"', '"sunday"').replace('clock_24h = true', 'clock_24h = false'))
                ipc.reload_config()
                ipc.wait_for_frame()
                restored = capture()
                hit = ipc.hit_test(*point)
                restored_origin = (point[0] - hit["local_x"], point[1] - hit["local_y"])
                assert not ImageChops.difference(crop(original, origin, (20, 158, 329, 210)),
                                                crop(restored, restored_origin, (20, 158, 329, 210))).getbbox()
                ipc.key_down_up(1)
                ipc.action("open_control_center")
                ui.wait_settled("control_center")
                ui.click("region", panel="control_center")
                ui.wait_settled("control_center")
                assert ui.find("first_day_of_week", panel="control_center")["selected_index"] == 0
                assert any(w["label"] == "3:24 PM" for w in ui.widgets())
                assert any("session only; system defaults are unchanged" in (w["label"] or "") for w in ui.widgets())
                wait(lambda: not ui.find("formats")["is_disabled"], "private format locale")
                language_choice = None
                for name in ("language", "formats"):
                    ui.click(ui.scroll_into_view(name), panel="control_center")
                    ipc.key_press("Home")
                    ipc.key_press("Down")
                    generation = ipc.get_config()["generation"]
                    ipc.key_press("Return")
                    selected = wait_region_save(ipc, cfg_path, generation, name, bool)
                    if name == "language":
                        # Catalog languages are offered before installed glibc
                        # locales, including drafts with English fallback.
                        assert selected in {"de_DE.UTF-8", "es_ES.UTF-8", "fr_FR.UTF-8", "pt_BR.UTF-8", "ru_RU.UTF-8"}, selected
                        language_choice = selected
                    else:
                        assert selected == FORMAT_LOCALE, selected
                # UTC is the last sorted zone. Changing it must refresh the
                # existing clock without modifying the host's timezone files.
                before_zone = capture()
                ui.click(ui.scroll_into_view("timezone"), panel="control_center")
                ipc.key_press("End")
                generation = ipc.get_config()["generation"]
                ipc.key_press("Return")
                wait_region_save(ipc, cfg_path, generation, "timezone", lambda value: value == "UTC")
                ipc.wait_for_frame()
                after_zone = capture()
                clock_crop = tuple(round(v * float(scale)) for v in
                                   (clock_box["x"], bar["y"],
                                    clock_box["x"] + clock_box["width"], bar["y"] + bar["height"]))
                assert ImageChops.difference(before_zone.crop(clock_crop), after_zone.crop(clock_crop)).getbbox(), "clock did not follow timezone"
                marker = tmp / "child-env.json"
                script = "import json,os; from pathlib import Path; Path(" + repr(str(marker)) + ").write_text(json.dumps(dict(os.environ)))"
                ipc.action("spawn", {"argv": [sys.executable, "-c", script]})
                wait(marker.exists, "new app environment")
                child_env = json.loads(marker.read_text())
                assert child_env["TZ"] == "UTC", child_env
                assert child_env["LANG"] == child_env["LC_MESSAGES"] == language_choice
                assert child_env["LC_TIME"] == child_env["LC_NUMERIC"] == child_env["LC_MONETARY"] == FORMAT_LOCALE
                assert "LC_ALL" not in child_env and "LANGUAGE" not in child_env
                # Reopen Settings to prove that choices survive its arenas.
                window = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
                ipc.close_window(window["id"])
                ui.wait_absent("control_center")
                ipc.open_control_center()
                ui.wait_settled("control_center")
                ui.click("region", panel="control_center")
                wait(lambda: not ui.find("formats")["is_disabled"], "private format locale after reopen")
                for name in ("timezone", "language", "formats"):
                    assert ui.find(name)["selected_index"] > 0
                    ui.click(ui.scroll_into_view(name), panel="control_center")
                    ipc.key_press("Home")
                    generation = ipc.get_config()["generation"]
                    ipc.key_press("Return")
                    wait_region_save(ipc, cfg_path, generation, name, lambda value: value == "")

                clock_image = lambda: clock_crop(ipc, capture, scale)
                beside_width = check_beside(ipc, ui, cfg_path, capture, scale)

                generation = ipc.get_config()["generation"]
                ui.click(ui.scroll_into_view("clock_show_seconds"))
                wait_region_save(ipc, cfg_path, generation, "clock_show_seconds", lambda value: value is True)
                wait(lambda: any(w["label"] == "3:24:00 PM" for w in ui.widgets()), "applied seconds preview")
                before = ipc.get_perf()["taskbar_clock_frame_requests"]
                first_second = clock_image()
                time.sleep(2.2)
                assert ipc.get_perf()["taskbar_clock_frame_requests"] - before >= 2, "seconds did not rearm the clock timer"
                assert ImageChops.difference(first_second, clock_image()).getbbox(), "seconds did not repaint"

                generation = ipc.get_config()["generation"]
                ui.click(ui.scroll_into_view("clock_show_day"))
                wait_region_save(ipc, cfg_path, generation, "clock_show_day", lambda value: value is False)
                ipc.wait_for_frame()
                prefs = tomllib.loads(cfg_path.read_text())["region"]
                assert prefs["clock_show_seconds"] is True and prefs["clock_show_day"] is False
                single_line = clock_image()
                bounds = ink(single_line)
                assert bounds and abs((bounds[1] + bounds[3]) / 2 - single_line.height / 2) <= 2 * float(scale), bounds
                assert bounds[3] - bounds[1] < 22 * float(scale), "date line remained visible"

                window = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
                ipc.close_window(window["id"])
                ui.wait_absent("control_center")
                ipc.reload_config()
                ipc.open_control_center()
                ui.wait_settled("control_center")
                ui.click("region", panel="control_center")
                ui.wait_settled("control_center")
                assert ui.find("clock_show_seconds")["on"] is True
                assert ui.find("clock_show_day")["on"] is False
                assert ui.find("clock_date_position")["selected_index"] == 1
                assert ui.find("clock_date_position")["is_disabled"]
                generation = ipc.get_config()["generation"]
                ui.click(ui.scroll_into_view("clock_show_seconds"))
                wait_region_save(ipc, cfg_path, generation, "clock_show_seconds", lambda value: value is False)
                before = ipc.get_perf()["taskbar_clock_frame_requests"]
                time.sleep(2.2)
                assert ipc.get_perf()["taskbar_clock_frame_requests"] - before <= 1, "disabled seconds still wake every second"
                generation = ipc.get_config()["generation"]
                ui.click(ui.scroll_into_view("clock_show_day"))
                wait_region_save(ipc, cfg_path, generation, "clock_show_day", lambda value: value is True)

                check_back_below(ipc, ui, cfg_path, capture, scale, beside_width)

                # Compare two known formats without depending on locale
                # archives installed by the host.
                baseline_config = cfg_path.read_text()
                cfg_path.write_text(baseline_config.replace('formats = ""', 'formats = "C"'))
                ipc.reload_config()
                ipc.wait_for_frame()
                us_date = clock_image()
                cfg_path.write_text(baseline_config.replace('formats = ""', f'formats = "{FORMAT_LOCALE}"'))
                ipc.reload_config()
                ipc.wait_for_frame()
                german_date = clock_image()
                assert us_date.size != german_date.size or ImageChops.difference(us_date, german_date).getbbox(), "taskbar date ignored regional format"
                cfg_path.write_text(baseline_config)
                ipc.reload_config()
                print(f"PASS: calendar, region/language/timezone, centered clock, seconds/day toggles, persistence and child environment at scale {scale}")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            stop_process(process)
            log.close()


def world_clocks():
    with tempfile.TemporaryDirectory(prefix="rediwm-calendar-world-") as directory:
        tmp = Path(directory)
        state = tmp / "state/rediwm/clock/places.json"
        state.parent.mkdir(parents=True)
        process, log = spawn_compositor(
            tmp, config_content='[compositor]\nxwayland = false\npopup_projection = false\n[animations]\nenabled = false\n',
            env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": directory, "TZ": "UTC"},
        )
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                taskbar = ipc.get_shell_state()["taskbars"][0]
                clock_box = next(item["box"] for item in taskbar["right_items"] if item["name"] == "clock")
                x = clock_box["x"] + clock_box["width"] // 2
                y = clock_box["y"] + clock_box["height"] // 2
                assert ipc.hit_test(x, y)["widget"] == "clock"
                base_y = taskbar["box"]["y"]

                def top_with(places):
                    state.write_text(json.dumps({"version": 1, "places": places}))
                    ipc.click_at(x, y)
                    ipc.wait_for_frame()
                    probe_y = base_y - 50
                    hit = ipc.hit_test(x, probe_y)
                    assert hit["target_type"] == "calendar", hit
                    top = probe_y - hit["local_y"]
                    ipc.key_down_up(1)  # Escape
                    ipc.wait_for_frame()
                    return top

                local = {"id": "local", "zone": ""}
                cities = [{"id": name, "zone": zone} for name, zone in [
                    ("UTC", "UTC"), ("Asia/Tokyo", "Asia/Tokyo"),
                    ("seattle", "America/Los_Angeles"), ("Europe/London", "Europe/London"),
                    ("Europe/Berlin", "Europe/Berlin"),
                ]]
                base = top_with([local])
                one = top_with([local, cities[0]])
                four = top_with([local, *cities[:4]])
                assert four < one < base, (four, one, base)
                assert top_with([local, *cities]) == four, "fifth city should not add another row"
                assert top_with([local]) == base, "reopening should pick up city removal"
                print("PASS: Calendar follows saved Clock cities on reopen and caps the footer at four")
        finally:
            stop_process(process)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scale", default="1")
    parser.add_argument("--gold", action="store_true")
    parser.add_argument("--top", action="store_true")
    parser.add_argument("--popup-only", action="store_true", help="Run popup checks without locale fixtures")
    parser.add_argument("--locale-only", action="store_true")
    parser.add_argument("--date-position-only", action="store_true")
    parser.add_argument("--world-clocks-only", action="store_true")
    args = parser.parse_args()
    if args.date_position_only:
        run(args.scale, args.gold, args.top, date_position_only=True)
        sys.exit(0)
    if args.world_clocks_only:
        world_clocks()
        sys.exit(0)
    if not args.locale_only:
        run(args.scale, args.gold, args.top, args.popup_only)
        if not args.popup_only:
            world_clocks()
    if not args.popup_only:
        regional_names(args.scale)
