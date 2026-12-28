#!/usr/bin/env python3
"""Stress a Vulkan WSI client, taskbar glass and a live output capture together."""

from wayland_test_socket import find_wayland_display_name, wayland_display_name
import argparse
import os
import re
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile

from capture import rgba, wait_for_capture_sessions
from capture_fixture import build_client
from desktop_zoom import wait_for
from ipc_client import IPCClient, isolated_env, spawn_compositor, stop_process
from presentation_time import build_client as build_egl
from vulkan_drm import read_presentation

SYNC_SUBMISSIONS_PER_RESIZE = 12
MARKER_ORIGIN = 40
MARKER_SHIFT = 20
KEY_F12 = 88
CONFIG = """[compositor]
desktop_mode = "classic"
xwayland = false

[animations]
enabled = false

[keybinds]
"F12" = "quit"
"""


class Recorder:
    def __init__(self, process, log_path):
        self.process = process
        self.log_path = log_path
        self.consumed = 0
        self.format = None

    def send(self, command):
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()

    def receive(self, prefix):
        def find():
            assert self.process.poll() is None, "capture client exited"
            lines = self.log_path.read_text()[self.consumed:].splitlines(keepends=True)
            for line in lines:
                if not line.endswith("\n"):
                    break
                self.consumed += len(line)
                if line.startswith(prefix):
                    return line.split()
                assert not line.startswith(("failed ", "stopped")), line
            return None

        return wait_for(find, f"capture client did not reply with {prefix!r}")

    def ready(self, output):
        _, width, height, pixel_format = self.receive("ready ")
        self.format = int(pixel_format)
        assert (int(width), int(height)) == (output["buffer_width"], output["buffer_height"])

    def pixel(self, x, y):
        self.send(f"sample {x} {y}")
        _, actual_x, actual_y, *pixel = self.receive("pixel ")
        assert (int(actual_x), int(actual_y)) == (x, y)
        return rgba(self.format, *map(int, pixel))[:3]

    def region(self, box):
        self.send("region " + " ".join(map(str, box)))
        _, fingerprint, different = self.receive("region ")
        assert int(different) >= 100, f"blank or flat Vulkan client in captured region {box}"
        return fingerprint


def client_region(ipc, window_id, output):
    box = ipc.get_window_debug(window_id)["client_box"]
    # The lower portion intersects the taskbar. Sample the upper-middle of the
    # client, clear of both the glass and window decoration.
    x = round((box["x"] - output["x"] + box["width"] * .25) * output["scale"])
    y = round((box["y"] - output["y"] + box["height"] * .12) * output["scale"])
    return x, y, round(box["width"] * .5 * output["scale"]), round(box["height"] * .33 * output["scale"])


