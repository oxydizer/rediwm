#!/usr/bin/env python3
"""Headless decoration negotiation and client-control regression tests."""
from wayland_test_socket import find_wayland_display_name, wayland_display_name
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from desktop_zoom import ROOT, build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-decorations-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        (tmp / "config.toml").write_text("")
        env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WLR_BACKENDS="headless",
                   WLR_HEADLESS_OUTPUTS="1", WLR_RENDERER="gles2", REDIWM_SCALE="1",
                   REDIWM_CONFIG=str(tmp / "config.toml"), REDIWM_IPC_AUTOMATION="1")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("REDIWM_SOCKET", None)
        clients = []
        with (tmp / "compositor.log").open("w") as log:
            compositor = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm")], env=env, stdout=log, stderr=log)
        try:
            ipc = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable")
            display = wayland_display_name(tmp)
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(10)
                sock.connect(str(ipc))
                reader = sock.makefile("r")

                def request(value):
                    sock.sendall((json.dumps(value) + "\n").encode())
                    result = json.loads(reader.readline())
                    assert "Ok" in result, result
                    return result["Ok"]

                def action(name, params):
                    return request({"version": 1, "command": name, "params": params})

                def windows():
                    return request({'version': 1, 'command': 'windows'})["Windows"]

                def key(code):
                    action('key', {"keycode": code, "pressed": True})
                    action('key', {"keycode": code, "pressed": False})

                for mode in ("absent", "client", "server", "default"):
                    path = tmp / (mode + ".log")
                    with path.open("w") as log:
                        client = subprocess.Popen([str(tmp / "client")], env=dict(env, WAYLAND_DISPLAY=display, REDIWM_TEST_DECORATION=mode, REDIWM_TEST_RESIZE="1"), stdout=log, stderr=log)
                    clients.append(client)
                    win = wait_for(lambda: next(iter(windows()), None), "client did not map")
                    decorated = mode == "server"
                    if decorated:
                        assert win["width"] > 400 and win["height"] > 260, win
                    else:
                        assert (win["width"], win["height"]) == (400, 260), win
                    if mode != "absent":
                        assert f"decoration {2 if decorated else 1}" in path.read_text(), path.read_text()
                    for policy, expected in (("always", True), ("never", False), ("automatic", decorated)):
                        vertical = '[theme]\nchrome_position = "right"\n[animations]\nenabled = false\n' if policy == "always" else ""
                        (tmp / "config.toml").write_text(f'[compositor]\nother_app_chrome = "{policy}"\n' + vertical)
                        action("reload_config", {})
                        win = wait_for(lambda: next((w for w in windows() if (w["width"] > 400) == expected), None),
                                       f"{policy} frame for {mode}")
                        if policy == "always":
                            # Only clients that asked for the frame get the hover header.
                            def header_pixels():
                                action("wait_for_frame", {})
                                region = {"x": win["x"] + 200, "y": win["y"] + 16, "width": 16, "height": 1}
                                return action("sample_pixels", region)["SamplePixels"]["pixels"]

                            uncovered = header_pixels()
                            action("move_cursor", {"x": win["x"] + win["width"] - 25, "y": win["y"] + 42})
                            hovered = header_pixels()
                            assert (hovered != uncovered) == decorated, (mode, win, uncovered[0], hovered[0])
                            debug = request({"version": 1, "command": "get_window_debug", "params": {"id": win["id"]}})["WindowDebug"]
                            offset = debug["client_box"]["y"] - debug["chrome_box"]["y"]
                            assert offset == debug["frame_border"], (mode, offset)
                            action("move_cursor", {"x": 900, "y": 500})
                    action('focus_window', {"id": win["id"]})
                    if mode == "client":
                        # F6 switches to SSD, F5 back to CSD, F7 unsets preference.
                        key(64)
                        wait_for(lambda: next((w for w in windows() if w["width"] > 400), None), "SSD switch failed")
                        key(63)
                        wait_for(lambda: next((w for w in windows() if (w["width"], w["height"]) == (400, 260)), None), "CSD switch left frame extents")
                        key(64)
                        wait_for(lambda: next((w for w in windows() if w["width"] > 400), None), "second SSD switch failed")
                        key(65)
                        win = wait_for(lambda: next((w for w in windows() if (w["width"], w["height"]) == (400, 260)), None), "unset preference failed")
                    if mode in ("absent", "client"):
                        # The former titlebar is client input, without any offset.
                        start = len(path.read_text())
                        action('move_cursor', {"x": win["x"] + 200, "y": win["y"] + 10})
                        wait_for(lambda: "enter main 200.000 10.000" in path.read_text()[start:], "client input offset or hidden titlebar")
                        action('drag', {"from_x": win["x"] + 5, "from_y": win["y"] + 5,
                                        "to_x": win["x"] + 35, "to_y": win["y"] + 25})
                        resized = wait_for(lambda: next((w for w in windows() if w["width"] == 370 and w["height"] == 240), None), "CSD resize failed")
                        assert (resized["x"], resized["y"]) == (win["x"] + 30, win["y"] + 20), resized
                        key(66)
                        maximized = wait_for(lambda: next((w for w in windows() if w["width"] > 400), None), "client maximize ignored")
                        assert maximized["width"] == 1280, maximized
                        key(68)
                        wait_for(lambda: next((w for w in windows() if w["is_minimized"]), None), "client minimize ignored")
                    action('close_window', {"id": win["id"]})
                    wait_for(lambda: not windows(), "client did not close")
                    client.wait(timeout=3)
                    print(f"PASS: {mode} decoration mode")
        except Exception:
            for path in tmp.glob("*.log"):
                print(path.name, path.read_text())
            raise
        finally:
            for process in clients + [compositor]:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=3)


