#!/usr/bin/env python3
"""Present an owned renderer’s Wayland output to a private wlroots GLES compositor."""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import tempfile

from desktop_zoom import ROOT, build_client, wait_for
from ipc_client import IPCClient, isolated_env, spawn_compositor, stop_process
from xwayland_support import wayland_display_name

CONFIG = """[compositor]
xwayland = false
inactive_dim = false
[desktop]
enabled = false
[animations]
enabled = false
"""


def compositor(stack, directory, renderer, binary, **extra):
    directory.mkdir(mode=0o700)
    proc, log = spawn_compositor(directory, renderer=renderer, config_content=CONFIG, binary=binary,
                                 env_extra={**isolated_env(directory), "DISPLAY": "", **extra})
    stack.callback(log.close)
    stack.callback(stop_process, proc)
    wait_for(lambda: proc.poll() is not None or next(directory.glob("rediwm-*.sock"), None), "IPC socket")
    assert proc.poll() is None, Path(log.name).read_text()
    ipc = IPCClient(directory).connect()
    stack.callback(ipc.close)
    ipc.require_renderer(renderer)
    return ipc


def run(tmp, stack, binary, renderer):
    outer = tmp / "outer"
    inner = tmp / "inner"
    host = compositor(stack, outer, "gles2", binary)
    nested = compositor(stack, inner, renderer, binary, WLR_BACKENDS="wayland", WLR_WL_OUTPUTS="1",
                        WAYLAND_DISPLAY=str(outer / wayland_display_name(outer)))
    output = wait_for(lambda: next(iter(host.get_windows()), None), "Wayland backend window")
    host.wait_for("window_geometry_settled", window_id=output["id"])
    env = dict(os.environ, **isolated_env(inner), XDG_RUNTIME_DIR=str(inner),
               WAYLAND_DISPLAY=wayland_display_name(inner), DISPLAY="", REDIWM_TEST_DECORATION="server",
               REDIWM_FILES_DEVICES="0")
    build_client(tmp)
    for command in ([binary.with_name("rediwm-editor")], [binary.with_name("rediwm-files"), tmp],
                    [tmp / "client", "--app-id", "stripes"]):
        app_id = "stripes" if command[0] == tmp / "client" else command[0].name
        proc = subprocess.Popen(command, env=env, stdout=subprocess.DEVNULL)
        stack.callback(stop_process, proc)
        window = wait_for(lambda: next((w for w in nested.get_windows() if w["app_id"] == app_id), None), f"{command[0]} mapped")
        window_id = window["id"]
        for width, height in [(680, 480), (760, 520), (640, 430)]:
            nested.action("set_window_size", {"id": window_id, "width": width, "height": height})
            nested.action("move_window_to", {"id": window_id, "x": 55, "y": 55})
            def resized():
                box = nested.get_window_debug(window_id)["client_box"]
                return (box["width"], box["height"]) == (width, height)
            wait_for(resized, "client resize")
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
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "zig-out/bin/rediwm")
    parser.add_argument("--renderer", choices=("owned-gles2", "owned-vulkan"), default="owned-gles2")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="rediwm-owned-") as folder, ExitStack() as stack:
        run(Path(folder), stack, args.binary.resolve(strict=True), args.renderer)