def exercise_cube(ipc, recorder, output, env, tmp, cycle, marker_id):
    cube_log = tmp / f"cube-{cycle}.log"
    with cube_log.open("w") as log:
        cube = subprocess.Popen(
            ["vkcube", "--wsi", "wayland"], env=dict(env, WAYLAND_DEBUG="1"),
            stdout=log, stderr=log,
        )
    try:
        def cube_window():
            assert cube.poll() is None, "vkcube exited before the stress case completed"
            return next((w for w in ipc.get_windows() if w["app_id"] != "rediwm.capture-fixture"), None)

        def sync_submissions():
            trace = cube_log.read_text(errors="replace")
            return min(trace.count(".set_acquire_point("), trace.count(".set_release_point("))

        window = wait_for(cube_window, "vkcube did not map")
        window_id = window["id"]
        for width, height in ((320, 260), (504, 356), (368, 288)):
            ipc.action("set_window_size", {"id": window_id, "width": width, "height": height})

            def configured():
                assert cube.poll() is None, "vkcube exited while resizing"
                box = ipc.get_window_debug(window_id)["client_box"]
                return box if (box["width"], box["height"]) == (width, height) else None

            wait_for(configured, f"vkcube did not configure to {width}×{height}")
            ipc.action("move_window_to", {
                "id": window_id,
                "x": output["x"] + output["logical_width"] // 3,
                "y": output["y"] + output["logical_height"] - output["bottom_exclusion"] - height // 2,
            })
            ipc.wait_for("window_geometry_settled", window_id=window_id)
            # Outrun the WSI swapchain so a missed release cannot pass on
            # the initial pool of images, including after a resize.
            before = sync_submissions()
            wait_for(lambda: sync_submissions() >= before + SYNC_SUBMISSIONS_PER_RESIZE,
                     "vkcube stalled while reusing explicit-sync buffers")
            region = client_region(ipc, window_id, output)
            fingerprints = set()
            for _ in range(3):
                recorder.send("next_frame")
                recorder.ready(output)
                fingerprints.add(recorder.region(region))
            assert len(fingerprints) > 1, "recording stopped showing new Vulkan client frames"

        # Queue the recorder's next request, then disconnect the actively
        # presenting producer. Keep the capture session open across teardown.
        recorder.send("next_frame")
        recorder.receive("requested frame")
        cube.terminate()
        cube.wait(timeout=5)
        wait_for(lambda: all(w["id"] != window_id for w in ipc.get_windows()), "vkcube window did not disappear")
        recorder.ready(output)
        # The pending capture may have consumed the removal damage. A new
        # request can legitimately wait forever on an idle desktop. Move the
        # still-mapped red marker, keeping the sampled point inside its bounds.
        x = MARKER_ORIGIN + (MARKER_SHIFT if cycle % 2 == 0 else 0)
        ipc.action("move_window_to", {"id": marker_id, "x": x, "y": MARKER_ORIGIN})
        ipc.wait_for("window_geometry_settled", window_id=marker_id)
        recorder.send("next_frame")
        recorder.ready(output)
        wait_for_capture_sessions(ipc, 1, "recording did not survive the Vulkan client disconnect")
    except Exception:
        print(cube_log.read_text(errors="replace")[-4000:])
        raise
    finally:
        if cube.poll() is None:
            stop_process(cube)


def check_reused_pixels(ipc, recorder, output, env, tmp):
    # A changing fingerprint alone cannot detect a stale swapchain slot.
    # Match both halves of each presented EGL frame through the live share.
    directory = tmp / "egl"
    directory.mkdir()
    build_egl(directory, scanout=True)
    log, trace = directory / "feedback", directory / "wayland"
    with log.open("w") as feedback, trace.open("w") as protocol:
        probe = subprocess.Popen([str(directory / "client"), "2"], env=dict(env, WAYLAND_DEBUG="1"),
                                 stdin=subprocess.PIPE, stdout=feedback, stderr=protocol, text=True)
    try:
        wait_for(lambda: "ready" in log.read_text(), "EGL probe did not present")
        window = wait_for(lambda: next((w for w in ipc.get_windows()
                                       if w["app_id"] == "rediwm.presentation-fixture"), None), "no EGL window")
        ipc.action("move_window_to", {"id": window["id"], "x": 320, "y": 100})
        ipc.wait_for("window_geometry_settled", window_id=window["id"])
        box = ipc.get_window_debug(window["id"])["client_box"]
        scale = output["scale"]
        for frame in range(1, 25):
            left, right = frame & 7, (frame >> 3) & 7
            read_presentation(probe, log, f"pattern {left} {right}")
            recorder.send("next_frame")
            recorder.ready(output)
            for fraction, color in ((.25, left), (.75, right)):
                x = round((box["x"] - output["x"] + fraction * box["width"]) * scale)
                y = round((box["y"] - output["y"] + .5 * box["height"]) * scale)
                expected = tuple(255 if color & bit else 0 for bit in (1, 2, 4))
                pixel = recorder.pixel(x, y)
                assert pixel == expected, (frame, fraction, pixel, expected)
        messages = trace.read_text(errors="replace")
        assert "zwp_linux_buffer_params_v1" in messages, "probe did not allocate DMA-BUFs"
        slots = re.findall(r"\.attach\(wl_buffer[#@](\d+)", messages)
        assert len(slots) >= 24 and len(set(slots)) < len(slots), slots
        print(f"PASS: 24 distinct presented patterns captured from {len(set(slots))} EGL buffer IDs", flush=True)
    finally:
        stop_process(probe)
        probe.stdin.close()
    wait_for(lambda: all(w["id"] != window["id"] for w in ipc.get_windows()), "EGL probe did not close")


