"""Compare nested compositors under a private, fixed-size headless parent."""
import argparse
from contextlib import ExitStack
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from PIL import Image, ImageChops
import readback

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from desktop_zoom import wait_for
from frame_latency import build_probe, percentile, probe_latencies
from ipc_client import IPCClient, stop_process
from motion_perf import cpu_seconds

WINDOW = (640, 400)  # frame_probe_client.c


def run(args, probe, hook, binary, size, rate, root, stack):
    config = root / "config.toml"
    config.write_text('[compositor]\nxwayland = false\nother_app_chrome = "never"\n[animations]\nenabled = false\n')

    def start(command, name, folder, **env):
        log = stack.enter_context((root / name).open("w"))
        process = subprocess.Popen(command, stdin=subprocess.PIPE if name == "paced" else subprocess.DEVNULL,
                                   stdout=log, stderr=log, env=dict(
            PATH=os.environ["PATH"], HOME=folder, XDG_CONFIG_HOME=folder, XDG_DATA_DIRS=folder,
            XDG_RUNTIME_DIR=folder, DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-bus",
            REDIWM_CONFIG=config, REDIWM_SCALE="1", REDIWM_IPC_AUTOMATION="1", REDIWM_TEST_NO_AUDIO="1",
            WLR_RENDERER="gles2", **env))
        stack.callback(stop_process, process)
        return process

    parent = start([args.normal], "parent", root, WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="0",
                   LD_PRELOAD=hook, REDIWM_TEST_DRAG_SIZE=size)
    ipc = stack.enter_context(IPCClient(root))
    display = next(path for path in root.glob("wayland-*") if path.is_socket())
    if binary == args.normal:
        inner = root / "inner"
        inner.mkdir(mode=0o700)
        child = start([binary], "child", inner, WLR_BACKENDS="wayland", WAYLAND_DISPLAY=display)
        socket = wait_for(lambda: next((p for p in inner.glob("wayland-*") if p.is_socket()), None),
                          "Nested wlroots socket missing")
    else:
        inner = root
        socket = root / "native-inner"
        extra = {"LD_PRELOAD": readback.build(root)} if args.require_direct else {}
        if args.vk_driver:
            extra["VK_DRIVER_FILES"] = args.vk_driver.resolve(strict=True)
        child = start([binary, display.name, socket.name], "child", inner, **extra)
    window, = wait_for(ipc.get_windows, "Expected one nested desktop")
    key = window["id"]
    ipc.fullscreen(key)
    ipc.wait_for("window_geometry_settled", window_id=key)
    width, height = map(int, size.split("x"))

    def fullscreen():
        box = ipc.get_window_debug(key)["client_box"]
        return (box["width"], box["height"]) == (width, height)

    wait_for(fullscreen, f"Expected {size} nested desktop on {ipc.get_outputs()}")
    time.sleep(2)
    idle = cpu_seconds(child)
    time.sleep(args.idle)
    idle_cpu = (cpu_seconds(child) - idle) * 100 / args.idle
    report = root / "presentation"
    client = start([probe, "drag", str(args.seconds + args.warmup + 60), report], "client", inner,
                   WAYLAND_DISPLAY=socket.name)

    # This raw xdg surface is the geometry under test. Find its full bounds
    # again after moving, independently of either compositor's placement.
    def bounds():
        path = root / "frame.png"
        path.unlink(missing_ok=True)
        ipc.screenshot(str(path))
        with Image.open(path) as image:
            green = ImageChops.subtract(image.getchannel("G"), image.getchannel("R"))
            rect = green.point(lambda value: 255 if value > 235 else 0).getbbox()
        if rect and (rect[2] - rect[0], rect[3] - rect[1]) == WINDOW:
            return rect

    def grab():
        left, top, right, bottom = wait_for(bounds, "Missing or ambiguous green probe")
        for offset in range(5, -1, -1):
            ipc.move_cursor((left + right) // 2 + offset, (top + bottom) // 2)
            time.sleep(.06)
        ipc.pointer_button(0x110, True)
        time.sleep(.1)

    def move(index):
        angle = index / rate * math.pi
        x = width // 2 + round(width / 8 * math.cos(angle))
        y = height // 2 + round(height / 12 * math.sin(angle))
        ipc.move_cursor(x, y)
        return (x - WINDOW[0] // 2, y - WINDOW[1] // 2, x + WINDOW[0] // 2, y + WINDOW[1] // 2)

    grab()
    warmup = move(max(1, rate // 4))
    wait_for(lambda: bounds() == warmup, "Probe did not follow the initial move")
    initial = move(0)
    wait_for(lambda: bounds() == initial, "Move request ignored")
    # Keep first-use shader compilation visible when comparing a cold
    # workload with steady-state motion in the same desktop process.
    warmup_cpu = None
    if args.warmup:
        warm_start = time.monotonic()
        warm_cpu = cpu_seconds(child)
        for index in range(1, rate * args.warmup + 1):
            time.sleep(max(0, warm_start + index / rate - time.monotonic()))
            move(index)
        warmup_cpu = round((cpu_seconds(child) - warm_cpu) * 100 / (time.monotonic() - warm_start), 2)
    ipc.action("reset_performance_stats")
    trace = root / "child"
    offset = trace.stat().st_size
    before, outer = cpu_seconds(child), cpu_seconds(parent)
    start_time = time.monotonic()
    for index in range(1, rate * args.seconds + 1):
        time.sleep(max(0, start_time + index / rate - time.monotonic()))
        expected = move(index + rate // 4)
    # Allow the last motion to reach the parent before measuring CPU.
    time.sleep(.08)
    elapsed = time.monotonic() - start_time
    cpu = (cpu_seconds(child) - before) * 100 / elapsed
    parent_cpu = (cpu_seconds(parent) - outer) * 100 / elapsed
    if args.require_direct and binary != args.normal:
        log = trace.read_bytes()
        assert b"native nested DMA-BUF output" in log[:offset], "No direct GPU frame before drag"
        assert b"readback " in log[:offset], "Readback probe missed startup"
        assert b"readback " not in log[offset:], "GPU readback during drag"
    stats = ipc.get_perf()
    assert not stats["output_failed_commits"] and stats["output_commits"] > 1, stats
    assert client.poll() is None and bounds() == expected, "Drag lost its final position"
    ipc.pointer_button(0x110, False)
    result = dict(binary=str(binary), output=size, rate_hz=rate, elapsed=round(elapsed, 3),
                  idle_cpu=round(idle_cpu, 2), cpu=round(cpu, 2), parent_cpu=round(parent_cpu, 2),
                  warmup_seconds=args.warmup, warmup_cpu=warmup_cpu,
                  parent_commits=stats["output_commits"])
    if args.presentation:
        stop_process(client)
        wait_for(lambda: bounds() is None, "Static probe still visible")
        # Full-resolution screenshots used to locate the probe can take
        # longer than the drag itself. End sampling explicitly after release.
        animated = start([probe, "paced-drag", str(args.seconds + 60), report], "paced", inner,
                         WAYLAND_DISPLAY=socket.name)
        grab()
        move(0)
        wait_for(lambda: bounds() == initial, "Paced move request ignored")
        begin = time.monotonic_ns()
        for index in range(1, rate * args.seconds + 1):
            time.sleep(max(0, index / rate - (time.monotonic_ns() - begin) / 1e9))
            move(index + rate // 4)
        end = time.monotonic_ns()
        ipc.pointer_button(0x110, False)
        animated.stdin.close()
        assert animated.wait(timeout=6) == 0
        # Both compositors share the private parent's monotonic clock.
        records = [line for line in report.read_text().splitlines() if begin <= int(line.split()[0]) < end]
        assert len(records) >= args.seconds * 2, "Frame callbacks stalled during the drag"
        report.write_text("\n".join(records))
        latencies = probe_latencies(report)
        assert latencies, "No presentation feedback"
        result.update(paced_p95_ms=round(percentile(latencies, 95), 2), paced_commits=len(records),
                      paced_discarded=sum(line.split()[1] == "0" for line in records))
    log = (root / "child").read_text()
    assert "using Pixman" not in log, "Unexpected renderer fallback"
    result["renderer"] = next((line for line in log.splitlines() if line.startswith(
        ("native GLES renderer:", "native Vulkan renderer:"))), "wlroots GLES" if binary == args.normal else "Pixman")
    result["dma_buf_output"] = "native nested DMA-BUF output" in log if binary != args.normal else None
    print(json.dumps(result), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--normal", type=Path, default=Path("zig-out/bin/rediwm"))
    parser.add_argument("--native", type=Path, nargs="+", required=True)
    parser.add_argument("--sizes", nargs="+", default=["1920x1080", "3840x2160"],
                        choices=["1280x720", "1920x1080", "3840x2160"])
    parser.add_argument("--rates", type=int, nargs="+", default=[60, 120, 240, 1000])
    parser.add_argument("--seconds", type=int, default=5)
    parser.add_argument("--idle", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=0, help="Report this many initial drag seconds separately")
    parser.add_argument("--presentation", action="store_true")
    parser.add_argument("--vk-driver", type=Path, help="Vulkan ICD manifest for the private desktop")
    parser.add_argument("--require-direct", action="store_true",
                        help="Require native DMA-BUF output and no readback during the drag")
    args = parser.parse_args()
    if args.warmup < 0:
        parser.error("Warmup cannot be negative")
    if min(args.seconds, args.idle, *args.rates) <= 0:
        parser.error("Durations and motion rates must be positive")
    with tempfile.TemporaryDirectory() as directory:
        temp = Path(directory)
        probe = build_probe(temp)
        hook = temp / "output.so"
        flags = subprocess.check_output(["pkg-config", "--cflags", "wlroots-0.20"], text=True).split()
        subprocess.run(["cc", "-shared", "-fPIC", *flags, Path(__file__).with_name("drag_output.c"),
                        "-ldl", "-o", hook], check=True)
        for size in args.sizes:
            for rate in args.rates:
                for binary in [args.normal, *args.native]:
                    with tempfile.TemporaryDirectory() as runtime, ExitStack() as stack:
                        try:
                            run(args, probe, hook, binary, size, rate, Path(runtime), stack)
                        except Exception:
                            for name in ("parent", "child", "client"):
                                path = Path(runtime) / name
                                if path.exists():
                                    print(path.read_text()[-1000:], file=sys.stderr)
                            raise


if __name__ == "__main__":
    main()