def border_only():
    """Forced Border chrome wraps a client header without adding a titlebar."""
    with tempfile.TemporaryDirectory(prefix="rediwm-border-only-") as directory:
        tmp = Path(directory)
        build_client(tmp)

        def config(controls, policy="always"):
            return ('[compositor]\nxwayland = false\n'
                    f'other_app_chrome = "{policy}"\nwindow_controls = "{controls}"\n'
                    '[animations]\nenabled = false\n')

        compositor, log = spawn_compositor(tmp, config_content=config("border"))
        clients = []
        try:
            with IPCClient(tmp) as ipc:
                display = wait_for(lambda: find_wayland_display_name(tmp), "display")
                for mode in ("absent", "client", "server"):
                    # The preceding iteration deliberately leaves a different
                    # saved policy. Restore the initial scenario.
                    (tmp / "rediwm-config.toml").write_text(config("border"))
                    ipc.action("reload_config")
                    client_env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                                      REDIWM_TEST_DECORATION=mode)
                    client = subprocess.Popen([str(tmp / "client"), "--app-id", f"border-test.{mode}"],
                                              env=client_env, stdout=subprocess.DEVNULL)
                    clients.append(client)

                    def window():
                        return next((w for w in ipc.get_windows() if w["app_id"] == f"border-test.{mode}"), None)

                    wid = wait_for(window, f"{mode} window did not map")["id"]
                    ipc.wait_for("window_geometry_settled", window_id=wid)

                    def has_extra_header():
                        frame = ipc.get_window_debug(wid)
                        return frame["titlebar_height"] > frame["frame_border"]

                    def has_border_only():
                        frame = ipc.get_window_debug(wid)
                        return frame["frame_border"] > 0 and frame["titlebar_height"] == frame["frame_border"]

                    wait_for(has_extra_header if mode == "server" else has_border_only,
                             f"wrong frame for {mode} in Border mode")
                    # The border adds its depth to the theme's radius, as in Clint.
                    debug = ipc.get_window_debug(wid)
                    assert debug["frame_radius"] == ipc.action("get_theme")["tokens"]["radius_lg"] + debug["frame_border"], debug
                    if mode != "server":
                        # Hit the compositor strip, not a client title button.
                        frame = ipc.get_window_debug(wid)["chrome_box"]
                        ipc.click_at(round(frame["x"] + frame["width"] / 2), round(frame["y"] + 2))
                        wait_for(lambda: window()["is_maximized"], "rim did not maximize the window")
                        ipc.wait_for("window_geometry_settled", window_id=wid)
                        (tmp / "rediwm-config.toml").write_text(config("buttons"))
                        ipc.action("reload_config")
                        wait_for(has_extra_header, "Buttons did not restore the server titlebar")
                        points = ipc.get_widget_tree(f"window/{wid}")["widgets"]
                        assert {w["name"] for w in points if w["role"] == "button"} == {"close", "minimize", "maximize"}, points
                        (tmp / "rediwm-config.toml").write_text(config("border"))
                        ipc.action("reload_config")
                        wait_for(has_border_only, "Border did not remove the duplicate titlebar")
                    # Live reload of controls changes negotiation without touching
                    # the saved preference. Cover missing, client and server
                    # decoration protocol requests on the same mapped window.
                    def has_no_header():
                        return ipc.get_window_debug(wid)["titlebar_height"] == 0

                    for saved in ("never", "automatic"):
                        (tmp / "rediwm-config.toml").write_text(config("buttons", saved))
                        ipc.action("reload_config")
                        expect_header = saved == "automatic" and mode == "server"
                        wait_for(has_extra_header if expect_header else has_no_header,
                                 f"Buttons did not restore {saved} for {mode}")
                        ipc.wait_for("window_geometry_settled", window_id=wid)
                        (tmp / "rediwm-config.toml").write_text(config("border", saved))
                        ipc.action("reload_config")
                        wait_for(has_extra_header if mode == "server" else has_border_only,
                                 f"Border did not override saved {saved} for {mode}")
                        ipc.wait_for("window_geometry_settled", window_id=wid)

                    tree = ipc.get_widget_tree(f"window/{wid}")["widgets"]
                    buttons = {w["name"] for w in tree if w["role"] == "button"}
                    if mode == "server":
                        assert buttons == {"close"}, tree
                        close = f"window/{wid}/close"
                        ipc.click_widget(close, button=0x111)
                        assert window() is not None, "secondary click closed the window"
                        ipc.click_widget(close)
                    else:
                        assert not buttons, ("the compositor rim added a button over client chrome", tree)
                        ipc.action("close_window", {"id": wid})
                    wait_for(lambda: window() is None, f"{mode} window did not close")
                    client.wait(timeout=3)
                    print(f"PASS: Border chrome on {mode} decorations")
        except Exception:
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(compositor)
            log.close()


