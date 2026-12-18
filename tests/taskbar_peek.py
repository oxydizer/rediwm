#!/usr/bin/env python3
"""Taskbar preview and window context menu in isolated headless sessions."""
import os
import signal
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver


MENU = "taskbar_window_menu"


def open_menu(ui, wid):
    ui.panel_click("taskbar", f"chip_{wid}", button=0x111)
    ui.ipc.wait_for_frame()


def center(box):
    return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2


def intersection(a, b):
    x, y = max(a["x"], b["x"]), max(a["y"], b["y"])
    w = min(a["x"] + a["width"], b["x"] + b["width"]) - x
    h = min(a["y"] + a["height"], b["y"] + b["height"]) - y
    assert w > 0 and h > 0, f"windows do not overlap: {a}, {b}"
    return {"x": x, "y": y, "width": w, "height": h}


def outside_corner(ipc):
    output = ipc.get_outputs()[0]
    return output["x"] + output["logical_width"] // 32, output["y"] + output["logical_height"] // 32


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-peek-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        process, log = spawn_compositor(tmp, scale=os.environ.get("REDIWM_TEST_SCALE", "1"), config_content='''[compositor]
xwayland = false
inactive_opacity = 0.8
[[window_rules]]
app_id = "peek.a"
opacity = 0.7
''', env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp / "cache"), "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data")})
        clients = []
        client_logs = {}
        try:
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock")), None), "display")
                for name in ("peek.a", "peek.b"):
                    client_logs[name] = (tmp / f"{name}.log").open("w")
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name],
                        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display),
                        stdout=client_logs[name], stderr=subprocess.DEVNULL))
                    wait_for(lambda: any(w["app_id"] == name for w in ipc.get_windows()), name)
                wins = {w["app_id"]: w["id"] for w in ipc.get_windows()}
                a, b = wins["peek.a"], wins["peek.b"]
                ipc.action('move_window_to', {"id": a, "x": 50, "y": 50})
                ipc.action('move_window_to', {"id": b, "x": 600, "y": 50})
                ipc.action('focus_window', {"id": b})
                # Ahead of the real clock: freezing it earlier would rewind the
                # windows' open fade and leave them invisible.
                now = int(time.monotonic() * 1000) + 2000

                def advance(ms=200):
                    nonlocal now
                    now += ms
                    ipc.action('set_anim_time', {"ms": now})
                    ipc.wait_for_frame()

                def hover(wid):
                    ui.panel_hover("taskbar", f"chip_{wid}")
                    ipc.wait_for_frame()

                def opacity(wid):
                    return ipc.request(raw_cmd={"version": 1, "command": 'get_window_rules', "params": {"id": wid}})["live"]["effective_opacity"]

                def check(x, y, focused=None):
                    assert abs(opacity(a) - x) < .001, (opacity(a), x)
                    assert abs(opacity(b) - y) < .001, (opacity(b), y)
                    assert ipc.get_focused_window()["id"] == (b if focused is None else focused)

                def shot(name):
                    path = tmp / f"{name}.png"
                    ipc.screenshot(str(path))
                    box = ipc.get_window_debug(b)["client_box"]
                    output = ipc.get_outputs()[0]
                    cx, cy = center(box)
                    half_w, half_h = box["width"] // 8, box["height"] // 8
                    scale = output["scale"]
                    with Image.open(path) as image:
                        crop = (round((cx - half_w - output["x"]) * scale),
                                round((cy - half_h - output["y"]) * scale),
                                round((cx + half_w - output["x"]) * scale),
                                round((cy + half_h - output["y"]) * scale))
                        return image.convert("RGB").crop(crop)

                advance()
                hover(a)
                advance()
                check(.56, 1)
                baseline = shot("baseline")
                ipc.key(125, True)  # Left Super; pointer already on the chip.
                ipc.wait_for_frame()
                advance(50)
                assert .2 < opacity(b) < 1
                advance()
                check(.9, .2)
                assert ImageChops.difference(baseline, shot("dimmed")).getbbox()
                hover(b)
                assert abs(opacity(b) - .9) < .001
                advance()
                check(.2, .9)
                hover(a)
                advance()
                ipc.key(125, False)
                ipc.wait_for_frame()
                advance(50)
                assert .2 < opacity(b) < 1
                advance()
                check(.56, 1)
                assert ImageChops.difference(baseline, shot("restored")).getbbox() is None
                # Super before hover, leaving the bar, and mid-fade reversal.
                ipc.move_cursor(*outside_corner(ipc))
                ipc.key(125, True)
                hover(a)
                advance(30)
                ipc.key(125, False)
                ipc.wait_for_frame()
                before = opacity(b)
                advance(30)
                assert before < opacity(b) < 1
                advance()
                check(.56, 1)
                ipc.key(125, True)
                ipc.wait_for_frame()
                advance()
                check(.9, .2)
                ipc.move_cursor(*outside_corner(ipc))
                ipc.wait_for_frame()
                advance()
                check(.9, .2)
                # An overlapping dimmed window must not intercept preview input.
                ipc.action('move_window_to', {"id": b, "x": 100, "y": 100})
                # The selected client receives clicks and scroll with Super held.
                advance(1000)  # Finish the move while the animation clock is frozen.
                ipc.wait_for("window_geometry_settled", window_id=b)
                overlap = intersection(ipc.get_window_debug(a)["client_box"], ipc.get_window_debug(b)["client_box"])
                ipc.move_cursor(*center(overlap))
                ipc.action('pointer_button', {"button": 272, "pressed": True})
                ipc.action('pointer_button', {"button": 272, "pressed": False})
                ipc.scroll(0, 10)
                advance()
                check(.9, .2, focused=a)
                def received_input():
                    text = (tmp / "peek.a.log").read_text()
                    return "button 272 1" in text and "button 272 0" in text and "axis " in text
                wait_for(received_input, "previewed client did not receive input")
                ipc.key(125, False)
                ipc.wait_for_frame()
                advance()
                check(.7, .8, focused=a)
                # Pressing Super away from a chip must not resurrect the latch.
                ipc.key(125, True)
                ipc.wait_for_frame()
                advance()
                check(.7, .8, focused=a)
                hover(a)
                advance()
                check(.9, .2, focused=a)
                ipc.action('close_window', {"id": a})
                wait_for(lambda: len(ipc.get_windows()) == 1, "previewed client did not close")
                ipc.wait_for_frame()
                advance()
                assert abs(opacity(b) - 1) < .001
                ipc.key(125, False)
            print("PASS: taskbar peek, switching, fades, configured opacity, pixels, overlapping-window input, focus and close")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-3000:])
            raise
        finally:
            for client in clients:
                stop_process(client)
            for handle in client_logs.values():
                handle.close()
            stop_process(process)
            log.close()


