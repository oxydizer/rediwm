#!/usr/bin/env python3
"""Panorama transitions, wallpaper, live panes and workspace interaction."""
import math
import os
from pathlib import Path
import sys
import tempfile
import tomllib

from PIL import Image
from desktop_zoom import build_client, wait_for
from scrolling import BASE, MOTION_OFF, Session
from ui_driver import UIDriver


def focused(s):
    return (s.ipc.get_focused_window() or {}).get("id")


def screenshot(s, name):
    output = s.ipc.get_outputs()[0]
    path = s.tmp / f"{name}.png"
    path.unlink(missing_ok=True)
    s.ipc.wait_for_frame()
    s.ipc.screenshot(str(path), output=output["name"])
    with Image.open(path) as im:
        return im.convert("RGB").resize((output["logical_width"], output["logical_height"]))


def drag(s, start, end):
    s.ipc.move_cursor(*start)
    s.ipc.pointer_button(0x110, True)
    s.ipc.move_cursor(*end)
    s.ipc.pointer_button(0x110, False)
    s.ipc.wait_for_frame()


def test_transitions(tmp):
    desktop = tmp / "Desktop"
    desktop.mkdir()
    (desktop / "Panorama.txt").touch()
    desktop_config = tmp / "XDG_CONFIG_HOME" / "rediwm-desktop"
    desktop_config.mkdir(parents=True)
    (desktop_config / "config.toml").write_text("icon_only_input = true\n")
    wallpaper = tmp / "wallpaper.png"
    green = (24, 220, 40)
    blue = (40, 60, 185)
    paper = Image.new("RGB", (160, 90), green)
    paper.paste(blue, (108, 0, 160, 90))
    paper.save(wallpaper)
    config = BASE.format(mode="classic") + (
        f'wallpaper = "{wallpaper}"\ndock_enabled = false\n'
        '[desktop]\nenabled = true\n[theme]\nshell_accent = "#ff0000"\n')
    s = Session(tmp, config, env_extra={"REDIWM_DESKTOP_DIR": str(desktop)},
                binary=os.environ.get("REDIWM_TEST_BINARY"))
    try:
        output = s.ipc.get_outputs()[0]
        w, h = output["logical_width"], output["logical_height"]
        usable = h - output["bottom_exclusion"]
        mid = usable / 2
        margin = min(14, min(w, usable) * .025)
        seam = .22 * w + 2 * margin
        scale = (w - 2 * seam) / w
        outer_scale = scale + (1 - 2 * margin / usable - scale) * .65
        height_scale = .90 / outer_scale
        zoom = 1.10
        icon_x, icon_y = w - 50, 48
        wait_for(lambda: s.ipc.hit_test(icon_x, icon_y)["target_type"] == "desktop", "desktop icon")

        def sample(name, time):
            s.ipc.action("set_anim_time", {"ms": time})
            return screenshot(s, name)

        def center_border(image):
            return next((y for y in range(round(mid))
                         if image.getpixel((w // 2, y))[0] > 65), None)

        s.ipc.action("set_anim_time", {"ms": 1000})
        s.ipc.move_cursor(w // 2, round(mid))
        normal = screenshot(s, "normal")
        s.chord("p")
        start = screenshot(s, "opening-start")
        moving = sample("opening-moving", 1080)
        opened = sample("opening-end", 2000)
        assert center_border(start) is None
        assert 0 < center_border(moving) < center_border(opened)
        # Side panes and the space above the center use the full-size wallpaper.
        for point, color in (((w // 10, round(mid)), green),
                             ((w * 9 // 10, round(mid)), blue), ((w // 2, 5), green)):
            assert normal.getpixel(point) == color
            assert opened.getpixel(point) == color
        # The wallpaper above the panes softens with the fold. At this offset
        # the sharp wallpaper is already solid green.
        backdrop_sample = (w * 108 // 160 - 12, 5)
        assert normal.getpixel(backdrop_sample) == green
        assert start.getpixel(backdrop_sample) == green
        assert green[1] > moving.getpixel(backdrop_sample)[1] > opened.getpixel(backdrop_sample)[1]
        assert opened.getpixel(backdrop_sample)[2] > green[2] + 20
        # The color division moves inward when the image is fitted to the center.
        center_sample = (w * 63 // 100, round(mid))
        assert normal.getpixel(center_sample) == green
        assert opened.getpixel(center_sample) == blue

        # Check both screen edges and folds at the native pixel scale.
        device_scale = output["scale"]
        with Image.open(tmp / "opening-end.png") as native:
            border = native.convert("RGB")
        center_height_scale = scale * height_scale
        # Folds share the center's edges; the outer edges grow 40% of the way
        # to the full perspective height.
        side_outer_scale = center_height_scale + (.90 - center_height_scale) * .4
        side_top = round(mid * (1 - side_outer_scale) * device_scale)
        for x in (0, border.width - 1):
            r, g, b = border.getpixel((x, round(mid * device_scale)))
            assert r > 170 and g < 105 and b < 105, (x, r, g, b)
            top = next(y for y in range(round(mid * device_scale))
                       if (rgb := border.getpixel((x, y)))[0] > 170 and max(rgb[1:]) < 105)
            assert abs(top - side_top) <= 2, (x, top, side_top)
        for seam_x, toward_center in ((seam, 1), (w - seam, -1)):
            fold = round(seam_x * device_scale)
            for offset in (4, -4):
                x = fold + offset * toward_center
                for edge in (mid * (1 - center_height_scale), mid * (1 + center_height_scale)):
                    corner = round(edge * device_scale)
                    assert any(r > 170 and g < 105 and b < 105 for r, g, b in
                               (border.getpixel((x, y)) for y in range(corner - 5, corner + 6))), (x, corner)

        projected = (round(seam + (w + (icon_x - w) * zoom) * scale),
                     round(mid + (icon_y * zoom - mid) * scale * height_scale))
        hit = s.ipc.hit_test(*projected)
        assert hit["target_type"] == "desktop", hit
        assert abs(hit["local_x"] - icon_x) < 2 and abs(hit["local_y"] - icon_y) < 2, hit
        assert opened.getpixel(projected) != normal.getpixel(projected)
        assert s.ipc.hit_test(icon_x, icon_y)["target_type"] == "none"
        s.chord("p")
        assert center_border(screenshot(s, "closing-start")) == center_border(opened)
        closing = sample("closing-moving", 2080)
        assert 0 < center_border(closing) < center_border(opened)
        # A toggle during exit keeps the current position and reopens the panes.
        s.chord("p")
        assert center_border(screenshot(s, "reopening")) == center_border(closing)
        assert center_border(sample("reopened", 3000)) == center_border(opened)

        # Measure at half the local red contrast, since the accent also fades
        # with progress. The top edge and the first shared fold each get one
        # stroke's worth of additional width, measured in native pixels.
        def stroke_widths(name):
            with Image.open(tmp / f"{name}.png") as shot:
                red = shot.convert("RGB").getchannel("R")
            top = red.crop((red.width // 2, 0, red.width // 2 + 1, round(mid * device_scale))).tobytes()
            y = round(mid * device_scale)
            fold = red.crop((round(12 * device_scale), y, red.width // 2 - 4, y + 1)).tobytes()
            def width(line):
                threshold = (max(line) + min(line)) / 2
                return sum(v > threshold for v in line)

            return width(top), width(fold)

        rest_widths = stroke_widths("opening-end")
        assert 1 <= rest_widths[0] <= 2 and 2 <= rest_widths[1] <= 4, rest_widths
        for name in ("opening-moving", "closing-moving"):
            widths = stroke_widths(name)
            for current, rest in zip(widths, rest_widths):
                assert 3 * device_scale - 1 <= current - rest <= 6 * device_scale + 1, (name, widths, rest_widths)
        assert stroke_widths("reopening") == stroke_widths("closing-moving")
        assert stroke_widths("reopened") == rest_widths

        swapped = tmp / "swapped.png"
        paper.paste(blue, (0, 0, 108, 90))
        paper.paste(green, (108, 0, 160, 90))
        paper.save(swapped)
        (tmp / "rediwm-config.toml").write_text(config.replace(str(wallpaper), str(swapped)))
        s.ipc.reload_config()

        def wallpapers_updated():
            image = screenshot(s, "updated-wallpaper")
            return (image.getpixel((w // 10, round(mid))) == blue
                    and image.getpixel(center_sample) == green
                    and image.getpixel(backdrop_sample)[1] > blue[1] + 20)

        wait_for(wallpapers_updated, "both wallpapers update with Panorama open")
        s.chord("p")
        closed = sample("closed", 4000)
        assert center_border(closed) is None
        assert closed.getpixel(backdrop_sample) == blue
        assert s.ipc.hit_test(icon_x, icon_y)["target_type"] == "desktop"

        # Read the two shared folds across the middle of the solid wallpaper.
        # Moving deeper into a pane should open it farther with no click.
        def folds(image):
            row = [x for x in range(4, w - 4)
                   if (rgb := image.getpixel((x, round(mid))))[0] > 155 and max(rgb[1:]) < 100]
            return row[0], row[-1]

        s.ipc.move_cursor(w // 2, round(mid))
        s.chord("p")
        rest = folds(sample("hover-rest", 5000))
        s.ipc.move_cursor(round(seam * .72), round(mid))
        moving = folds(sample("hover-moving", 5050))
        shallow = folds(sample("hover-shallow", 6000))
        assert rest[0] < moving[0] < shallow[0], (rest, moving, shallow)
        s.ipc.move_cursor(round(seam * .12), round(mid))
        deep = folds(sample("hover-deep", 7000))
        assert deep[0] > shallow[0] + w * .04 and deep[1] < w - 5
        assert all(abs(a - b) <= 1 for a, b in zip(stroke_widths("hover-deep"), rest_widths))
        # The displayed center still picks the desktop icon at its drawn
        # location. Its left edge follows the opened fold, so project through
        # the trapezoid between the two measured edges.
        deep_image = sample("hover-deep", 7000)
        edge_top = lambda x: next(y for y in range(round(mid)) if
                                  (rgb := deep_image.getpixel((x, y)))[0] > 155 and max(rgb[1:]) < 100)
        left_h, right_h = (2 * (mid - edge_top(x)) for x in (deep[0] + 3, deep[1] - 3))
        u = 1 + (icon_x - w) * zoom / w
        along = u * left_h / (right_h + (left_h - right_h) * u)
        local_h = left_h + (right_h - left_h) * along
        hit = s.ipc.hit_test(round(deep[0] + along * (deep[1] - deep[0])),
                             round(mid + (icon_y * zoom / usable - .5) * local_h))
        assert hit["target_type"] == "desktop" and abs(hit["local_x"] - icon_x) < 5, hit
        # Start a side grab while the fold is moving back. Neither fold may
        # move under the held pointer, even after crossing the opposite pane.
        s.ipc.move_cursor(round(seam * .72), round(mid))
        held = folds(sample("hover-press", 7060))
        s.ipc.pointer_button(0x110, True)
        s.ipc.move_cursor(w - round(seam * .12), round(mid))
        assert folds(sample("hover-held", 8000)) == held
        s.ipc.pointer_button(0x110, False)
        right = folds(sample("hover-right", 9000))
        assert abs(deep[0] - (w - right[1])) <= 3, (deep, right)
        s.ipc.move_cursor(w // 2, round(mid))
        assert folds(sample("hover-left-pane", 10000)) == rest

        def pane_top(image, x):
            return next(y for y in range(round(mid))
                        if (rgb := image.getpixel((x, y)))[0] > 155 and max(rgb[1:]) < 100)

        # Each edge straightens its pane. Move into the part of the expanded
        # pane that would belong to the center when the view is at rest.
        for direction, edge, inward, time in (("left", 0, 1, 11000), ("right", w - 1, -1, 14000)):
            s.ipc.move_cursor(edge, round(mid))
            flat = sample(f"flat-{direction}", time)
            flat_folds = folds(flat)
            fold = flat_folds[0] if direction == "left" else flat_folds[1]
            inner = round(edge + (fold - edge) * .8)
            outer = edge + inward * (w // 20)
            assert abs(pane_top(flat, inner) - pane_top(flat, outer)) <= 1
            s.ipc.move_cursor(inner, round(mid))
            held = sample(f"flat-{direction}-held", time + 1000)
            assert folds(held) == flat_folds
            assert pane_top(held, inner) == pane_top(flat, inner)

            outside = (w // 2, round(mid)) if direction == "left" else (inner, 5)
            s.ipc.move_cursor(*outside)
            returned = sample(f"flat-{direction}-left", time + 2000)
            assert folds(returned) == rest
    except Exception:
        s.dump_log()
        raise
    finally:
        s.stop()
    print("PASS: Panorama transitions, wallpaper, hover perspective, picking and drag stability")


def titlebar(s, window, x, mid):
    """A point on the title, left of `x` if need be to clear the window
    controls: a hit test names a control only while the pointer is over it."""
    clear = s.window(window)["width"] - 110
    return next((px, y) for px in range(x, 0, -8) for y in range(mid) if
                (hit := s.ipc.hit_test(px, y))["window_id"] == window and
                hit["widget"] == "titlebar" and 10 < hit["local_y"] < 32 and hit["local_x"] < clear)


def side_box(output):
    """The box a side workspace is laid out in with the default settings: full
    height, centered, with the resting side pane's mean proportions."""
    w = output["logical_width"]
    usable = output["logical_height"] - output["bottom_exclusion"]
    margin = min(14, min(w, usable) * .025)
    span = .22 * w + 2 * margin
    rest = usable * (w - 2 * span) / w
    taper = rest / (rest + (usable - 2 * margin - rest) * .65)
    inner = usable * taper * .90
    outer = inner + (usable * .90 - inner) * .40
    width = math.floor(usable * span / ((inner + outer) / 2) + .5)
    return output["x"] + (w - width) // 2, output["y"], width, usable


def check_filled(s, window, zoom=110, side=False):
    s.settled(window)
    output = s.ipc.get_outputs()[0]
    assert s.window(window)["placement"] == "maximized", s.window(window)
    x, y, box_width, box_height = side_box(output) if side else (
        output["x"], output["y"], output["logical_width"], output["logical_height"] - output["bottom_exclusion"])
    width = box_width * 100 // zoom
    height = box_height * 100 // zoom
    # Zoomed in, the pane keeps the top right; zoomed out, it grows around the center.
    expected = (x + box_width - width, y, width, height) if zoom >= 100 else (
        x - (width - box_width) // 2, y - (height - box_height) // 2, width, height)
    wait_for(lambda: all(abs(a - b) <= 2 for a, b in zip(s.frame(window), expected)),
             f"maximized client frame at {zoom}% zoom (expected {expected})")


def test_tiled(s, mode):
    left_log = s.tmp / "left-input.log"
    with left_log.open("w") as log:
        left = s.launch("pane-left", stdout=log)
    s.chord("2")
    middle = s.launch("pane-center")
    s.chord("3")
    right = s.launch("pane-right")
    s.chord("2")
    output = s.ipc.get_outputs()[0]
    s.ipc.move_cursor(output["logical_width"] // 2, output["logical_height"] // 2)
    s.chord("p")
    # Side workspaces are laid out in a box of their pane's proportions.
    box = side_box(output)
    for window in (left, right):
        wait_for(lambda: (frame := s.frame(window))[0] >= box[0] - 1 and
                 frame[0] + frame[2] <= box[0] + box[2] + 1, f"side window {window} inside {box}")
    image = screenshot(s, "perspective")
    w, h = image.size
    mid = h // 2
    left_point, right_point = (w // 10, mid), (w * 9 // 10, mid)
    if mode == "tiling":
        # Zoom anchored at the top pushes the red/blue divide down in every pane.
        for x in (left_point[0], w // 2, right_point[0]):
            assert image.getpixel((x, mid - h // 100))[0] > 240, x
            assert image.getpixel((x, h * 3 // 5))[2] > 240, x
        # The outer edge starts higher than the inner edge.
        def top_of_red(x):
            return next(y for y in range(mid) if image.getpixel((x, y))[0] > 245)
        assert top_of_red(w // 20) + 20 < top_of_red(w // 5)
        assert top_of_red(w * 19 // 20) + 20 < top_of_red(w * 4 // 5)
    assert s.ipc.hit_test(*left_point)["window_id"] == left
    assert s.ipc.hit_test(w * 4 // 10, mid)["window_id"] == middle
    s.ipc.move_cursor(*left_point)
    s.ipc.wait_for_frame()
    assert focused(s) == middle
    s.ipc.click_at(*left_point)
    assert focused(s) == left
    assert s.workspace(2)["is_focused"]
    s.ipc.key_press("a")
    s.ipc.scroll(0, -10)
    wait_for(lambda: all(event in left_log.read_text() for event in
                         ("button 272 1", "button 272 0", "key 30 1", "axis ")), "side client pointer, keyboard and wheel")
    # The client sees the same perspective-correct coordinates while held
    # as it would on a fresh hit. Crossing the fold keeps its button grab.
    s.ipc.pointer_button(0x110, True)
    point = (left_point[0] + 12, mid + 8)
    expected = s.ipc.hit_test(*point)
    pos = left_log.stat().st_size
    s.ipc.move_cursor(*point)
    wait_for(lambda: any(abs(float(x) - expected["local_x"]) < 1.5 and
                         abs(float(y) - expected["local_y"]) < 1.5 for x, y in
                         (line.split()[1:] for line in left_log.read_text()[pos:].splitlines()
                          if line.startswith("motion "))), "side client drag coordinates")
    s.ipc.move_cursor(w // 2, mid)
    s.ipc.pointer_button(0x110, False)
    wait_for(lambda: "button 272 0" in left_log.read_text()[pos:], "release across pane boundary")
    assert s.window(left)["workspace_id"] == 1
    assert s.workspace(2)["is_focused"]
    s.chord("Right")
    assert focused(s) == right
    s.chord("Left")
    assert focused(s) == middle

    # A titlebar stays above the red content. Find one by testing the drawn
    # coordinates, independently of its unprojected window box.
    x = w * 4 // 10
    s.ipc.move_cursor(x, mid)
    s.ipc.wait_for_frame()
    start = next((x, y) for y in range(h // 5, mid)
                 if (hit := s.ipc.hit_test(x, y))["widget"] == "titlebar" and 10 < hit["local_y"] < 32)
    s.ipc.move_cursor(*start)
    s.ipc.pointer_button(0x110, True)
    s.ipc.move_cursor(*right_point)
    s.ipc.wait_for_frame()
    if mode == "tiling":
        assert s.ipc.hit_test(w * 18 // 100, mid)["window_id"] == left
    s.ipc.pointer_button(0x110, False)
    s.ipc.wait_for_frame()
    assert s.window(middle)["workspace_id"] == 3, s.window(middle)
    assert focused(s) == middle and s.workspace(2)["is_focused"]
    check_filled(s, middle, side=True)
    s.chord("z")
    assert s.window(middle)["workspace_id"] == 2, s.window(middle)
    assert s.window(middle)["placement"] == "automatic"
    # A titlebar in a side pane supports the same transfer and undo.
    s.ipc.move_cursor(w // 2, mid)
    s.ipc.wait_for_frame()
    s.ipc.move_cursor(*left_point)
    s.ipc.wait_for_frame()
    # The far pane is narrow while looking left.
    drag(s, titlebar(s, left, left_point[0], mid), (w * 98 // 100, mid))
    assert s.window(left)["workspace_id"] == 3, s.window(left)
    s.chord("z")
    assert s.window(left)["workspace_id"] == 1, s.window(left)
    s.ipc.maximize(left)
    check_filled(s, left, side=True)
    s.ipc.move_cursor(w // 2, mid)
    s.ipc.wait_for_frame()
    s.ipc.move_cursor(*left_point)
    s.ipc.wait_for_frame()
    drag(s, titlebar(s, left, left_point[0], mid), (w // 2, mid))
    assert s.window(left)["workspace_id"] == 2, s.window(left)
    s.chord("z")
    assert s.window(left)["workspace_id"] == 1, s.window(left)
    check_filled(s, left, side=True)
    s.ipc.move_cursor(w // 2, mid)
    s.ipc.wait_for_frame()
    s.ipc.click_at(*left_point)
    assert focused(s) == left
    s.chord("p")
    assert focused(s) == middle
    assert s.ipc.hit_test(w * 4 // 10, mid)["window_id"] == middle
    check_filled(s, left, zoom=100)

    # Both sides share their zoom. Changing either setting while Panorama is
    # open refits only the group it controls, in both directions of zoom.
    s.ipc.maximize(middle)
    s.ipc.maximize(right)
    s.chord("p")
    check_filled(s, middle)
    check_filled(s, right, side=True)
    config = s.tmp / "rediwm-config.toml"
    original_config = config.read_text()
    peripheral_zoom = original_config.replace("[compositor]\n", "[compositor]\npanorama_peripheral_zoom = 60\n", 1)
    config.write_text(peripheral_zoom)
    s.ipc.reload_config()
    check_filled(s, left, zoom=60, side=True)
    check_filled(s, right, zoom=60, side=True)
    check_filled(s, middle)
    config.write_text(peripheral_zoom.replace("[compositor]\n", "[compositor]\npanorama_zoom = 125\n", 1))
    s.ipc.reload_config()
    check_filled(s, middle, zoom=125)
    for point, window in ((left_point, left), (right_point, right)):
        check_filled(s, window, zoom=60, side=True)
        assert s.ipc.hit_test(*point)["window_id"] == window
    s.chord("p")
    config.write_text(original_config)
    s.ipc.reload_config()


def test_stacking(s):
    first = s.launch("stack-first")
    second = s.launch("stack-second")
    s.ipc.action("move_window_to", {"id": first, "x": 40, "y": 70})
    s.ipc.action("move_window_to", {"id": second, "x": 370, "y": 145})
    s.settle_all()
    original = s.window(second)
    output = s.ipc.get_outputs()[0]
    s.ipc.move_cursor(output["logical_width"] // 2, output["logical_height"] // 2)
    s.chord("p")
    image = screenshot(s, "stacking")
    w, h = image.size
    # Find the visible titlebar of the front window in the center viewport.
    x = w // 2
    start = next((x, y) for y in range(h // 5, h // 2)
                 if (hit := s.ipc.hit_test(x, y))["window_id"] == second and hit["widget"] == "titlebar" and 10 < hit["local_y"] < 32)
    drag(s, start, (w // 9, h // 2))
    assert focused(s) == second
    check_filled(s, second, side=True)
    assert s.ipc.hit_test(w // 10, h // 2)["window_id"] == second
    assert s.ipc.hit_test(w // 10, h // 2)["target_type"] == "window"
    s.chord("z")
    assert (s.window(second)["x"], s.window(second)["y"]) == (original["x"], original["y"])
    s.chord("p")
    assert len(s.ipc.get_windows()) == 2


def test_settings(s):
    ui = UIDriver(s.ipc)
    s.ipc.action("open_control_center")
    s.ipc.wait_for_panel_settled("control_center")
    settings = next(window["id"] for window in s.ipc.get_windows() if window["app_id"] == "rediwm-settings")

    def focus_settings():
        if focused(s) != settings:
            s.ipc.focus_window(settings)
        wait_for(lambda: focused(s) == settings, "Settings owns keyboard focus")
    ui.click("control_center/settings_sidebar/nav/desktop", panel="control_center")
    s.ipc.wait_for_panel_settled("control_center")
    def click_setting(name, **kwargs):
        target = ui.scroll_into_view(name, panel="control_center")
        ui.click(target["path"], panel="control_center", **kwargs)

    assert ui.find("panorama_mode")["label"] == "Enter Panorama"
    path = s.tmp / "rediwm-config.toml"
    def persisted():
        return tomllib.loads(path.read_text()).get("compositor", {})

    def wait_slider(name, predicate):
        def values():
            node = ui.find(name, panel="control_center")
            return persisted().get(name), node.get("value")

        try:
            wait_for(lambda: all(predicate(value) for value in values()),
                     f"{name} was not saved and applied")
        except AssertionError:
            raise AssertionError((name, "saved/live", values(),
                                  ui.find(name, panel="control_center"))) from None

    def set_slider(name, fraction, expected):
        click_setting(name, fraction=fraction)
        wait_slider(name, lambda value: value == expected)

    def set_projected_slider(name, expected):
        # A projected widget's box can extend beyond the pane that receives
        # pointer events. Use real keyboard input and only edit the slider
        # once the widget tree reports that its semantic target has focus.
        def target():
            return ui.find(name, panel="control_center")

        focus_settings()
        for _ in range(len(ui.widgets("control_center")) + 1):
            slider = target()
            if slider["is_focused"]:
                break
            s.ipc.key_press("Tab")
        else:
            raise AssertionError((name, "slider could not receive Tab focus", target(),
                                  "focused window", s.ipc.get_focused_window(),
                                  "keyboard state", s.ipc.get_input_state()))

        current = int(slider["value"])
        step = int(slider["step"])
        assert step > 0 and slider["min"] <= expected <= slider["max"], slider
        assert (expected - current) % step == 0, (expected, slider)
        while current != expected:
            delta = expected - current
            forward = delta > 0
            page = abs(delta) >= 10 * step
            key = ("Page_Up" if forward else "Page_Down") if page else ("Right" if forward else "Left")
            focus_settings()
            assert target()["is_focused"], (name, key, target())
            s.ipc.key_press(key)
            current += (1 if forward else -1) * step * (10 if page else 1)
            wait_slider(name, lambda value: value == current)

    set_slider("panorama_angle", 0, 0)
    set_slider("panorama_width", 0.99, 30)
    click_setting("panorama_mode")
    s.ipc.wait_for_panel_settled("control_center")
    assert ui.find("panorama_mode")["label"] == "Exit Panorama"
    image = screenshot(s, "flat")
    w, h = image.size
    output = s.ipc.get_outputs()[0]
    usable = h - output["bottom_exclusion"]
    device_scale = output["scale"]

    def top_border(name, x):
        with Image.open(s.tmp / f"{name}.png") as native:
            border = native.convert("RGB")
        x = round(x * device_scale)
        return next(y for y in range(round(h * device_scale / 2))
                    if (rgb := border.getpixel((x, y)))[0] > 180 and max(rgb[1:]) < 90)

    # Flat side panes continue the center's edges.
    center_top = top_border("flat", w // 2)
    assert abs(center_top - usable * .05 * device_scale) <= 3, center_top
    for x in (w // 10, w * 9 // 10, w // 5):
        assert abs(top_border("flat", x) - center_top) <= 1, x

    # Without perspective the outer edges have nothing to grow toward.
    set_slider("panorama_peripheral_height", 0.2, 20)
    screenshot(s, "flat-peripheral")
    assert abs(top_border("flat-peripheral", w // 10) - center_top) <= 1
    assert top_border("flat-peripheral", w // 2) == center_top

    path.write_text(path.read_text().replace("panorama_peripheral_height = 20", "panorama_peripheral_height = 100"))
    s.ipc.reload_config()
    # Reload acknowledges the new model before Settings paints its rebuilt
    # page. Do not find the next slider in the old page's layout.
    wait_slider("panorama_peripheral_height", lambda value: value == 100)

    set_projected_slider("panorama_height", 55)
    screenshot(s, "short")
    assert abs(top_border("short", w // 10) - usable * .225 * device_scale) <= 3

    path.write_text(path.read_text().replace("panorama_height = 55", "panorama_height = 75"))
    s.ipc.reload_config()
    wait_slider("panorama_height", lambda value: value == 75)
    screenshot(s, "reloaded-height")
    assert abs(top_border("reloaded-height", w // 10) - usable * .125 * device_scale) <= 3

    set_projected_slider("panorama_zoom", 73)
    set_projected_slider("panorama_peripheral_zoom", 112)
    assert persisted()["panorama_zoom"] == 73
    angle = ui.scroll_into_view("panorama_angle", panel="control_center")
    box, track = angle["global_box"], angle["box"]
    expected_angle = 99
    fraction = (expected_angle - angle["min"]) / (angle["max"] - angle["min"])
    guess = round(box["x"] + box["width"] * fraction)
    y = box["y"] + box["height"] // 2
    # At zero perspective the center track is horizontal. Verify the
    # projected click through the same inverse hit test that feeds Settings.
    for x in sorted(range(max(box["x"], guess - 3),
                          min(box["x"] + box["width"], guess + 4)),
                    key=lambda x: abs(x - guess)):
        hit = s.ipc.hit_test(x - output["x"], y - output["y"], output=output["name"])
        if hit["target_type"] != "control_center":
            continue
        local_x, local_y = hit["local_x"], hit["local_y"]
        along = (local_x - track["x"]) / track["width"]
        if not (0 <= along < 1 and track["y"] <= local_y < track["y"] + track["height"]):
            continue
        raw = angle["min"] + along * (angle["max"] - angle["min"])
        if expected_angle - 0.5 <= raw < expected_angle + 0.5:
            ui.panel_click("control_center", angle["path"],
                           at={"x": (x - box["x"]) / box["width"],
                               "y": (y - box["y"]) / box["height"]})
            break
    else:
        raise AssertionError(("no projected point hits the 99% angle step", angle))
    wait_slider("panorama_angle", lambda value: value == expected_angle)
    s.ipc.move_cursor(w // 2, h // 2)
    screenshot(s, "angled")
    assert top_border("angled", w // 20) + 15 < top_border("angled", w // 5)
    click_setting("panorama_mode")
    s.ipc.wait_for_panel_settled("control_center")
    assert ui.find("panorama_mode")["label"] == "Enter Panorama"


def test_maximize_zoom(s):
    window = s.launch("pane-zoom-maximize")
    s.ipc.maximize(window)
    check_filled(s, window, zoom=100)
    output = s.ipc.get_outputs()[0]
    s.ipc.move_cursor(output["logical_width"] // 2, output["logical_height"] // 2)
    s.chord("p")
    config = s.tmp / "rediwm-config.toml"
    contents = config.read_text()
    current_zoom = tomllib.loads(contents)["compositor"].get("panorama_zoom", 110)
    check_filled(s, window, zoom=current_zoom)

    if "panorama_zoom = " in contents:
        contents = contents.replace(f"panorama_zoom = {current_zoom}", "panorama_zoom = 125")
    else:
        contents = contents.replace("[compositor]\n", "[compositor]\npanorama_zoom = 125\n", 1)
    config.write_text(contents)
    s.ipc.reload_config()
    check_filled(s, window, zoom=125)
    s.chord("p")
    check_filled(s, window, zoom=100)

    s.chord("p")
    check_filled(s, window, zoom=125)
    s.ipc.fullscreen(window)
    s.settled(window)
    s.chord("p")
    s.ipc.fullscreen(window)
    check_filled(s, window, zoom=100)

    # Zoomed out, the window reaches past the output and still takes input there.
    config.write_text(config.read_text().replace("panorama_zoom = 125", "panorama_zoom = 60"))
    s.ipc.reload_config()
    s.chord("p")
    check_filled(s, window, zoom=60)
    width, height = output["logical_width"], output["logical_height"]
    assert s.window(window)["x"] < output["x"], s.window(window)
    percent = tomllib.loads(config.read_text())["compositor"].get("panorama_width", 22)
    side_span = width * percent / 100 + 2 * min(14, min(width, height) * .025)
    # A tenth into the center pane shows layout left of the output.
    for x in (round(side_span + (width - 2 * side_span) * .1), width // 2):
        assert s.ipc.hit_test(x, height // 2)["window_id"] == window, x
    s.chord("p")
    check_filled(s, window, zoom=100)


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-panorama-") as directory:
        tmp = Path(directory)
        opening = tmp / "opening"
        opening.mkdir(mode=0o700)
        test_transitions(opening)
        build_client(tmp)
        # Keep the red pane outline distinguishable from the wallpaper.
        wallpaper = tmp / "wallpaper.png"
        Image.new("RGB", (8, 8), (24, 40, 60)).save(wallpaper)
        for mode in ("tiling", "scrolling", "classic", "canvas"):
            home = tmp / mode
            home.mkdir(mode=0o700)
            (home / "client").symlink_to(tmp / "client")
            s = Session(home, BASE.format(mode=mode) + f'wallpaper = "{wallpaper}"\ninactive_dim = false\n' + MOTION_OFF
                        + '[theme]\nshell_accent = "#ff0000"\n',
                        binary=os.environ.get("REDIWM_TEST_BINARY"))
            try:
                if mode in ("tiling", "scrolling"):
                    test_tiled(s, mode)
                else:
                    test_stacking(s)
                    if mode == "classic":
                        test_settings(s)
                test_maximize_zoom(s)
            except Exception:
                s.dump_log()
                raise
            finally:
                s.stop()
            print(f"PASS: Panorama in {mode}")


def x11_clicks():
    from scrolling_xwayland import launch_gtk
    for mode in ("classic", "tiling"):
        with tempfile.TemporaryDirectory(prefix="panorama-x11-") as directory:
            config = BASE.format(mode=mode).replace("xwayland = false", "xwayland = true") + MOTION_OFF
            s = Session(Path(directory), config, scale="1", binary=os.environ.get("REDIWM_TEST_BINARY"))
            try:
                def launch(name):
                    window, path = launch_gtk(s, name)
                    s.ipc.maximize(window)
                    s.settled(window)
                    return window, path

                if mode == "tiling":
                    s.chord("2")
                middle = launch("middle")
                s.ipc.move_cursor(640, 360)
                s.chord("p")
                s.chord("Left")
                left = launch("left")
                s.chord("Right")
                s.chord("Right")
                right = launch("right")
                s.chord("Left")
                # The three maximized clients overlap in X11 root space.
                for (wid, path), x in ((left, 85), (right, 1195), (middle, 640), (left, 85)):
                    s.ipc.move_cursor(640, 360)
                    s.ipc.wait_for_frame()
                    s.ipc.move_cursor(x, 400)
                    s.ipc.wait_for_frame()
                    hit = s.ipc.hit_test(x, 400)
                    assert hit["window_id"] == wid, hit
                    pos = path.stat().st_size
                    s.ipc.click_at(x, 400)
                    wait_for(lambda: "release 1 " in path.read_text()[pos:], "GTK release in " + path.stem)
                    button = next(line for line in path.read_text()[pos:].splitlines() if line.startswith("button 1 "))
                    _, _, sx, sy = button.split()[:4]
                    assert abs(int(sx) - hit["local_x"]) <= 2 and abs(int(sy) - hit["local_y"]) <= 2, (button, hit)
            finally:
                s.stop()
            print(f"PASS: Panorama GTK/X11 button routing and coordinates in {mode}")


if __name__ == "__main__":
    if sys.argv[1:] == ["--x11"]:
        x11_clicks()
    else:
        run()
