#!/usr/bin/env python3
"""Split displays (docs/plans/virtual-monitors.md), headless.

One 1280x720 output split 50:50 shows two 640x720 monitors. Checks the output
list (IPC and what a client sees: the monitors, never the panel), a taskbar on
each, fullscreen filling exactly one monitor, captures that contain only their
own monitor's pixels, and merging and changing the split at runtime.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from PIL import Image

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
import wlr_protocols
import xdg_output
import output_scale

GREEN = 0xFF00C000
MAGENTA = 0xFFC000C0
SPLIT = '[compositor]\nxwayland = false\n[[outputs]]\nname = "HEADLESS-1"\nsplit = "50:50"\n'
WHOLE = '[compositor]\nxwayland = false\n[[outputs]]\nname = "HEADLESS-1"\n'
CUSTOM = SPLIT + """
[[screens]]
output = "HEADLESS-1"
index = 2
rect = "50% 25% 50% 75%"

[[screens]]
output = "HEADLESS-1"
index = 1
rect = "0% 12.5% 50% 75%"
"""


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
        (tmp / "wlrp").mkdir()
        wlr_protocols.compile_fixture(tmp / "wlrp")  # its screencopy client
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

                # Output management lists the physical display, not its monitors.
                if shutil.which("wlr-randr"):
                    listed = subprocess.run(["wlr-randr", "--json"], env=env, capture_output=True, text=True, timeout=10)
                    assert listed.returncode == 0, listed.stderr
                    heads = json.loads(listed.stdout)
                    assert [h["name"] for h in heads] == ["HEADLESS-1"], heads
                    assert (heads[0]["position"]["x"], heads[0]["position"]["y"]) == (0, 0), heads[0]
                    print("PASS: wlr-output-management lists the display, not its monitors")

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

                # The same through the protocols: grim (ext-image-copy-capture
                # output sources) per monitor and over the whole desktop, and
                # wlr-screencopy of one monitor.
                if shutil.which("grim"):
                    def grim(*args):
                        path = tmp / "grim.png"
                        path.unlink(missing_ok=True)
                        done = subprocess.run(["grim", *args, str(path)], env=env, capture_output=True, text=True, timeout=20)
                        assert done.returncode == 0, ("grim", args, done.stdout, done.stderr)
                        return Image.open(path).convert("RGB")

                    for name, own, other in (("HEADLESS-1.1", MAGENTA, GREEN), ("HEADLESS-1.2", GREEN, MAGENTA)):
                        image = grim("-o", name)
                        assert image.size == (640, 720), image.size
                        counts = image.getcolors(640 * 720)
                        assert not any(near(rgb, other) for _, rgb in counts), (name, counts[:4])
                        above = image.crop((0, 0, 640, 720 - bars[name]))
                        assert all(near(rgb, own) for _, rgb in above.getcolors(640 * 720)), name
                    whole = grim()
                    assert whole.size == (1280, 720), whole.size
                    assert near(whole.getpixel((320, 100)), MAGENTA) and near(whole.getpixel((960, 100)), GREEN)
                    print("PASS: grim captures each monitor alone, and the desktop whole")
                copy = subprocess.run([str(tmp / "wlrp" / "fixture"), "screencopy"], env=env, capture_output=True,
                                      text=True, timeout=20)
                ready = next((line for line in copy.stdout.splitlines() if line.startswith("ready")), None)
                assert ready and ready.split()[1:3] == ["640", "720"], copy.stdout + copy.stderr
                print("PASS: wlr-screencopy copies one monitor at its size")

                # Merging at runtime: one monitor again, windows kept.
                ipc.open_control_center()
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

                custom = [("HEADLESS-1.1", 0, 90, 640, 540), ("HEADLESS-1.2", 640, 180, 640, 540)]
                config_path.write_text(CUSTOM)
                ipc.reload_config()
                wait_for(lambda: boxes(ipc) == custom or None, "explicit rectangles")
                assert client_outputs(tmp, env) == custom
                assert {w["id"] for w in ipc.get_windows()} >= {left, right}
                path = tmp / "custom-right.png"
                ipc.screenshot(path=str(path), output="HEADLESS-1.2")
                with Image.open(path) as image:
                    assert image.size == (640, 540), image.size

                config_path.write_text(SPLIT)
                ipc.reload_config()
                wait_for(lambda: boxes(ipc) == halves or None, "percentage split restored")
                assert client_outputs(tmp, env) == halves
                print("PASS: explicit rectangles override the percentage split and can be removed at runtime")
        finally:
            for child in clients:
                stop_process(child)
            stop_process(compositor)
            log.close()


def run_mixed():
    with tempfile.TemporaryDirectory(prefix="rediwm-mixed-monitor-") as directory:
        tmp = Path(directory)
        xdg_output.build_client(tmp)
        (tmp / "client").rename(tmp / "xdg-client")
        output_scale.build_client(tmp)
        build_client(tmp)
        config = SPLIT + """x = 0
y = 0

[[screens]]
output = "HEADLESS-1"
index = 1
scale = 1