def context_menu():
    """Window actions work independently of preview animation/rendering."""
    with tempfile.TemporaryDirectory(prefix="rediwm-window-menu-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        process, log = spawn_compositor(tmp, scale=float(os.environ.get("REDIWM_TEST_SCALE", "1")),
            renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
            config_content='[compositor]\nxwayland = false\n[animations]\nenabled = false\n', env_extra={
                "DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp / "cache"),
                "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data")})
        clients = []
        try:
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock")), None), "display")

                def launch(name):
                    client = subprocess.Popen([str(tmp / "client"), "--app-id", name],
                        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display),
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    clients.append(client)
                    window = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == name), None), name)
                    ipc.wait_for_frame()
                    return client, window["id"]

                def key(code):
                    ipc.key(code, True)
                    ipc.key(code, False)

                client, wid = launch("menu.close")
                other, other_id = launch("menu.other")
                open_menu(ui, wid)
                assert ipc.get_focused_window()["id"] == other_id
                preview = os.environ.get("REDIWM_MENU_PREVIEW")
                if preview:
                    Path(preview).unlink(missing_ok=True)
                    ipc.screenshot(preview)
                top = ui.panel_target(MENU, "always_on_top")["global_box"]
                close = ui.panel_target(MENU, "close")["global_box"]
                top_end = top["y"] + top["height"]
                assert top_end < close["y"], "No separator between the menu actions"
                # The gap is intentionally not a widget: click inside it.
                ipc.click_at(center(top)[0], (top_end + close["y"]) // 2)
                assert len(ipc.get_windows()) == 2
                assert ui.panel_target(MENU, "always_on_top")["checked"] is False
                key(1)  # Escape dismisses without closing the window.
                assert len(ipc.get_windows()) == 2
                assert not ui.widgets(MENU), "Escape did not dismiss the menu"
                open_menu(ui, wid)
                outside = outside_corner(ipc)
                root = ui.panel_target(MENU, MENU)["global_box"]
                assert not (root["x"] <= outside[0] < root["x"] + root["width"]
                            and root["y"] <= outside[1] < root["y"] + root["height"])
                ipc.click_at(*outside)  # Outside press and release are swallowed.
                assert len(ipc.get_windows()) == 2
                assert not ui.widgets(MENU), "outside press did not dismiss the menu"
                open_menu(ui, wid)
                ui.panel_click(MENU, "close")
                wait_for(lambda: len(ipc.get_windows()) == 1, "menu Close did not close the client")
                assert client.wait(timeout=5) == 0
                open_menu(ui, other_id)
                other.terminate()
                wait_for(lambda: not ipc.get_windows(), "menu target did not disappear")
                client, wid = launch("menu.hung")
                ipc.action('minimize_window', {"id": wid})
                ipc.wait_for_frame()
                client.send_signal(signal.SIGSTOP)
                open_menu(ui, wid)
                assert next(w for w in ipc.get_windows() if w["id"] == wid)["is_minimized"]
                key(108)
                assert ui.panel_target(MENU, "always_on_top")["is_focused"]
                key(108)  # Down skips the separator.
                assert ui.panel_target(MENU, "close")["is_focused"]
                key(108)
                assert ui.panel_target(MENU, "force_close")["is_focused"]
                key(28)
                wait_for(lambda: not ipc.get_windows(), "Force Close did not remove hung client")
                assert client.wait(timeout=5) == -signal.SIGKILL
                ipc.open_control_center()
                shell = wait_for(lambda: next((w for w in ipc.get_windows() if w["backend"] == "shell"), None), "Settings window")
                open_menu(ui, shell["id"])
                key(103)  # Up selects Force Close directly.
                assert ui.panel_target(MENU, "force_close")["is_focused"]
                key(28)
                wait_for(lambda: not ipc.get_windows(), "Force Close did not close Settings")
                assert process.poll() is None
            print("PASS: taskbar menu: Close, Force Close, separator, dismissal, minimized and disappearing targets")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-3000:])
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()


