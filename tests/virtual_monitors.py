#!/usr/bin/env python3
"""Split displays (docs/plans/virtual-monitors.md), headless.

One 1280x720 output split 50:50 shows two 640x720 monitors. Checks the output
list (IPC and what a client sees: the monitors, never the panel), a taskbar on
each, fullscreen filling exactly one monitor, captures that contain only their
own monitor's pixels, and merging and splitting again at runtime.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from PIL import Image

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
import xdg_output

GREEN = 0xFF00C000
MAGENTA = 0xFFC000C0
SPLIT = '[compositor]\nxwayland = false\n[[outputs]]\nname = "HEADLESS-1"\nsplit = "50:50"\n'
WHOLE = '[compositor]\nxwayland = false\n[[outputs]]\nname = "HEADLESS-1"\n'


def boxes(ipc):
    return sorted((o["name"], o["x"], o["y"], o["logical_width"], o["logical_height"]) for o in ipc.get_outputs())


def client_outputs(tmp, env):
    result = subprocess.run([str(tmp / "xdg-client"), "3", "4"], env=env, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stdout + result.stderr
    return sorted((o["name"], o["x"], o["y"], o["width"], o["height"]) for o in map(json.loads, result.stdout.splitlines()))


def near(rgb, argb, slack=8):
    want = ((argb >> 16) & 255, (argb >> 8) & 255, argb & 255)
    return all(abs(a - b) <= slack for a, b in zip(rgb, want))


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-virtual-monitors-") as directory:
        tmp = Path(directory)
        xdg_output.build_client(tmp)
        (tmp / "client").rename(tmp / "xdg-client")  # xdg_output's client
        build_client(tmp)
        config_path = tmp / "rediwm-config.toml"
        compositor, log = spawn_compositor(tmp, outputs="1", config_content=SPLIT,
                                           env_extra={"XDG_CACHE_HOME": str(tmp / "cache")})
        clients = []
        try:
            socket_path = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable")
            display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
            with IPCClient(socket_path) as ipc:
                halves = [("HEADLESS-1.1", 0, 0, 640, 720), ("HEADLESS-1.2", 640, 0, 640, 720)]
                wait_for(lambda: boxes(ipc) == halves or None, "two monitors")
                # Apps see the monitors, not the panel.
                assert client_outputs(tmp, env) == halves, client_outputs(tmp, env)
                # Each monitor has its own taskbar.
                for o in ipc.get_outputs():
                    assert o["bottom_exclusion"] > 0, o
                print("PASS: a split display shows two monitors, to IPC and to clients, each with a taskbar")

                def launch(name, colour):
                    live = tmp / (name + ".live")
                    live.write_text(f"{colour:08x} 0 0\n")
                    child = subprocess.Popen([str(tmp / "client"), "--app-id", name],
                                             env={**env, "REDIWM_TEST_LIVE_FILE": str(live), "REDIWM_TEST_NO_CHILD": "1",
                                                  "REDIWM_TEST_COMMANDS": "1"},
                                             stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    clients.append(child)
                    wid = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["app_id"] == name), None), "map " + name)
                    return wid, child

                def fullscreen(wid, child):
                    child.stdin.write(b"fullscreen\n")
                    child.stdin.flush()
                    wait_for(lambda: ipc.get_window_debug(wid)["fullscreen"] or None, "fullscreen")

                def frame(wid):
                    box = ipc.get_window_debug(wid)["chrome_box"]
                    return tuple(round(box[k]) for k in ("x", "y", "width", "height"))

                right, right_child = launch("right", GREEN)
                ipc.action("move_window_to", {"id": right, "x": 700, "y": 100})
                fullscreen(right, right_child)
                wait_for(lambda: frame(right) == (640, 0, 640, 720) or None, "fullscreen fills the right monitor")
                left, left_child = launch("left", MAGENTA)
                ipc.action("move_window_to", {"id": left, "x": 60, "y": 100})
                fullscreen(left, left_child)
                wait_for(lambda: frame(left) == (0, 0, 640, 720) or None, "fullscreen fills the left monitor")
                print("PASS: fullscreen fills exactly one monitor")

                # A capture of a monitor holds its own pixels only, at its size: its
                # window above the taskbar (which an unfocused fullscreen window
                # leaves showing), and nothing of its neighbour anywhere.
                bars = {o["name"]: o["bottom_exclusion"] for o in ipc.get_outputs()}
                for name, own, other in (("HEADLESS-1.1", MAGENTA, GREEN), ("HEADLESS-1.2", GREEN, MAGENTA)):
                    last = []

                    def captured():
                        path = tmp / f"{name}.png"
                        path.unlink(missing_ok=True)
                        ipc.screenshot(path=str(path), output=name)
                        image = Image.open(path).convert("RGB")
                        above = image.crop((0, 0, image.width, image.height - bars[name]))
                        counts = image.getcolors(image.width * image.height)
                        last[:] = [image.size, sorted(counts, reverse=True)[:4]]
                        if all(near(rgb, own) for _, rgb in above.getcolors(above.width * above.height)):
                            return image.size, counts
                        return None
                    try:
                        size, counts = wait_for(captured, f"{name} shows its own window")
                    except AssertionError:
                        raise AssertionError(f"{name}: {last}")
                    assert size == (640, 720), size
                    assert not any(near(rgb, other) for _, rgb in counts), (name, counts[:4])
                    sample = ipc.sample_pixels(320, 360, output=name)["pixels"][0]
                    assert near(((sample >> 16) & 255, (sample >> 8) & 255, sample & 255), own), hex(sample)
                print("PASS: each monitor's capture holds only its own pixels")

                # Merging at runtime: one monitor again, windows kept.
                config_path.write_text(WHOLE)
                ipc.reload_config()
                wait_for(lambda: boxes(ipc) == [("HEADLESS-1", 0, 0, 1280, 720)] or None, "merged")
                assert client_outputs(tmp, env) == [("HEADLESS-1", 0, 0, 1280, 720)]
                assert {w["id"] for w in ipc.get_windows()} >= {left, right}
                # And splitting again.
                config_path.write_text(SPLIT)
                ipc.reload_config()
                wait_for(lambda: boxes(ipc) == halves or None, "split again")
                assert client_outputs(tmp, env) == halves
                assert {w["id"] for w in ipc.get_windows()} >= {left, right}
                print("PASS: merging and splitting again at runtime")
        finally:
            for child in clients:
                stop_process(child)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run()
