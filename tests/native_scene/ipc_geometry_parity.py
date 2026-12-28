"""Replay the benign window-positioning portion of the promo IPC workflow.

Both backends receive the same v1 commands and client commits. No recording,
synthetic input, installed config or real display device is involved.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client
from ipc_client import IPCClient, spawn_compositor, stop_process
from xwayland_support import wayland_display_name


def run(backend, binary):
    os.environ["REDIWM_TEST_BACKEND"] = backend
    renderer = "pixman" if backend == "clint" else "gles2"
    os.environ["REDIWM_TEST_RENDERER"] = renderer
    with tempfile.TemporaryDirectory(prefix=f"ipc-parity-{backend}-") as directory:
        tmp = Path(directory)
        private = {key: str(tmp / name) for key, name in (
            ("HOME", "home"), ("XDG_CONFIG_HOME", "config"),
            ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache"),
            ("XDG_STATE_HOME", "state"))}
        for path in private.values():
            Path(path).mkdir()
        (Path(private["HOME"]) / "Desktop").mkdir()
        private["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={tmp}/no-session-bus"
        private["REDIWM_IPC_AUTOMATION"] = "0"
        # Classic intentionally has no Pixman renderer. Use its headless
        # GLES2 backend; neither backend is a physical display modeset.
        private["WLR_RENDERER_ALLOW_SOFTWARE"] = "1"
        private["LIBGL_ALWAYS_SOFTWARE"] = "1"
        config = '[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
        proc, log = spawn_compositor(tmp, renderer=renderer, config_content=config,
                                     env_extra=private, binary=binary)
        clients = []
        try:
            build_client(tmp)
            display = wayland_display_name(tmp)
            env = dict(os.environ, **private, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.action("set_desktop_mode", {"mode": "classic", "persist": False})
                for name in ("parity-target", "parity-other"):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                    env=env, stdout=subprocess.DEVNULL))
                    ipc.wait_for("window_mapped", app_id=name)
                ids = {w["app_id"]: w["id"] for w in ipc.get_windows()}
                target, other = ids["parity-target"], ids["parity-other"]
                ipc.focus_window(target)
                ipc.wait_for("window_focused", window_id=target)
                ipc.wait_for("window_geometry_settled", window_id=target)
                ipc.wait_for("window_geometry_settled", window_id=other)
                with IPCClient(tmp, timeout=15) as events:
                    events.query("event_stream", {"events": ["window_moved"], "window_id": target})
                    initial = json.loads(events.reader.readline())["StateSnapshot"]
                    assert {w["id"] for w in initial["windows"]} == {target, other}
                    # Like the promo Clock pin/move sequence, use only ordinary IPC.
                    ipc.action("set_always_on_top", {"id": target, "enabled": True})
                    ipc.action("move_window_to", {"id": other, "x": 45, "y": 60})
                    ipc.wait_for("window_geometry_settled", window_id=other)
                    ipc.action("move_window_to", {"id": target, "x": 90, "y": 120})
                    ipc.wait_for("window_geometry_settled", window_id=target)
                    moved = None
                    for _ in range(128):
                        item = json.loads(events.reader.readline())
                        if "WindowMoved" not in item:
                            continue
                        moved = item["WindowMoved"]
                        assert moved["id"] == target, item
                        if (moved["x"], moved["y"]) == (90, 120):
                            break
                    else:
                        raise AssertionError("missing final filtered move")
                    window = next(w for w in ipc.get_windows() if w["id"] == target)
                    assert (window["x"], window["y"]) == (90, 120), window
                    assert window.get("is_always_on_top"), window
                    ipc.action("set_window_size", {"id": target, "width": 520, "height": 300})
                    ipc.wait_for("window_geometry_settled", window_id=target)
                    box = ipc.get_window_debug(target)["client_box"]
                    assert (box["width"], box["height"]) == (520, 300), box
                    return {"position": (window["x"], window["y"]), "client_size": (box["width"], box["height"]),
                            "pinned": bool(window["is_always_on_top"]), "filtered_move": (moved["x"], moved["y"])}
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(proc)
            log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--classic", type=Path, required=True)
    parser.add_argument("--clint", type=Path, required=True)
    args = parser.parse_args()
    classic = run("classic", args.classic.resolve(strict=True))
    clint = run("clint", args.clint.resolve(strict=True))
    assert classic == clint, (classic, clint)
    print(f"PASS: Classic == Clint (automation off): ordinary IPC move, size, pin, filtered event and settled waits: {classic}")