def always_on_top():
    """The window menu's Always on Top row keeps a window above raised ones."""
    with tempfile.TemporaryDirectory(prefix="rediwm-on-top-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        process, log = spawn_compositor(tmp, scale=float(os.environ.get("REDIWM_TEST_SCALE", "1")),
            renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
            config_content='[compositor]\nxwayland = false\n[animations]\nenabled = false\n'
                '[[window_rules]]\napp_id = "top.rule"\nalways_on_top = true\n', env_extra={
                "DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp / "cache"),
                "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data")})
        clients = []
        try:
            with IPCClient(tmp) as ipc:
                ui = UIDriver(ipc)
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock")), None), "display")

                def launch(name):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name],
                        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display),
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
                    window = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == name), None), name)
                    return window["id"]

                def window(wid):
                    return next(w for w in ipc.get_windows() if w["id"] == wid)

                def toggle(wid):
                    open_menu(ui, wid)
                    assert ui.panel_target(MENU, "always_on_top")["checked"] == window(wid).get("is_always_on_top", False)
                    ui.panel_click(MENU, "always_on_top")
                    ipc.wait_for_frame()

                def on_top_at(x, y):
                    for w in ipc.get_windows():
                        if not w["is_minimized"]:
                            ipc.wait_for("window_geometry_settled", window_id=w["id"])
                    ipc.wait_for_frame()
                    return ipc.hit_test(x, y).get("window_id")

                low, high = launch("top.low"), launch("top.high")
                ipc.action('move_window_to', {"id": low, "x": 100, "y": 100})
                ipc.action('move_window_to', {"id": high, "x": 140, "y": 140})
                ipc.focus_window(high)
                for wid in (low, high):
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                overlap = center(intersection(ipc.get_window_debug(low)["client_box"],
                                              ipc.get_window_debug(high)["client_box"]))
                assert on_top_at(*overlap) == high
                assert not window(low).get("is_always_on_top")

                toggle(low)
                assert window(low).get("is_always_on_top") is True, window(low)
                assert ipc.get_focused_window()["id"] == high, "the menu toggle must not focus"
                assert on_top_at(*overlap) == low
                ipc.focus_window(high)  # Raising an ordinary window stops below it.
                assert ipc.get_focused_window()["id"] == high
                assert on_top_at(*overlap) == low
                ipc.fullscreen(high)  # A fullscreen window too.
                assert on_top_at(*overlap) == low
                ipc.fullscreen(high)
                ipc.minimize(low)
                assert on_top_at(*overlap) == high, "a minimized window stays hidden"
                ipc.restore(low)
                assert window(low).get("is_always_on_top") is True
                assert on_top_at(*overlap) == low

                assert ipc.get_focused_window()["id"] == low  # restore focused it
                toggle(low)
                assert not window(low).get("is_always_on_top"), window(low)
                assert on_top_at(*overlap) == low, "the active window stays on top when unpinned"
                ipc.focus_window(high)
                assert on_top_at(*overlap) == high

                # A rule turns it on for a new window, which maps above the
                # focused one; the user's choice then wins over the rule.
                ruled = launch("top.rule")
                assert window(ruled).get("is_always_on_top") is True
                rules = ipc.request(raw_cmd={"version": 1, "command": 'get_window_rules', "params": {"id": ruled}})
                assert rules["live"]["always_on_top"] is True, rules
                ipc.action('move_window_to', {"id": ruled, "x": 160, "y": 160})
                ipc.focus_window(high)
                assert on_top_at(*overlap) == ruled
                # Two pinned windows: unpinning one leaves the other on top,
                # and an unpinned window goes under the active one at once.
                toggle(low)
                assert window(low).get("is_always_on_top") is True
                assert on_top_at(*overlap) == low
                toggle(ruled)
                assert not window(ruled).get("is_always_on_top")
                assert ipc.get_focused_window()["id"] == high
                assert on_top_at(*overlap) == low
                toggle(low)
                assert not window(low).get("is_always_on_top")
                assert on_top_at(*overlap) == high, "unpinned windows go under the active window"
                assert process.poll() is None
            print("PASS: Always on Top: menu toggle, raise, fullscreen, minimize, rule, override and unpinning")
        except Exception:
            log.flush()
            print((tmp / "compositor.log").read_text()[-3000:])
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()


if __name__ == "__main__":
    context_menu()
    always_on_top()
    run()