def border_picking():
    """A client buffer that overhangs its XDG geometry cannot cover rim input."""
    with tempfile.TemporaryDirectory(prefix="rediwm-border-picking-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = ('[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                  'other_app_chrome = "always"\nwindow_controls = "border"\n[animations]\nenabled = false\n'
                  '[theme]\nborder_glow_enabled = true\nborder_glow = "#00ff00ff"\n')
        compositor, log = spawn_compositor(tmp, config_content=config,
            env_extra={"REDIWM_THEME": str(tmp / "rediwm-config.toml")})
        client = peer = None
        try:
            with IPCClient(tmp) as ipc:
                display = wait_for(lambda: find_wayland_display_name(tmp), "display")
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                           REDIWM_TEST_DECORATION="absent", REDIWM_TEST_EDGE="1")
                client = subprocess.Popen([str(tmp / "client"), "--app-id", "border-picking.overhang"],
                                          env=env, stdout=subprocess.DEVNULL)
                window = wait_for(lambda: next((w for w in ipc.get_windows()
                                               if w["app_id"] == "border-picking.overhang"), None), "fixture window")
                wid = window["id"]
                ipc.action("move_window_to", {"id": wid, "x": 40, "y": 80})
                ipc.wait_for("window_geometry_settled", window_id=wid)
                ipc.focus_window(wid)
                ipc.key_down_up(9)  # Fixture insets XDG geometry 8 px from the input/buffer edges.

                def inset_frame():
                    debug = ipc.get_window_debug(wid)
                    client_box = debug["client_box"]
                    return debug if (debug["buffer_width"] == client_box["width"] + 16
                                     and debug["buffer_height"] == client_box["height"] + 16) else None

                debug = wait_for(inset_frame, "client did not publish inset XDG geometry")
                assert debug["titlebar_height"] == debug["frame_border"] > 3, debug
                x, y, width, height = (round(debug["chrome_box"][k]) for k in ("x", "y", "width", "height"))
                points = {
                    "top": (x + width // 2, y + 2),
                    "left": (x + 2, y + height // 2),
                    "right": (x + width - 3, y + height // 2),
                    "bottom": (x + width // 2, y + height - 3),
                    "bottom left": (x + width // 8, y + height - 3),
                    "bottom right": (x + width - width // 8, y + height - 3),
                }
                for edge, point in points.items():
                    hit = ipc.hit_test(*point)
                    assert hit["target_type"] == "chrome" and hit["window_id"] == wid, (edge, hit)
                center = (x + width // 2, y + height // 2)
                inside = ipc.hit_test(*center)
                assert inside["target_type"] == "window" and inside["window_id"] == wid, inside

                # Content belongs to the same hovered toplevel as its rim.
                # Compare the actual painted pixels before and after leaving it.
                def top_pixels():
                    ipc.wait_for_frame()
                    sample = ipc.sample_pixels(center[0] - 12, y, 24, debug["frame_border"])
                    return sample.get("SamplePixels", sample)["pixels"]

                ipc.move_cursor(*center)
                rest = top_pixels()
                ipc.move_cursor(*points["top"])
                wait_for(lambda: top_pixels() != rest, "top rim did not light on hover")
                ipc.move_cursor(*center)
                wait_for(lambda: top_pixels() == rest, "top rim stayed lit over the same window's content")
                print("PASS: Border hover clears when entering the same client")

                # The non-focused window must own both the visible edge glow
                # and the click. Resolve the edge and sample region from its
                # live frame; this checks the real pointer hit and paint path.
                peer = subprocess.Popen([str(tmp / "client"), "--app-id", "border-picking.peer"],
                                        env=env, stdout=subprocess.DEVNULL)
                peer_id = wait_for(lambda: next((w["id"] for w in ipc.get_windows()
                                                if w["app_id"] == "border-picking.peer"), None), "peer window")
                ipc.action("move_window_to", {"id": peer_id, "x": 600, "y": 80})
                ipc.wait_for("window_geometry_settled", window_id=peer_id)
                ipc.focus_window(peer_id)
                ipc.wait_for("window_focused", window_id=peer_id)
                right = points["right"]
                assert ipc.hit_test(*right)["window_id"] == wid, "peer covers the tested rim"

                def edge_green():
                    ipc.wait_for_frame()
                    sample = ipc.sample_pixels(x + width - 4, right[1] - 4, 4, 8)
                    pixels = sample.get("SamplePixels", sample)["pixels"]
                    return max(((color >> 8) & 255) - max((color >> 16) & 255, color & 255)
                               for color in pixels)

                ipc.move_cursor(*center)
                rest_green = edge_green()
                ipc.move_cursor(*right)
                wait_for(lambda: edge_green() > rest_green + 25, "unfocused right rim did not glow")
                assert ipc.get_focused_window()["id"] == peer_id, "rim hover took keyboard focus"
                ipc.move_cursor(*center)
                wait_for(lambda: edge_green() <= rest_green + 5, "unfocused right rim stayed lit")
                assert ipc.get_focused_window()["id"] == peer_id, "leaving the rim took keyboard focus"

                ipc.click_at(*points["bottom"])
                wait_for(lambda: any(w["id"] == wid and w["is_minimized"] for w in ipc.get_windows()),
                         "visible bottom rim did not minimize the window")
                assert not next(w for w in ipc.get_windows() if w["id"] == peer_id)["is_minimized"]
                print("PASS: unfocused Border rim glows without stealing focus and acts on its own window")
        except Exception:
            print((tmp / "compositor.log").read_text()[-5000:])
            raise
        finally:
            for process in (peer, client):
                if process is not None:
                    stop_process(process)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    if "--border-picking" in sys.argv:
        border_picking()
    elif "--border-only" in sys.argv:
        border_only()
    else:
        run()