def check_window_sources(recorder, ipc, pid, fail_acquire):
    from memory_retention import drm_memory

    recorder.send("window_capture")
    assert recorder.receive("ready ")[1:3] == ["200", "150"]
    fail_acquire.touch()
    recorder.send("next_frame")
    recorder.receive("failed ")
    assert not fail_acquire.exists()
    recorder.send("next_frame")
    assert recorder.receive("ready ")[1:3] == ["200", "150"]
    recorder.send("end_window_capture")
    recorder.receive("ended window capture")
    wait_for_capture_sessions(ipc, 0, "retried session stayed active")

    proc = Path(f"/proc/{pid}")
    allocations, descriptors = [], []
    for _ in range(4):
        recorder.send("cycle_window_sources")
        recorder.receive("cycled window sources")
        wait_for_capture_sessions(ipc, 0, "closed window capture session still active")
        if (proc / "fdinfo").is_dir():
            clients = drm_memory(proc) or {}
            allocations.append(sum(value for counters in clients.values() for key, value in counters.items()
                                   if key.startswith("drm-total-")))
            descriptors.append(len(list((proc / "fd").iterdir())))
    if allocations and all(allocations):
        print(f"Window capture allocation after each batch (KiB): {allocations}", flush=True)
        # Compare after the first two warm-up batches of native GPU allocations.
        assert allocations[-1] - allocations[1] < 8 * 1024, allocations
    if descriptors:
        assert descriptors[-1] <= descriptors[1] + 4, descriptors
    print("PASS: 96 window capture cycles with the target still mapped", flush=True)


def build_hook(tmp, name):
    hook = tmp / f"{name}.so"
    flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "wlroots-0.20"], text=True))
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", *flags,
                    str(Path(__file__).with_name(f"{name}_hook.c")), "-o", str(hook), "-ldl"], check=True)
    return hook


