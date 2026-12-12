#!/usr/bin/env python3
"""Check DMA-BUF scanout, capture, display blank/wake and optional DRM reconnect."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

from desktop_zoom import wait_for
from idle import advance_idle_time, get_idle_state
from ipc_client import IPCClient, spawn_compositor, stop_process
from presentation_time import build_client, parse_presented

IDLE_SECONDS = 600
# wp_presentation_feedback.kind flags from the stable presentation-time protocol.
VSYNC = 0x1
HW_CLOCK = 0x2
ZERO_COPY = 0x8
HARDWARE_VSYNC = VSYNC | HW_CLOCK
CONFIG = f"""[compositor]
desktop_mode = "classic"
xwayland = false

[animations]
enabled = false

[idle]
enabled = true
blank_after_seconds = {IDLE_SECONDS}
suspend_after_seconds = 0

[keybinds]
"F12" = "quit"
"""


def output_named(ipc, name):
    return next((output for output in ipc.get_outputs() if output["name"] == name), None)


def place_probe(ipc, window_id, output):
    ipc.action("move_window_to", {
        "id": window_id, "x": output["x"] + 64, "y": output["y"] + 64,
    })
    ipc.move_cursor(output["logical_width"] // 2, output["logical_height"] // 2, output=output["name"])
    ipc.wait_for("window_geometry_settled", window_id=window_id)


def read_presentation(probe, probe_log, command="present"):
    before = len(probe_log.read_text())
    probe.stdin.write(command + "\n")
    probe.stdin.flush()

    def response():
        assert probe.poll() is None, "presentation probe exited"
        lines = probe_log.read_text()[before:].splitlines()
        return lines if "done" in lines else None

    lines = wait_for(response, "probe did not receive presentation feedback")
    assert len(lines) == 2 and lines[0].startswith("presented "), lines
    return parse_presented(lines[0])


def check_presentation(ipc, probe, probe_log, output_name, phase, hardware, renderer, *, scanout=False):
    first = read_presentation(probe, probe_log)
    second = read_presentation(probe, probe_log)
    assert all(item["output"] == output_name for item in (first, second)), (phase, first, second)
    assert (second["sec"], second["nsec"]) > (first["sec"], first["nsec"]), (phase, first, second)
    if hardware:
        for item in (first, second):
            assert item["flags"] & HARDWARE_VSYNC == HARDWARE_VSYNC, (phase, item)
        assert second["seq"] > first["seq"], (phase, first, second)
        # The first frame can still be switching modes. Check the settled one.
        assert bool(second["flags"] & ZERO_COPY) == scanout, (phase, "unexpected zero-copy flag", second)
    active = output_named(ipc, output_name)["direct_scanout"]
    assert active == scanout, (phase, f"direct scanout {active}, expected {scanout}")
    ipc.require_renderer(renderer)
    print(f"PASS: {phase} on {output_name}, sequence {first['seq']} → {second['seq']}, flags {second['flags']:#x}",
          flush=True)


def exercise(ipc, probe, probe_log, trace_log, output, args):
    name = output["name"]
    window = wait_for(
        lambda: next((w for w in ipc.get_windows() if w["app_id"] == "rediwm.presentation-fixture"), None),
        "presentation probe did not map",
    )
    win_id = window["id"]
    wait_for(lambda: "ready\n" in probe_log.read_text(), "initial presentation feedback missing")
    hardware = not args.headless
    baseline = ipc.get_perf()
    place_probe(ipc, win_id, output)
    check_presentation(ipc, probe, probe_log, name, "windowed", hardware, args.renderer)

    ipc.fullscreen(win_id)
    check_presentation(ipc, probe, probe_log, name, "fullscreen DMA-BUF", hardware, args.renderer, scanout=True)
    ipc.wait_for("window_geometry_settled", window_id=win_id)
    fullscreen = ipc.get_window_debug(win_id)
    assert fullscreen["fullscreen"], "probe did not go fullscreen"
    client = fullscreen["client_box"]
    assert (client["width"], client["height"]) == (output["logical_width"], output["logical_height"]), client
    width, height = output["buffer_width"], output["buffer_height"]
    # Headless also accepts shm for scanout. Require an output-sized DMA-BUF
    # allocation, including drivers using create_immed instead of create.
    pattern = rf"zwp_linux_buffer_params_v1[#@]\d+\.create(?:_immed)?\(.*?{width}, {height},"
    assert re.search(pattern, trace_log.read_text(errors="replace")), "no fullscreen DMA-BUF allocation"
    for x, expected in ((width // 4, 0x00ff00), (width * 3 // 4, 0x0000ff)):
        color = ipc.sample_pixels(x, height // 4, output=name)["pixels"][0]
        assert color & 0xffffff == expected, f"unexpected fullscreen capture at x={x}: {color:#x}"
    check_presentation(ipc, probe, probe_log, name, "scanout after capture", hardware, args.renderer, scanout=True)
    if hardware:
        time.sleep(args.observe_seconds)
    ipc.fullscreen(win_id)
    check_presentation(ipc, probe, probe_log, name, "return to windowed", hardware, args.renderer)
    ipc.wait_for("window_geometry_settled", window_id=win_id)
    assert not ipc.get_window_debug(win_id)["fullscreen"], "probe stayed fullscreen"

    advance_idle_time(ipc, IDLE_SECONDS + 1)
    wait_for(lambda: get_idle_state(ipc)["state"] == "blanked", "idle never blanked the display")
    def output_with_power(enabled):
        current = output_named(ipc, name)
        return current if current and current["enabled"] == enabled else None

    if hardware:
        wait_for(lambda: output_with_power(False), "DRM output stayed enabled while blanked")
        time.sleep(args.observe_seconds)
    ipc.key_down_up(30)
    wait_for(lambda: get_idle_state(ipc)["state"] == "active", "input did not wake the display")
    current = wait_for(lambda: output_with_power(True), "output stayed disabled after wake")
    place_probe(ipc, win_id, current)
    check_presentation(ipc, probe, probe_log, name, "wake", hardware, args.renderer)

    if args.reconnect:
        print(f"Unplug {name} now. Reconnect it after the unplug is detected.", flush=True)
        wait_for(lambda: output_named(ipc, name) is None, f"{name} was not unplugged", args.hotplug_timeout)
        print(f"Unplug detected. Reconnect {name} now.", flush=True)
        current = wait_for(lambda: output_with_power(True), f"{name} did not reconnect and enable",
                           args.hotplug_timeout)
        place_probe(ipc, win_id, current)
        check_presentation(ipc, probe, probe_log, name, "reconnect", hardware, args.renderer)
    else:
        print("SKIP: physical reconnect was not requested", flush=True)

    after = ipc.get_perf()
    assert after["output_commits"] > baseline["output_commits"], "no new output commits"
    assert after["output_failed_commits"] == baseline["output_failed_commits"], (baseline, after)
    if hardware:
        time.sleep(args.observe_seconds)


def run(args, tmp):
    build_client(tmp, scanout=True)
    env = {
        "HOME": str(tmp),
        "XDG_CONFIG_HOME": str(tmp / "config"),
        "XDG_DATA_HOME": str(tmp / "data"),
        "XDG_CACHE_HOME": str(tmp / "cache"),
        "XDG_STATE_HOME": str(tmp / "state"),
        "DBUS_SESSION_BUS_ADDRESS": "",
        "DISPLAY": "",
        "PULSE_SERVER": "unix:/nonexistent-rediwm-test-audio",
        "REDIWM_APP_SCOPES": "0",
    }
    if args.headless:
        # The headless backend has no KMS release timeline. Use implicit sync
        # here so an EGL driver requesting explicit sync can still scan out.
        env["REDIWM_NO_EXPLICIT_SYNC"] = "1"
    else:
        # The DRM/libinput backend needs the real seat. All client sockets and
        # configuration still belong to this one scratch session.
        env.update(
            WLR_BACKENDS="drm,libinput",
            WLR_HEADLESS_OUTPUTS="0",
            DBUS_SYSTEM_BUS_ADDRESS=os.environ.get("DBUS_SYSTEM_BUS_ADDRESS")
            or "unix:path=/run/dbus/system_bus_socket",
        )
    compositor, log = spawn_compositor(tmp, renderer=args.renderer, config_content=CONFIG,
                                       scale="1", env_extra=env, binary=args.binary)
    probe = None
    probe_log = tmp / "presentation.log"
    trace_log = tmp / "wayland.log"
    try:
        display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if p.is_socket()), None),
                           "Wayland socket unavailable")
        with IPCClient(tmp) as ipc:
            ipc.require_renderer(args.renderer)
            output_name = "HEADLESS-1" if args.headless else args.output
            output = wait_for(lambda: output_named(ipc, output_name), f"output {output_name} unavailable")
            assert output["enabled"], output
            print(f"Testing {output_name} at {output['buffer_width']}×{output['buffer_height']} "
                  f"{output['refresh_hz']:g} Hz", flush=True)
            ipc.move_cursor(64, 64, output=output_name)
            for line in Path(log.name).read_text(errors="replace").splitlines():
                for marker in ("Vulkan scene device:", "RediWM GLES on ", "GL renderer:"):
                    if marker in line:
                        print(line[line.index(marker):], flush=True)
            with probe_log.open("w") as stream, trace_log.open("w") as trace:
                probe = subprocess.Popen(
                    [str(tmp / "client"), "2", "--follow-size"], stdin=subprocess.PIPE, text=True,
                    env=dict(os.environ, **env, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                             EGL_PLATFORM="wayland", WAYLAND_DEBUG="client"),
                    stdout=stream, stderr=trace,
                )
            exercise(ipc, probe, probe_log, trace_log, output, args)
            probe.stdin.close()
            assert probe.wait(timeout=5) == 0
    except Exception:
        print(Path(log.name).read_text(errors="replace")[-6000:])
        if trace_log.exists():
            print(trace_log.read_text(errors="replace")[-3000:])
        if probe_log.exists():
            print(probe_log.read_text(errors="replace")[-3000:])
        raise
    finally:
        if probe:
            if probe.poll() is None:
                stop_process(probe)
            probe.stdin.close()
        if compositor.poll() is None:
            stop_process(compositor)
        log.close()


def require_dedicated_vt(parser, output):
    try:
        vt = os.ttyname(0)
    except OSError:
        vt = ""
    if (os.geteuid() == 0 or os.environ.get("XDG_SESSION_TYPE") != "tty"
            or not re.fullmatch(r"/dev/tty[0-9]+", vt)
            or os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY")):
        parser.error("DRM takes over the display. Run as a regular user from a dedicated text VT.")
    if not re.fullmatch(r"[A-Za-z0-9-]+", output):
        parser.error("use a DRM connector name such as eDP-1 or DP-1")
    connectors = Path("/sys/class/drm").glob(f"card*-{output}/status")
    if not any(path.read_text().strip() == "connected" for path in connectors):
        parser.error(f"no connected DRM connector named {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--output", metavar="DRM_CONNECTOR", help="physical output, from a dedicated text VT")
    mode.add_argument("--headless", action="store_true", help="exercise the probe without physical qualification")
    parser.add_argument("--renderer", choices=("vulkan", "owned-gles2", "gles2"), default="vulkan")
    parser.add_argument("--binary", type=Path, help="rediwm binary (default: zig-out/bin/rediwm)")
    parser.add_argument("--reconnect", action="store_true", help="prompt for a physical unplug and reconnect")
    parser.add_argument("--observe-seconds", type=int, default=4, help="time to observe fullscreen, blanking and cursor recovery")
    parser.add_argument("--hotplug-timeout", type=int, default=60, help="seconds allowed for each physical hotplug step")
    args = parser.parse_args()
    if args.observe_seconds < 0 or args.hotplug_timeout <= 0:
        parser.error("observation time must be nonnegative and hotplug timeout positive")
    if args.headless and args.reconnect:
        parser.error("--reconnect needs a physical --output")
    if not args.headless:
        require_dedicated_vt(parser, args.output)
    if args.binary:
        args.binary = args.binary.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="rediwm-vulkan-display-") as directory:
        run(args, Path(directory))


if __name__ == "__main__":
    main()
