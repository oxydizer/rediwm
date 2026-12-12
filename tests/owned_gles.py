#!/usr/bin/env python3
"""Present an owned GLES Wayland output to a private wlroots GLES compositor."""
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import tempfile

from desktop_zoom import ROOT, build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from xwayland_support import wayland_display_name

CONFIG = """[compositor]
xwayland = false
inactive_dim = false
[desktop]
enabled = false
[animations]
enabled = false
"""


def compositor(stack, directory, renderer, **extra):
    directory.mkdir(mode=0o700)
    proc, log = spawn_compositor(directory, renderer=renderer, config_content=CONFIG, env_extra=dict(
        HOME=str(directory), XDG_CONFIG_HOME=str(directory / "config"), XDG_CACHE_HOME=str(directory / "cache"),
        DBUS_SESSION_BUS_ADDRESS="", DISPLAY="", **extra))
    stack.callback(log.close)
    stack.callback(stop_process, proc)
    wait_for(lambda: proc.poll() is not None or next(directory.glob("rediwm-*.sock"), None), "IPC socket")
    assert proc.poll() is None, Path(log.name).read_text()
    ipc = IPCClient(directory).connect()
    stack.callback(ipc.close)
    ipc.require_renderer(renderer)
    return ipc


def run(tmp, stack):
    outer = tmp / "outer"
    inner = tmp / "inner"
    host = compositor(stack, outer, "gles2")
    nested = compositor(stack, inner, "owned-gles2", WLR_BACKENDS="wayland", WLR_WL_OUTPUTS="1",
                        WAYLAND_DISPLAY=str(outer / wayland_display_name(outer)))
    output = wait_for(lambda: next(iter(host.get_windows()), None), "Wayland backend window")
    host.wait_for("window_geometry_settled", window_id=output["id"])
    env = dict(os.environ, HOME=str(inner), XDG_RUNTIME_DIR=str(inner), WAYLAND_DISPLAY=wayland_display_name(inner),
               XDG_CONFIG_HOME=str(inner / "config"), XDG_CACHE_HOME=str(inner / "cache"),
               DBUS_SESSION_BUS_ADDRESS="", DISPLAY="", REDIWM_TEST_DECORATION="server")
    build_client(tmp)
    for command in ([ROOT / "zig-out/bin/rediwm-editor"], [ROOT / "zig-out/bin/rediwm-files", tmp],
                    [tmp / "client", "--app-id", "stripes"]):
        app_id = "stripes" if command[0] == tmp / "client" else command[0].name
        proc = subprocess.Popen(command, env=env, stdout=subprocess.DEVNULL)
        stack.callback(stop_process, proc)
        window = wait_for(lambda: next((w for w in nested.get_windows() if w["app_id"] == app_id), None), f"{command[0]} mapped")
        window_id = window["id"]
        for width, height in [(680, 480), (760, 520), (640, 430)]:
            nested.action("set_window_size", {"id": window_id, "width": width, "height": height})
            nested.action("move_window_to", {"id": window_id, "x": 55, "y": 55})
            wait_for(lambda: nested.get_window_debug(window_id)["client_box"]["width"] == width, "client resize")
            nested.wait_for("window_geometry_settled", window_id=window_id)
            if window["app_id"] != "stripes":
                continue
            # Inspect the parent's actual received image, including the Wayland backend commit.
            def presented():
                box = nested.get_window_debug(window_id)["client_box"]
                parent = host.get_window_debug(output["id"])["client_box"]
                x = parent["x"] + box["x"] + width - 40
                y = parent["y"] + box["y"] + height // 2
                return (host.sample_pixels(x, y - 8)["pixels"][0] == 0xffff0000
                        and host.sample_pixels(x, y + 8)["pixels"][0] == 0xff0000ff)
            wait_for(presented, "nested red/blue pixels")
        print(f"PASS: {window['app_id']} mapped and resized in a nested Wayland output", flush=True)
        stop_process(proc)
        wait_for(lambda: all(w["id"] != window_id for w in nested.get_windows()), "client disconnected")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-owned-") as folder, ExitStack() as stack:
        run(Path(folder), stack)
