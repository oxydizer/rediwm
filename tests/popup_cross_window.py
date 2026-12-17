#!/usr/bin/env python3
"""An opaque XDG popup must paint and accept input across tiled frames."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

from PIL import Image

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


CONFIG = """
[compositor]
desktop_mode = "tiling"
focus_zoom = "keep"
xwayland = false
inactive_dim = false
inactive_opacity = 1.0
window_gap = 0
window_controls = "border"

[animations]
enabled = false
"""


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-popup-cross-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        private = {
            key: str(tmp / key)
            for key in ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
                        "XDG_CACHE_HOME", "XDG_STATE_HOME")
        }
        compositor, log = spawn_compositor(
            tmp, config_content=CONFIG, scale="1",
            renderer=os.getenv("REDIWM_TEST_RENDERER", "gles2"),
            env_extra={
                **private,
                "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent-popup-bus",
            },
        )
        clients = {}
        failures = []
        try:
            with IPCClient(tmp) as ipc:
                ipc.wait_for("wallpaper_presented")
                display = next(
                    p.name for p in tmp.glob("wayland-*")
                    if not p.name.endswith(".lock")
                )

                def launch(name, color):
                    path = tmp / f"{name}.log"
                    env = {
                        **os.environ, **private,
                        "XDG_RUNTIME_DIR": str(tmp),
                        "WAYLAND_DISPLAY": display,
                        "REDIWM_TEST_DECORATION": "server",
                        "REDIWM_TEST_COMMANDS": "1",
                        "REDIWM_TEST_XDG_VERSION": "3",
                        "REDIWM_TEST_NO_CHILD": "1",
                        "REDIWM_TEST_HIDE_CURSOR": "1",
                        "REDIWM_TEST_FILL": color,
                        "REDIWM_TEST_POPUP_AT": "50,40",
                    }
                    with path.open("w") as out:
                        process = subprocess.Popen(
                            [str(tmp / "client"), "--app-id", name],
                            stdin=subprocess.PIPE, stdout=out,
                            stderr=subprocess.STDOUT, env=env, text=True,
                        )
                    clients[name] = (process, path)
                    return wait_for(
                        lambda: next(
                            (w["id"] for w in ipc.get_windows()
                             if w["app_id"] == name), None
                        ), f"{name}: map",
                    )

                ids = {
                    "popup-a": launch("popup-a", "ff0000ff"),
                    "popup-b": launch("popup-b", "ffff0000"),
                }
                for wid in ids.values():
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                ipc.wait_for_frame()

                def geometry(name):
                    return ipc.get_window_debug(ids[name])

                left, right = sorted(
                    ids, key=lambda name: geometry(name)["chrome_box"]["x"]
                )
                left_frame = geometry(left)["chrome_box"]
                right_frame = geometry(right)["chrome_box"]
                gap = right_frame["x"] - (
                    left_frame["x"] + left_frame["width"]
                )
                assert 0 <= gap < 50, (left_frame, right_frame)
                print("Tiled geometry:", left_frame, right_frame, flush=True)

                def popup_geometry(path):
                    return [
                        tuple(map(int, match))
                        for match in re.findall(
                            r"^popup (-?\d+) (-?\d+) (\d+) (\d+)",
                            path.read_text(), re.M,
                        )
                    ]

                def verify_pixels(label, box):
                    x, y, width, height = box
                    ipc.wait_for_frame()
                    path = tmp / f"{label}.png"
                    ipc.screenshot(path=str(path))
                    with Image.open(path) as image:
                        region = image.convert("RGB").crop(
                            (x + 2, y + 2,
                             x + width - 2, y + height - 2)
                        )
                        bad = [
                            (index, pixel)
                            for index, pixel in enumerate(
                                region.get_flattened_data()
                                if hasattr(region, "get_flattened_data")
                                else region.getdata()
                            )
                            if max(abs(a - b) for a, b in
                                   zip(pixel, (255, 255, 0))) > 5
                        ]
                    if bad:
                        index, pixel = bad[0]
                        point = (x + 2 + index % region.width,
                                 y + 2 + index // region.width)
                        message = (
                            f"{label}: {len(bad)} incorrect popup pixels; "
                            f"first at {point}: {pixel}"
                        )
                        print("FAIL:", message, flush=True)
                        failures.append(message)
                    else:
                        print("PASS:", label, flush=True)

                def check(owner, neighbor, direction):
                    process, path = clients[owner]
                    ipc.focus_window(ids[owner])
                    content = geometry(owner)["client_box"]
                    other = geometry(neighbor)["client_box"]
                    cx, cy = content["x"], content["y"]
                    ipc.click_at(cx + 20, cy + 20, button=273)
                    initial = wait_for(
                        lambda: popup_geometry(path),
                        f"{owner}: popup configure",
                    )[-1]
                    x, y, width, height = initial
                    verify_pixels(
                        f"{direction}-inside", (cx+x, cy+y, width, height)
                    )
                    count = len(popup_geometry(path))
                    if direction == "right":
                        target_x = other["x"] - cx - width // 2
                    else:
                        target_x = other["x"] + other["width"] - cx - width // 2
                    process.stdin.write(f"reposition {target_x} 40\n")
                    process.stdin.flush()
                    x, y, width, height = wait_for(
                        lambda: (
                            popup_geometry(path)[-1]
                            if len(popup_geometry(path)) > count else None
                        ), f"{owner}: popup reposition",
                    )
                    assert x == target_x, (direction, x, target_x)
                    box = (cx+x, cy+y, width, height)
                    assert box[0] < other["x"] + other["width"]
                    assert box[0] + width > other["x"]
                    verify_pixels(f"{direction}-crossing", box)

                    # Creation across the boundary must work without first
                    # mapping the popup entirely inside its parent.
                    count = len(popup_geometry(path))
                    process.stdin.write(f"reopen {target_x} 40\n")
                    process.stdin.flush()
                    x, y, width, height = wait_for(
                        lambda: (
                            popup_geometry(path)[-1]
                            if len(popup_geometry(path)) > count else None
                        ), f"{owner}: initial crossing configure",
                    )
                    assert x == target_x, (direction, x, target_x)
                    box = (cx+x, cy+y, width, height)
                    verify_pixels(f"{direction}-initial-crossing", box)

                    # Enter the popup through the neighboring client area.
                    px = (max(box[0], other["x"]) +
                          min(box[0]+width, other["x"]+other["width"])) // 2
                    py = box[1] + height // 2
                    ipc.move_cursor(cx + 20, cy + 20)
                    offset = len(path.read_text())
                    ipc.move_cursor(px, py)
                    try:
                        wait_for(
                            lambda: "enter popup " in path.read_text()[offset:],
                            f"{direction}: popup pointer entry missing",
                            timeout=3,
                        )
                        offset = len(path.read_text())
                        ipc.click_at(px, py)
                        wait_for(
                            lambda: "button 272 1" in path.read_text()[offset:],
                            f"{direction}: popup button missing",
                            timeout=3,
                        )
                        print("PASS:", direction, "popup input", flush=True)
                    except AssertionError as error:
                        failures.append(str(error))
                        print("FAIL:", error, flush=True)

                check(left, right, "right")
                check(right, left, "left")
                assert not failures, "\n".join(failures)
        finally:
            for process, _ in clients.values():
                stop_process(process)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run()