[[screens]]
output = "HEADLESS-1"
index = 2
scale = 1.25
"""
        compositor, log = spawn_compositor(tmp, scale="1.5", outputs="2", config_content=config,
                                           env_extra={"XDG_CACHE_HOME": str(tmp / "cache")})
        clients = []
        try:
            socket_path = wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC unavailable")
            display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
            with IPCClient(socket_path) as ipc:
                name_left, name_right = "HEADLESS-1.1", "HEADLESS-1.2"
                expected = [(name_left, 0, 0, 960, 1080), (name_right, 960, 0, 768, 864),
                            ("HEADLESS-2", 1728, 0, 1280, 720)]
                wait_for(lambda: len(ipc.get_outputs()) == 3, "mixed outputs missing")
                assert boxes(ipc) == expected, boxes(ipc)
                assert client_outputs(tmp, env) == expected
                try:
                    ipc.action("set_output_config", {"output": name_right, "transform": "90"})
                except IPCError as err:
                    assert str(err) == "RejectedMode", err
                else:
                    raise AssertionError("rotation would make the split too small")
                assert boxes(ipc) == expected

                def launch(binary, app_id, *args, **extra_env):
                    path = tmp / f"{app_id}.log"
                    with path.open("w") as log_file:
                        child = subprocess.Popen([str(tmp / binary), *args], env={**env, **extra_env},
                                                 stdin=subprocess.PIPE, stdout=log_file, stderr=log_file)
                    clients.append(child)
                    wid = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["app_id"] == app_id), None),
                                   f"{app_id} did not map")
                    return child, wid, path

                scale_client, wid, scale_log = launch("scale-client", "rediwm-scale-test")

                def density(ticks, width, height):
                    expected_draw = f"draw {ticks} {width} {height}"
                    return wait_for(lambda: [l for l in scale_log.read_text().splitlines() if l.startswith("draw ")][-1:]
                                   == [expected_draw], f"client did not draw at {ticks}/120")

                ipc.action("move_window_to", {"id": wid, "x": 50, "y": 50})
                density(120, 400, 260)
                ipc.action("move_window_to", {"id": wid, "x": 760, "y": 50})
                density(150, 500, 325)
                ipc.action("move_window_to", {"id": wid, "x": 1050, "y": 50})
                density(150, 500, 325)
                cfg_path = tmp / "rediwm-config.toml"
                cfg_path.write_text(config.replace("scale = 1.25", "scale = 1.4"))
                ipc.reload_config()
                density(168, 560, 364)
                assert boxes(ipc) == [(name_left, 0, 0, 961, 1080), (name_right, 961, 0, 685, 771),
                                      ("HEADLESS-2", 1646, 0, 1280, 720)]
                cfg_path.write_text(config)
                ipc.reload_config()
                density(150, 500, 325)
                assert boxes(ipc) == expected
                stop_process(scale_client)
                print("PASS: split monitors advertise independent scales and update a mapped client on move and reload")

                monitors = ((name_left, 30, "left", MAGENTA), (name_right, 1000, "right", GREEN))
                pointer_logs = []
                for name, x, app_id, colour in monitors:
                    live = tmp / f"{app_id}.live"
                    live.write_text(f"{colour:08x} 0 0\n")
                    child, wid, pointer_log = launch("client", app_id, "--app-id", app_id,
                                                    REDIWM_TEST_LIVE_FILE=str(live), REDIWM_TEST_NO_CHILD="1",
                                                    REDIWM_TEST_COMMANDS="1")
                    ipc.action("move_window_to", {"id": wid, "x": x, "y": 50})
                    child.stdin.write(b"fullscreen\n")
                    child.stdin.flush()
                    wait_for(lambda: ipc.get_window_debug(wid)["fullscreen"], f"{name} fullscreen")
                    ipc.wait_for("window_geometry_settled", window_id=wid)
                    pointer_logs.append(pointer_log)
                    path = tmp / f"{app_id}.png"
                    ipc.screenshot(path=str(path), output=name)
                    with Image.open(path) as image:
                        assert image.size == (960, 1080), image.size
                        rgb = image.convert("RGB")
                        for point in ((10, 20), (480, 950), (959, 500)):
                            assert near(rgb.getpixel(point), colour), (name, point, rgb.getpixel(point))
                print("PASS: both monitors paint their physical crops at their own scale")

                def check_enter(path, start, x, y):
                    def entered():
                        for line in path.read_text()[start:].splitlines():
                            if line.startswith("enter main "):
                                _, _, got_x, got_y = line.split()
                                return float(got_x), float(got_y)
                    actual = wait_for(entered, f"no pointer enter at {(x, y)}")
                    assert abs(actual[0] - x) < 1 and abs(actual[1] - y) < 1, (actual, (x, y))

                # Row 920 is below the right monitor's logical bottom. A
                # horizontal motion still crosses the physical seam there.
                ipc.move_cursor(940, 920, output=name_left)
                start = len(pointer_logs[1].read_text())
                ipc.move_cursor_relative(40, 0)
                check_enter(pointer_logs[1], start, 16, 736)
                start = len(pointer_logs[0].read_text())
                ipc.move_cursor_relative(-32, 0)
                check_enter(pointer_logs[0], start, 940, 920)
                print("PASS: relative pointer motion preserves the panel row in both directions")
        finally:
            for child in clients:
                if child.poll() is None:
                    stop_process(child)
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    run()
    run_mixed()
