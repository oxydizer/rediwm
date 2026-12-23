#!/usr/bin/env python3
"""Taskbar auto-hide: the Settings toggle and reload, the strip a maximized
window gets, the edge reveal and its delays, holding on the bar, no reveal while
a button is held, and the start menu keeping the bar out.

`shown()` asks the compositor what is under the bar's center: a parked bar has
its tree disabled, so the window beneath takes the hit."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import tomllib

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

BTN_LEFT = 0x110
# taskbar/reveal.zig: reveal_delay_ms, hide_delay_ms.
REVEAL_DELAY = .12
HIDE_DELAY = .4


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-taskbar-auto-hide-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config_path = tmp / "rediwm-config.toml"
        config = ('[compositor]\nxwayland = false\nfocus_zoom = "keep"\ndock_enabled = false\n'
                  '[desktop]\nenabled = false\n[animations]\nenabled = false\n')
        env_extra = {"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CONFIG_HOME": str(tmp / "config"),
                     "XDG_DATA_HOME": str(tmp / "data"), "XDG_CACHE_HOME": str(tmp / "cache"),
                     "XDG_STATE_HOME": str(tmp / "state")}
        process, log = spawn_compositor(tmp, config_content=config, env_extra=env_extra)
        client = None
        second_client = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                ui = UIDriver(ipc)
                info = ipc.get_outputs()[0]
                width, height = info["logical_width"], info["logical_height"]
                bar = ipc.get_shell_state()["taskbars"][0]["box"]
                assert bar["y"] + bar["height"] == height, bar
                center = (bar["x"] + bar["width"] // 2, bar["y"] + bar["height"] // 2)
                middle = (width // 2, height // 3)

                def shown():
                    return ipc.hit_test(*center)["target_type"] == "taskbar"

                def hidden():
                    return not shown()

                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*")
                                                 if not p.name.endswith(".lock")), None), "display")
                with (tmp / "client.log").open("w") as client_log:
                    client = subprocess.Popen(
                        [str(tmp / "client"), "--app-id", "autohide", "--title", "Auto hide"],
                        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                                 REDIWM_TEST_DECORATION="server", REDIWM_TEST_RESIZE="1"),
                        stdout=client_log, stderr=client_log)
                win = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "autohide"), None), "client map")
                win_id = win["id"]
                ipc.maximize(win_id)
                wait_for(lambda: next(w for w in ipc.get_windows() if w["id"] == win_id).get("is_maximized") is True, "maximize")

                def window_bottom():
                    ipc.wait_for("window_geometry_settled", window_id=win_id)
                    box = ipc.get_window_debug(win_id)["chrome_box"]
                    # At 100% zoom, the Canvas offset converts world to output coordinates.
                    return box["y"] - ipc.action("get_camera")["y"] + box["height"]

                # Off (the default): the bar is in place and reserves its strip.
                ipc.move_cursor(*middle)
                ipc.wait_for_frame()
                assert shown(), "a bar that never hides was not hit-testable"
                wait_for(lambda: window_bottom() == height - bar["height"], "maximized window did not leave the strip")

                # Most of the focused maximized frame is still visible. Its chip
                # should bring both clipped edges back into the work area.
                ipc.action("set_camera", {"x": width // 5, "y": height // 6})
                offset = ipc.action("get_camera")
                assert offset["x"] > 0 and offset["y"] > 0, offset
                chips = ipc.get_shell_state()["taskbars"][0]["chips"]
                chip = next(c["box"] for c in chips if c["window_id"] == win_id)
                ipc.click_at(chip["x"] + chip["width"] // 2, chip["y"] + chip["height"] // 2)
                def aligned():
                    offset = ipc.action("get_camera")
                    return abs(offset["x"]) <= 1 and abs(offset["y"]) <= 1

                wait_for(aligned, "taskbar click did not realign the maximized frame")
                assert ipc.get_focused_window()["id"] == win_id

                # Fullscreen must suppress the bar, and leaving fullscreen
                # must restore it when auto-hide is disabled.
                ipc.fullscreen(win_id)
                wait_for(lambda: ipc.get_window_debug(win_id)["fullscreen"], "window did not enter fullscreen")
                wait_for(hidden, "taskbar remained above a fullscreen window with auto-hide off")
                ipc.fullscreen(win_id)
                wait_for(lambda: not ipc.get_window_debug(win_id)["fullscreen"], "window did not leave fullscreen")
                wait_for(shown, "taskbar did not return after fullscreen with auto-hide off")

                # Fullscreen visibility follows the focused toplevel, not
                # whichever window happens to be first in the world list.
                second_log_path = tmp / "second-client.log"
                with second_log_path.open("w") as second_log:
                    second_client = subprocess.Popen(
                        [str(tmp / "client"), "--app-id", "autohide-second", "--title", "Second window"],
                        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                                 REDIWM_TEST_DECORATION="server", REDIWM_TEST_RESIZE="1"),
                        stdout=second_log, stderr=second_log)
                second_win = wait_for(
                    lambda: next((w for w in ipc.get_windows() if w["app_id"] == "autohide-second"), None),
                    "second client map")
                second_id = second_win["id"]
                ipc.focus_window(second_id)
                wait_for(
                    lambda: (ipc.get_focused_window() or {}).get("id") == second_id,
                    "second window did not receive focus")
                ipc.fullscreen(second_id)
                wait_for(lambda: ipc.get_window_debug(second_id)["fullscreen"],
                         "focused second window did not enter fullscreen")
                wait_for(hidden, "taskbar remained above the focused fullscreen window")
                ipc.fullscreen(second_id)
                wait_for(lambda: not ipc.get_window_debug(second_id)["fullscreen"],
                         "second window did not leave fullscreen")
                wait_for(shown, "taskbar did not return after second window fullscreen")
                second_client.terminate()
                second_client.wait(timeout=2)
                second_client = None
                wait_for(
                    lambda: not any(w["id"] == second_id for w in ipc.get_windows()),
                    "second window did not close")

                # Settings turns it on, saves it, and windows take the whole edge.
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled("control_center")
                toggle = ui.scroll_into_view("taskbar_auto_hide")
                assert toggle["on"] is False, toggle
                box = toggle["global_box"]
                ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                wait_for(lambda: tomllib.loads(config_path.read_text())["compositor"].get("taskbar_auto_hide") is True,
                         "Settings toggle did not save taskbar_auto_hide")
                ipc.close_panel("control_center")
                ipc.move_cursor(*middle)
                wait_for(hidden, "bar did not hide once auto-hide was on")
                wait_for(lambda: window_bottom() == height, "maximized window did not take the freed strip")
                assert ipc.get_shell_state()["taskbars"][0]["box"] == bar, "the resting box moved"

                # The edge reveals it, after the delay rather than at once.
                started = time.monotonic()
                ipc.move_cursor(center[0], height - 1)
                early = shown()
                if time.monotonic() - started < REVEAL_DELAY / 2:
                    assert not early, "bar revealed without waiting for the delay"
                wait_for(shown, "edge did not reveal the bar", timeout=5)

                # A revealed auto-hide bar must also yield to fullscreen.
                ipc.fullscreen(win_id)
                wait_for(lambda: ipc.get_window_debug(win_id)["fullscreen"], "window did not enter fullscreen with auto-hide on")
                wait_for(hidden, "revealed taskbar remained above a fullscreen window")
                ipc.fullscreen(win_id)
                wait_for(lambda: not ipc.get_window_debug(win_id)["fullscreen"], "window did not leave fullscreen with auto-hide on")
                wait_for(shown, "revealed taskbar did not return after fullscreen")

                # On the bar it stays out.
                ipc.move_cursor(*center)
                time.sleep(HIDE_DELAY + .3)
                assert shown(), "bar hid with the pointer on it"

                # Leaving waits for the hide delay, then the bar goes.
                started = time.monotonic()
                ipc.move_cursor(*middle)
                early = shown()
                if time.monotonic() - started < HIDE_DELAY / 2:
                    assert early, "bar hid without waiting for the delay"
                wait_for(hidden, "bar did not hide after the pointer left", timeout=5)

                # A held button (a drag or selection) never raises it.
                ipc.pointer_button(BTN_LEFT, True)
                ipc.move_cursor(center[0], height - 1)
                time.sleep(REVEAL_DELAY + .4)
                assert hidden(), "bar revealed while a button was held"
                ipc.pointer_button(BTN_LEFT, False)
                ipc.move_cursor(center[0] + 1, height - 1)
                wait_for(shown, "edge did not reveal the bar after the release", timeout=5)
                ipc.move_cursor(*middle)
                wait_for(hidden, "bar did not hide again", timeout=5)

                # The start menu brings the bar out and keeps it there while open.
                ipc.open_start_menu()
                wait_for(shown, "start menu did not reveal the bar", timeout=5)
                ipc.move_cursor(*middle)
                time.sleep(HIDE_DELAY + .3)
                assert shown(), "bar hid under an open start menu"
                ipc.close_panel("start_menu")
                wait_for(hidden, "bar did not hide once the start menu closed", timeout=5)

                # A reload that turns it off brings the bar back and reserves the strip.
                text = config_path.read_text().replace("taskbar_auto_hide = true", "taskbar_auto_hide = false")
                assert "taskbar_auto_hide = false" in text, text
                config_path.write_text(text)
                ipc.reload_config()
                wait_for(shown, "bar did not return when auto-hide was turned off", timeout=5)
                wait_for(lambda: window_bottom() == height - bar["height"], "maximized window did not give the strip back")
                time.sleep(HIDE_DELAY + .3)
                assert shown(), "bar hid with auto-hide off"
                # Settings reads the reloaded value back.
                ipc.action("open_appearance")
                ipc.wait_for_panel_settled("control_center")
                assert ui.scroll_into_view("taskbar_auto_hide")["on"] is False
        finally:
            if client:
                client.terminate()
                try:
                    client.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    client.kill()
            if second_client:
                second_client.terminate()
                try:
                    second_client.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    second_client.kill()
            stop_process(process)
            log.close()
    print("taskbar_auto_hide: ok")


def popup_anchors():
    """Start and Calendar use the revealed bar, not the window work area."""
    for edge, gap, projected in (("bottom", 0, True), ("bottom", 18, False),
                                 ("top", 18, False), ("left", 18, False),
                                 ("right", 18, False)):
        with tempfile.TemporaryDirectory(prefix="rediwm-autohide-anchors-") as directory:
            tmp = Path(directory)
            config = (
                '[compositor]\nxwayland = false\ndock_enabled = false\ntaskbar_auto_hide = true\n'
                f'taskbar_position = "{edge}"\npopup_projection = {str(projected).lower()}\n'
                f'start_projection = {str(projected).lower()}\n'
                # Required items must be listed even when hidden. An incomplete
                # list rejects the whole config, including the edge and auto-hide.
                'taskbar_items = ["left:start", "-left:windows", "-right:tray", '
                '"-right:battery", "-right:wifi", "-right:volume", "right:clock", '
                '"-right:power", "-right:capture", "-right:wired", '
                '"-right:input_source", "-right:desktop_mode", "-right:transfers", "-right:notifications"]\n'
                '[desktop]\nenabled = false\n[animations]\nenabled = false\n'
                f'[theme]\ntaskbar_edge_gap = {gap}\n'
            )
            process, log = spawn_compositor(tmp, config_content=config, env_extra={
                "DBUS_SESSION_BUS_ADDRESS": "",
                "XDG_DATA_HOME": str(tmp / "data"),
                "XDG_CACHE_HOME": str(tmp / "cache"),
                "REDIWM_THEME": "",
            })
            try:
                with IPCClient(tmp, timeout=15) as ipc:
                    ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                    display = ipc.get_outputs()[0]
                    bar = ipc.get_shell_state()["taskbars"][0]["box"]
                    width = display["logical_width"]
                    height = display["logical_height"]
                    edge_gap = {
                        "bottom": height - bar["y"] - bar["height"],
                        "top": bar["y"],
                        "left": bar["x"],
                        "right": width - bar["x"] - bar["width"],
                    }
                    assert edge_gap[edge] == gap, ("fixture did not apply edge/gap", edge, gap, bar)
                    center = (width // 2, height // 2)
                    ipc.move_cursor(*center)

                    def facing_distance(panel):
                        return {
                            "bottom": bar["y"] - panel["y"] - panel["height"],
                            "top": panel["y"] - bar["y"] - bar["height"],
                            "right": bar["x"] - panel["x"] - panel["width"],
                            "left": panel["x"] - bar["x"] - bar["width"],
                        }[edge]

                    def start_box():
                        state = ipc.get_shell_state().get("start_menu")
                        return state and state["box"]

                    ipc.open_start_menu()
                    panel = wait_for(start_box, "Start did not expose its bounds")
                    distance = facing_distance(panel)
                    assert 0 <= distance <= 48, (edge, gap, projected, bar, panel, distance)
                    # The layout is stable even when a parked bar has to reveal.
                    ui = UIDriver(ipc)
                    button = ui.panel_target("taskbar", "taskbar/start")["global_box"]
                    start_hit = (button["x"] + button["width"] // 2,
                                 button["y"] + button["height"] // 2)
                    wait_for(lambda: ipc.hit_test(*start_hit)["widget"] == "start_button",
                             "Start did not reveal its taskbar")
                    assert start_box() == panel, (edge, panel, start_box())
                    ipc.close_panel("start_menu")
                    ipc.wait_for("menu_closed", timeout_ms=5000)

                    edge_point = {"bottom": (width // 2, height - 1), "top": (width // 2, 0),
                                  "left": (0, height // 2), "right": (width - 1, height // 2)}[edge]
                    ipc.move_cursor(*edge_point)
                    clock = ui.panel_target("taskbar", "taskbar/clock")["global_box"]
                    clock_hit = (clock["x"] + clock["width"] // 2,
                                 clock["y"] + clock["height"] // 2)
                    wait_for(lambda: ipc.hit_test(*clock_hit)["widget"] == "clock", "clock did not reveal")
                    ui.panel_click("taskbar", "taskbar/clock")

                    def inward(distance):
                        return {"bottom": (clock_hit[0], bar["y"] - distance),
                                "top": (clock_hit[0], bar["y"] + bar["height"] + distance),
                                "left": (bar["x"] + bar["width"] + distance, clock_hit[1]),
                                "right": (bar["x"] - distance, clock_hit[1])}[edge]

                    # Check both the popup body and the clear strip between
                    # it and the bar. A test that only checks the body would
                    # also pass with the old anchor.
                    wait_for(lambda: ipc.hit_test(*inward(64))["target_type"] == "calendar",
                             "Calendar did not open inward of its clock")
                    nearest = ipc.hit_test(*inward(2))
                    assert nearest["target_type"] != "calendar", (edge, gap, bar, nearest)
            except Exception:
                print((tmp / "compositor.log").read_text()[-6000:])
                raise
            finally:
                stop_process(process)
                log.close()
        print(f"PASS: Start and Calendar anchor to the revealed {edge} taskbar (gap {gap})")


if __name__ == "__main__":
    if "--popup-anchors-only" not in sys.argv:
        run()
    popup_anchors()