def check_spanning_release(tmp, renderer):
    isolated = isolated_env(tmp)
    hook = build_hook(tmp, "output_release")
    compositor, log = spawn_compositor(
        tmp, outputs="2", renderer=renderer, scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
        config_content=CONFIG, env_extra={**isolated, "LD_PRELOAD": str(hook)},
    )
    cube = None
    try:
        with IPCClient(tmp) as ipc:
            ipc.require_renderer(renderer)
            ipc.wait_for("wallpaper_presented", timeout_ms=10000)
            display = wayland_display_name(tmp)
            env = dict(os.environ, **isolated, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display, DISPLAY="")
            cube = subprocess.Popen(["vkcube", "--wsi", "wayland"], env=env, stdout=subprocess.DEVNULL)
            window = wait_for(lambda: next(iter(ipc.get_windows()), None), "vkcube did not map")
            seam = max(output["x"] for output in ipc.get_outputs())
            ipc.action("move_window_to", {"id": window["id"], "x": seam - window["width"] // 2, "y": 60})
            ipc.wait_for("window_geometry_settled", window_id=window["id"])
            assert len(ipc.get_window_debug(window["id"])["outputs"]) == 2

            def released():
                assert compositor.poll() is None and cube.poll() is None
                return "client release waited for both outputs" in Path(log.name).read_text(errors="replace")

            wait_for(released, "no client release after two distinct outputs read the same buffer")
            print("PASS: spanning Vulkan client waits for both outputs before buffer reuse", flush=True)
    except Exception:
        print(Path(log.name).read_text(errors="replace")[-3000:])
        raise
    finally:
        if cube and cube.poll() is None:
            stop_process(cube)
        if compositor.poll() is None:
            stop_process(compositor)
        log.close()


def run(tmp, cycles, renderer):
    build_client(tmp)
    hook = build_hook(tmp, "capture_swapchain")
    fail_acquire = tmp / "fail-acquire"
    isolated = isolated_env(tmp)
    compositor, log = spawn_compositor(
        tmp, renderer=renderer, scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
        config_content=CONFIG, env_extra={**isolated, "LD_PRELOAD": str(hook), "REDIWM_TEST_WINDOW_ACQUIRE": str(fail_acquire)},
    )
    recorder = None
    capture_log = tmp / "capture.log"
    try:
        display = wait_for(lambda: find_wayland_display_name(tmp),
                           "headless Wayland socket unavailable")
        env = dict(os.environ, **isolated, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display, DISPLAY="")
        with capture_log.open("w") as output_log:
            capture = subprocess.Popen(
                [str(tmp / "client")], env=env, stdin=subprocess.PIPE, text=True,
                stdout=output_log, stderr=output_log,
            )
        recorder = Recorder(capture, capture_log)
        with IPCClient(tmp) as ipc:
            ipc.require_renderer(renderer)
            output, = ipc.get_outputs()
            marker = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "rediwm.capture-fixture"), None),
                              "capture marker did not map")
            marker_id = marker["id"]
            ipc.action("move_window_to", {"id": marker_id, "x": MARKER_ORIGIN, "y": MARKER_ORIGIN})
            ipc.wait_for("window_geometry_settled", window_id=marker_id)
            box = ipc.get_window_debug(marker_id)["client_box"]
            marker_point = tuple(round((box[axis] - output[axis] + 40) * output["scale"]) for axis in ("x", "y"))
            check_window_sources(recorder, ipc, compositor.pid, fail_acquire)
            recorder.send("capture")
            recorder.ready(output)
            wait_for_capture_sessions(ipc, 1, "output recording did not start")
            assert recorder.pixel(*marker_point) == (255, 0, 0), "incorrect baseline marker pixel"
            baseline = ipc.get_perf()
            for cycle in range(cycles):
                exercise_cube(ipc, recorder, output, env, tmp, cycle, marker_id)
                assert recorder.pixel(*marker_point) == (255, 0, 0), "marker corrupted after Vulkan client teardown"
            check_reused_pixels(ipc, recorder, output, env, tmp)
            after = ipc.get_perf()
            assert after["glass_reblurs"] > baseline["glass_reblurs"], "taskbar glass never sampled the updating scene"
            assert after["output_failed_commits"] == baseline["output_failed_commits"], (baseline, after)
            assert after["output_commits"] > baseline["output_commits"], (baseline, after)
            recorder.send("quit")
            assert capture.wait(timeout=5) == 0
            wait_for_capture_sessions(ipc, 0, "capture session leaked after recorder exit")
            try:
                ipc.action("key", {"keycode": KEY_F12, "pressed": True})
            except EOFError:
                pass  # Quit can close IPC before flushing the reply.
        assert compositor.wait(timeout=10) == 0, "compositor failed to shut down after Vulkan teardown"
        print(f"PASS: {cycles} Vulkan clients resized and disconnected during live recording")
    except Exception:
        print(Path(log.name).read_text(errors="replace")[-5000:])
        if capture_log.exists():
            print(capture_log.read_text(errors="replace")[-3000:])
        raise
    finally:
        if recorder:
            if recorder.process.poll() is None:
                stop_process(recorder.process)
            recorder.process.stdin.close()
        if compositor.poll() is None:
            stop_process(compositor)
        log.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--renderer", choices=("vulkan", "owned-vulkan", "owned-gles2", "gles2"), default="vulkan")
    parser.add_argument("--cycles", type=int, default=4)
    args = parser.parse_args()
    if args.cycles < 1:
        parser.error("--cycles must be positive")
    if not shutil.which("vkcube") or not any(Path("/dev/dri").glob("renderD*")):
        raise SystemExit("vulkan_lifetime.py needs vkcube and a Vulkan-capable render node")
    with tempfile.TemporaryDirectory(prefix="rediwm-vulkan-lifetime-") as directory:
        run(Path(directory), args.cycles, args.renderer)
    with tempfile.TemporaryDirectory(prefix="rediwm-vulkan-release-") as directory:
        check_spanning_release(Path(directory), args.renderer)


if __name__ == "__main__":
    main()
