#!/usr/bin/env python3
"""Two live layouts on one monitor, routed through Settings and the shell headers."""
import os
import sys
import tempfile
from pathlib import Path

from PIL import Image

from desktop_zoom import build_client, wait_for
from panorama import drag, screenshot
from scrolling import BASE, MOTION_OFF, Session
from ui_driver import UIDriver

BINARY = os.environ.get("REDIWM_TEST_BINARY")


DESKTOP_COLOR = (56, 71, 91)
ZONE_A_COLOR = (206, 32, 58)
ZONE_B_COLOR = (37, 94, 202)


def check_wallpapers(s, samples):
    def visible():
        shot = screenshot(s, "zone-wallpaper")
        return all(max(abs(v - ref) for v, ref in zip(shot.getpixel(point), color)) <= 1
                   for point, color in samples)
    wait_for(visible, "independent zone wallpaper pixels")


def zone_wallpapers(s, w, top, seam):
    ipc = s.ipc
    ui = UIDriver(ipc)
    home = s.tmp / "HOME"
    home.mkdir(exist_ok=True)

    def open_zone(first):
        ipc.click_at(w - 144, (top if first else seam + 4) + 16)
        ipc.wait_for_panel_settled("control_center")
        return next(win["id"] for win in ipc.get_windows() if win["app_id"] == "rediwm-settings")

    def choose(first, color):
        label = "a" if first else "b"
        path = home / f"zone-{label}.png"
        Image.new("RGB", (24, 16), color).save(path)
        settings = open_zone(first)
        target = f"zone_{label}_wallpaper"
        assert ui.find(target, panel="control_center")["visible"]
        ui.click(target, panel="control_center")
        chooser = wait_for(lambda: next((win for win in ipc.get_windows()
                          if win["app_id"] == "rediwm-file-chooser"), None), "wallpaper chooser")
        s.settled(chooser["id"])
        ipc.focus_window(chooser["id"])
        ipc.key_press("Tab")  # From the list to the filename field.
        ipc.type_text(path.name)
        ipc.key_press("Return")
        key = "first" if first else "second"
        wait_for(lambda: s.workspace(1)["zones"][key].get("wallpaper") == str(path), "selected wallpaper")
        ipc.close_window(settings)

    def check(a, b):
        check_wallpapers(s, [((w // 2, top + 67), a), ((w // 2, seam + 80), b)])

    check(DESKTOP_COLOR, DESKTOP_COLOR)
    choose(True, ZONE_A_COLOR)
    check(ZONE_A_COLOR, DESKTOP_COLOR)
    choose(False, ZONE_B_COLOR)
    check(ZONE_A_COLOR, ZONE_B_COLOR)
    settings = open_zone(False)
    ui.click("zone_b_wallpaper_reset", panel="control_center")
    wait_for(lambda: not s.workspace(1)["zones"]["second"].get("wallpaper"), "reset only B")
    ipc.close_window(settings)
    check(ZONE_A_COLOR, DESKTOP_COLOR)


def check_grid_workspaces(s, sidebar, header):
    """The window grid's workspace cells pass over the zones of workspace 1."""
    def grid(window, digit):
        s.ipc.focus_window(window)
        s.settle_all()
        s.chord("g")
        s.ipc.key_press("5")  # The page with the workspace cells.
        s.ipc.key_press(digit)
        s.settle_all()

    mover = s.launch("zone-mover")
    assert s.window(mover)["workspace_id"] == 2
    grid(mover, "6")
    assert s.window(mover)["workspace_id"] == 2, "Workspace 2 is the last one"
    grid(mover, "4")
    wait_for(lambda: s.window(mover)["workspace_id"] == 1, "previous workspace")
    assert s.window(sidebar)["zone"] == "first"
    # The grid takes the window under the pointer before the focused one.
    s.ipc.move_cursor(*header)
    grid(sidebar, "6")
    wait_for(lambda: s.window(sidebar)["workspace_id"] == 2, "next workspace from zone A")


def run(tmp):
    build_client(tmp)
    config = BASE.format(mode="tiling") + MOTION_OFF + "[desktop]\nenabled = true\n"
    # A desktop wallpaper gives every desktop tile pixels and a pointer target.
    # The zone controls must win the pick across the whole header and divider.
    wallpaper = tmp / "desktop.png"
    Image.new("RGB", (8, 8), DESKTOP_COLOR).save(wallpaper)
    settings = tmp / "XDG_CONFIG_HOME" / "rediwm-desktop"
    settings.mkdir(parents=True)
    (settings / "config.toml").write_text(f'wallpaper = "{wallpaper}"\n')
    desktop_env = {"REDIWM_DESKTOP_DIR": str(tmp / "Desktop"), "REDIWM_DESKTOP_BUILTINS": "1"}
    state = tmp / "state"
    s = Session(tmp, config, state=state, binary=BINARY, env_extra=desktop_env)
    try:
        ipc = s.ipc
        wait_for(lambda: ipc.hit_test(200, 100)["target_type"] == "desktop", "desktop is receiving input")
        ipc.open_control_center()
        ipc.wait_for_panel_settled("control_center")
        ui = UIDriver(ipc)
        ui.click("Desktop", panel="control_center")
        ui.scroll_into_view("zone_arrangement")
        ui.click("zone_arrangement", fraction=0.5)
        pair = wait_for(lambda: s.workspace(1).get("zones"), "split into rows")
        assert pair["first"]["zoom"] == 70 and pair["second"]["zoom"] == 100
        ipc.close_window(next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings"))
        output = ipc.get_outputs()[0]
        w = output["logical_width"]
        top = output.get("top_exclusion", 0)
        h = output["logical_height"] - top - output["bottom_exclusion"]
        seam = top + h * 30 // 100
        zone_wallpapers(s, w, top, seam)
        lower = s.launch("zone-editor")
        s.settled(lower)
        ipc.wait_for_frame()
        assert ipc.hit_test(w // 2, seam + 75).get("window_id") == lower
        assert ipc.hit_test(w - 15, top + 16)["target_type"] == "zone_header"
        ipc.click_at(w // 2, top + 15)
        assert s.workspace(1)["zones"]["first_active"], ipc.hit_test(w // 2, top + 15)
        upper = s.launch("zone-music", REDIWM_TEST_POPUP_AT="50,2000", REDIWM_TEST_POPUP_SLIDE="1")
        s.settled(upper)
        assert s.window(upper)["workspace_id"] == 1 and s.window(upper)["zone"] == "first"
        assert s.window(lower)["zone"] == "second"
        ipc.open_start_menu()
        ipc.wait_for_panel_settled("start_menu")
        ipc.type_text("zone-music")
        wait_for(lambda: any(widget.get("label") == "Window · zone-music · WS 1"
                             for widget in ipc.get_widget_tree("start_menu")["widgets"]),
                 "launcher shows the numbered workspace for Zone A")
        ipc.close_panel("start_menu")
        ipc.wait_for("menu_closed", timeout_ms=5000)
        assert ipc.hit_test(w // 2, seam + 75).get("window_id") == lower
        box = s.frame(upper)
        # Drag the right window edge in the zoomed strip. A 28-pixel drag at
        # 70% grows the logical frame by 40, independently of the zone divider.
        edge_x = round((box[0] + box[2]) * .70)
        edge_y = top + 32 + round((box[1] - top + box[3] // 2) * .70)
        assert ipc.hit_test(edge_x, edge_y)["target_type"] == "chrome"
        drag(s, (edge_x, edge_y), (edge_x + 28, edge_y))
        wait_for(lambda: abs(s.frame(upper)[2] - box[2] - 40) <= 1, "drag scaled window edge")
        ipc.action("undo")
        wait_for(lambda: s.frame(upper) == box, "restore strip width")
        ux = round((box[0] + 40) * .70)
        uy = top + 32 + round((box[1] - top + 12) * .70)
        assert ipc.hit_test(ux, uy).get("window_id") == upper, (box, ux, uy)
        # A slide-constrained popup opens against A’s lower edge. Its yellow
        # pixels and client input end on the same side of the divider.
        ipc.click_at(ux, uy + 55, button=0x111)
        def popup_point():
            shot = screenshot(s, "zone-popup")
            for y in range(seam - 13, top + 32, -3):
                for x in range(5, w - 5, 5):
                    r, g, b = shot.getpixel((x, y))
                    if r > 220 and g > 220 and b < 30:
                        return x, y
        px, py = wait_for(popup_point, "visible yellow popup")
        assert ipc.hit_test(px, py).get("window_id") == upper
        assert ipc.hit_test(px, seam + 65).get("window_id") == lower
        lower_box = s.frame(lower)
        ipc.click_at(w - 15, top + 16)
        wait_for(lambda: s.workspace(1)["zones"]["first"]["zoom"] == 75, "zoom stepper")
        s.settled(upper)
        assert s.frame(lower) == lower_box
        assert abs(s.frame(upper)[2] - box[2]) <= 2  # more columns fit as A zooms out
        # Grab the wider hit strip just off its painted line.
        ipc.move_cursor(w // 2, seam + 3)
        assert ipc.hit_test(w // 2, seam + 3)["target_type"] == "zone_divider"
        assert ipc.get_input_state()["cursor_name"] == "row-resize"
        ipc.pointer_button(272, True)
        ipc.move_cursor(w // 2, top + h * 42 // 100)
        wait_for(lambda: s.workspace(1)["zones"]["first_percent"] == 42, "divider")
        ipc.pointer_button(272, False)
        seam = top + h * 42 // 100
        ipc.click_at(315, seam + 17)
        wait_for(lambda: s.workspace(1)["zones"]["second"]["mode"] == "scrolling", "header mode")
        ipc.click_at(398, seam + 17)
        wait_for(lambda: s.workspace(1)["zones"]["second"]["mode"] == "master_stack", "master stack")
        # Maximize stays in A, fullscreen reaches the lower working area.
        ipc.focus_window(upper)
        ipc.maximize(upper)
        s.settled(upper)
        assert ipc.hit_test(w // 2, seam + 90).get("window_id") == lower
        ipc.restore(upper)
        ipc.fullscreen(upper)
        s.settled(upper)
        wait_for(lambda: ipc.hit_test(w // 2, seam + 90).get("window_id") == upper, "output fullscreen")
        assert ipc.hit_test(w - 15, top + 16).get("window_id") == upper
        assert ipc.hit_test(w // 2, seam).get("window_id") == upper
        ipc.restore(upper)
        s.settled(upper)
        # Wait for the client to acknowledge leaving fullscreen and for the
        # restored frame to expose its titlebar to a real pointer press.
        def restored_titlebar():
            if s.window(upper)["placement"] != "automatic":
                return None
            box = s.frame(upper)
            point = (round((box[0] + 42) * .75), top + 32 + round((box[1] - top + 12) * .75))
            hit = ipc.hit_test(*point)
            return point if hit.get("window_id") == upper and hit["target_type"] == "chrome" else None
        start = wait_for(restored_titlebar, "restored titlebar")
        drag(s, start, (w // 2, seam + 80))
        wait_for(lambda: s.window(upper)["zone"] == "second", "titlebar transfer")
        third = s.launch("zone-files")
        s.settle_all()
        master = s.frame(lower)
        first_stack = s.frame(upper)
        second_stack = s.frame(third)
        assert master[0] < first_stack[0] == second_stack[0]
        assert master[3] > first_stack[3] and first_stack[1] < second_stack[1]
        # B keeps its view while A becomes a pannable canvas.
        ipc.click_at(150, top + 17)
        wait_for(lambda: s.workspace(1)["zones"]["first"]["mode"] == "canvas", "canvas selector")
        ipc.move_cursor(w // 2, top + 85)
        ipc.key(125, True)
        ipc.key(56, True)
        ipc.move_cursor(w // 2 - 60, top + 70)
        ipc.key(56, False)
        ipc.key(125, False)
        pan_x = s.workspace(1)["zones"]["first"]["pan_x"]
        assert pan_x > 0
        ipc.action("scroll", {"dx": -16, "dy": 0, "finger": True})
        ipc.action("scroll", {"dx": 0, "dy": 0, "finger": True})
        wait_for(lambda: s.workspace(1)["zones"]["first"]["pan_x"] > pan_x, "two-finger canvas pan")
        before_swipe = s.workspace(1)["zones"]
        ipc.action("swipe", {"phase": "begin", "fingers": 3})
        ipc.action("swipe", {"phase": "update", "dx": -16, "dy": -12})
        ipc.action("swipe", {"phase": "end"})
        after_swipe = s.workspace(1)["zones"]
        assert after_swipe["first"]["pan_x"] > before_swipe["first"]["pan_x"]
        assert after_swipe["first"]["pan_y"] > before_swipe["first"]["pan_y"]
        assert after_swipe["second"] == before_swipe["second"]
        pan_x = after_swipe["first"]["pan_x"]
        # A late map on the panned canvas stays visible and restores to A.
        sidebar = s.launch("zone-notes")
        assert s.window(sidebar)["zone"] == "first"
        ipc.action("switch_workspace", {"workspace": 2})
        assert not s.workspace(2).get("zones")
        ipc.action("switch_workspace", {"workspace": 1})
        assert s.workspace(1)["zones"]["first_percent"] == 42
        s.set_mode("canvas")  # flush the snapshot while the clients are still mapped
    except Exception:
        s.dump_log()
        raise
    finally:
        s.stop()
    s = Session(tmp, config, state=state, binary=BINARY, env_extra=desktop_env)
    try:
        pair = wait_for(lambda: s.workspace(1).get("zones"), "restore arrangement")
        assert pair["first_percent"] == 42 and pair["first"]["zoom"] == 75 and pair["second"]["mode"] == "master_stack"
        assert pair["first"]["wallpaper"] == str(tmp / "HOME" / "zone-a.png")
        assert not pair["second"].get("wallpaper")
        assert pair["first"]["pan_x"] == pan_x
        check_wallpapers(s, [((w // 2, top + 70), ZONE_A_COLOR),
                             ((w // 2, seam + 80), DESKTOP_COLOR)])
        sidebar = s.launch("zone-notes")
        editor = s.launch("zone-editor")
        assert s.window(sidebar)["zone"] == "first" and s.window(editor)["zone"] == "second"
        # Exercise the other orientation and merge through the Settings page.
        s.ipc.action("switch_workspace", {"workspace": 2})
        s.ipc.open_control_center()
        s.ipc.wait_for_panel_settled("control_center")
        ui = UIDriver(s.ipc)
        ui.click("Desktop", panel="control_center")
        ui.scroll_into_view("zone_arrangement")
        ui.click("zone_arrangement", fraction=.85)
        wait_for(lambda: (s.workspace(2).get("zones") or {}).get("orientation") == "columns", "side-by-side")
        divider_x = w * 30 // 100
        s.ipc.move_cursor(divider_x - 2, h // 2)
        assert s.ipc.get_input_state()["cursor_name"] == "col-resize"
        s.ipc.pointer_button(272, True)
        s.ipc.move_cursor(w // 2, h // 2)
        wait_for(lambda: s.workspace(2)["zones"]["first_percent"] == 50, "column divider")
        s.ipc.key_press("Escape")
        s.ipc.pointer_button(272, False)
        assert s.workspace(2)["zones"]["first_percent"] == 30
        # With Settings already open in B, A’s cog retargets it to this workspace’s A.
        a_width = divider_x - 4
        cog_x = a_width - min(122, a_width / 2) - 22
        s.ipc.click_at(round(cog_x), top + 16)
        s.ipc.wait_for_panel_settled("control_center")
        assert ui.find("zone_a_wallpaper_reset", panel="control_center")["is_disabled"]
        check_wallpapers(s, [((divider_x // 2, top + 80), DESKTOP_COLOR)])
        ui.click("Desktop settings", panel="control_center")
        s.ipc.wait_for_panel_settled("control_center")
        ui.scroll_into_view("zone_arrangement")
        ui.click("zone_arrangement", fraction=.1)
        wait_for(lambda: not s.workspace(2).get("zones"), "merge")
        assert s.workspace(1)["zones"]["first"]["zoom"] == 75
        check_grid_workspaces(s, sidebar, (w // 2, top + 16))
    finally:
        s.stop()


def reconnect(tmp):
    from output_reconnect import hotplug, hotplug_environment
    from scrolling_outputs import visible_workspace
    build_client(tmp)
    s = Session(tmp, BASE.format(mode="tiling") + MOTION_OFF, outputs=2, env_extra=hotplug_environment(tmp), binary=BINARY)
    try:
        ipc = s.ipc
        home, survivor = sorted(ipc.get_outputs(), key=lambda o: o["x"])
        ipc.move_cursor(400, 200, output=home["name"])
        ws = visible_workspace(s, home)["id"]
        ipc.open_control_center()
        ipc.wait_for_panel_settled("control_center")
        ui = UIDriver(ipc)
        ui.click("Desktop", panel="control_center")
        ui.scroll_into_view("zone_arrangement")
        ui.click("zone_arrangement", fraction=.5)
        wait_for(lambda: s.workspace(ws).get("zones"), "split the home display")
        ipc.close_window(next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings"))
        lower = s.launch("zone-right-main")
        ipc.click_at(620, 15, output=home["name"])
        upper = s.launch("zone-right-strip")
        s.settle_all()
        for command, out, count in [("unplug", survivor, 1), ("replug", home, 2)]:
            hotplug(tmp / "hotplug", command + " " + home["name"])
            wait_for(lambda: len(ipc.get_outputs()) == count and s.workspace(ws)["output"] == out["name"], command)
            ipc.action("switch_workspace", {"workspace": ws})
            s.settle_all()
            assert ipc.hit_test(150, 100, output=out["name"])["window_id"] == upper
            assert ipc.hit_test(150, 390, output=out["name"])["window_id"] == lower
            assert s.window(upper)["workspace_id"] == s.window(lower)["workspace_id"] == ws
            assert s.workspace(ws)["zones"]["first"]["zoom"] == 70
    finally:
        s.stop()


def x11(tmp):
    from scrolling_xwayland import launch_gtk
    config = BASE.format(mode="tiling").replace("xwayland = false", "xwayland = true") + MOTION_OFF
    s = Session(tmp, config, binary=BINARY)
    try:
        ipc = s.ipc
        ipc.open_control_center()
        ipc.wait_for_panel_settled("control_center")
        ui = UIDriver(ipc)
        ui.click("Desktop", panel="control_center")
        ui.scroll_into_view("zone_arrangement")
        ui.click("zone_arrangement", fraction=.5)
        wait_for(lambda: s.workspace(1).get("zones"), "split")
        ipc.close_window(next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings"))
        lower, lower_log = launch_gtk(s, "zone-x11-lower")
        ipc.click_at(620, 15)
        upper, upper_log = launch_gtk(s, "zone-x11-upper")
        s.settle_all()
        # Both X11 clients overlap in root space. The very first click after
        # each crossing must reach the correct X client at the projected point.
        for wid, path, x, y in [(upper, upper_log, 150, 105), (lower, lower_log, 150, 420),
                                (upper, upper_log, 180, 115)]:
            ipc.move_cursor(x, y)
            hit = ipc.hit_test(x, y)
            assert hit.get("window_id") == wid, hit
            start = path.stat().st_size
            ipc.click_at(x, y)
            wait_for(lambda: "release 1 " in path.read_text()[start:], "GTK click in " + path.stem)
            line = next(line for line in path.read_text()[start:].splitlines() if line.startswith("button 1 "))
            sx, sy = map(int, line.split()[2:4])
            assert abs(sx - hit["local_x"]) <= 2 and abs(sy - hit["local_y"]) <= 2, (line, hit)
    finally:
        s.stop()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-zones-") as directory:
        if sys.argv[1:] == ["--x11"]:
            x11(Path(directory))
        elif sys.argv[1:] == ["--outputs"]:
            reconnect(Path(directory))
        else:
            run(Path(directory))
    print("PASS hybrid zones")
