#!/usr/bin/env python3
"""Classic: an internal output seam resists a dragged window, not the pointer."""
from wayland_test_socket import wayland_display_name
import os
from pathlib import Path
import subprocess
import tempfile

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process

BTN_LEFT = 0x110
GAP = 8

CONFIG = """
[compositor]
desktop_mode = "classic"
focus_zoom = "keep"
window_gap = 8
window_controls = "buttons"
snap_to_edges = true
xwayland = false

[[outputs]]
name = "HEADLESS-1"
scale = 1
x = -1280
y = 0
[[outputs]]
name = "HEADLESS-2"
scale = 1.25
x = 0
y = 0
"""


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-move-seam-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        process, log = spawn_compositor(tmp, outputs="2", config_content=CONFIG)
        client = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                left, right = sorted(ipc.get_outputs(), key=lambda out: out["x"])
                seam = right["x"]
                assert left["x"] < 0 and seam == left["x"] + left["logical_width"]
                assert left["scale"] != right["scale"], (left, right)
                y = min(left["logical_height"], right["logical_height"]) // 2
                display = wayland_display_name(tmp)
                client = subprocess.Popen(
                    [str(tmp / "client")],
                    env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                             REDIWM_TEST_DECORATION="server"),
                )
                wid = wait_for(lambda: next(iter(ipc.get_windows()), None), "window did not map")["id"]
                ipc.action("set_camera", {"x": 0, "y": 0})

                def frame():
                    box = ipc.get_window_debug(wid)["chrome_box"]
                    cam = ipc.get_state()["camera"]
                    return (round(box["x"] - cam["x"]), round(box["y"] - cam["y"]),
                            box["width"], box["height"])

                def title():
                    box = next(w["global_box"] for w in ipc.get_widget_tree(f"window/{wid}")["widgets"]
                               if w["path"] == f"window/{wid}/titlebar")
                    return round(box["x"] + box["width"] * 0.4), round(box["y"] + box["height"] / 2)

                def cursor(x, py):
                    ipc.move_cursor(x, py)
                    state = ipc.get_input_state()
                    assert abs(state["pointer_x"] - x) < 1 and abs(state["pointer_y"] - py) < 1, state

                def start(arm=True):
                    ipc.action("move_window_to", {"id": wid, "x": left["x"] + 240, "y": 180})
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                    original = frame()
                    x, py = title()
                    cursor(x, py)
                    ipc.pointer_button(BTN_LEFT, True)
                    cursor(seam - 20, y)
                    if arm:
                        cursor(seam - 1, y)
                    return original

                # Pointer alone crosses without resistance or cursor warp.
                cursor(seam - 1, y)
                cursor(seam + 5, y)
                original = start()
                at_edge = frame()
                cursor(seam + 5, y)
                held = frame()
                assert abs(held[0] - at_edge[0]) <= 2, (at_edge, held)
                cursor(seam + 11, y)
                assert frame()[0] == held[0], (held, frame())
                ipc.pointer_button(BTN_LEFT, False)
                # The half tile belongs to the origin, not the output
                # currently under the unmodified pointer.
                inner = left["logical_width"] - 3 * GAP
                expected_x = left["x"] + 2 * GAP + inner // 2
                expected_w = inner - inner // 2
                wait_for(lambda: frame()[0] == expected_x and frame()[2] == expected_w,
                         "seam release did not half-tile on origin")
                ipc.wait_for("window_geometry_settled", window_id=wid)
                x, py = title()
                cursor(x, py)
                ipc.pointer_button(BTN_LEFT, True)
                cursor(left["x"] + 480, y)
                ipc.pointer_button(BTN_LEFT, False)
                wait_for(lambda: frame()[2:] == original[2:], "tile did not restore original size")
                ipc.wait_for("window_geometry_settled", window_id=wid)

                # A continuing move goes directly to the actual position
                # past the 12px strip, without artificial displacement debt.
                original = start(arm=False)
                cursor(seam + 5, y)
                held = frame()
                cursor(seam + 13, y)
                crossed = frame()
                assert 11 <= crossed[0] - held[0] <= 15, (held, crossed)
                cursor(seam + 100, y)
                assert abs(frame()[0] - crossed[0] - 87) <= 2
                ipc.pointer_button(BTN_LEFT, False)
                wait_for(lambda: frame()[2:] == original[2:], "crossing resized the window")

                # Reverse back from the strip and release away from the edge.
                original = start()
                cursor(seam + 4, y)
                cursor(seam - 30, y)
                ipc.pointer_button(BTN_LEFT, False)
                wait_for(lambda: frame()[2:] == original[2:], "reversal retained a stale snap")
                print("PASS: logical seam hold, origin drop, free crossing/reversal and unmodified pointer")
        finally:
            if client is not None:
                client.terminate()
                try:
                    client.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    client.kill()
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
