#!/usr/bin/env python3
"""A floating choice saved for an app applies when it opens again, and is
stored without the app's name (plans/per-window-floating.md)."""
from wayland_test_socket import wayland_display_name
import os
from pathlib import Path
import subprocess
import tempfile

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process

APP_ID = "org.example.FloatChoice"


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-app-floating-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        process, log = spawn_compositor(tmp, config_content='[compositor]\ndesktop_mode = "tiling"\n',
            renderer=os.getenv("REDIWM_TEST_RENDERER", "gles2"), scale=os.getenv("REDIWM_TEST_SCALE", "1"),
            env_extra={"DBUS_SESSION_BUS_ADDRESS": ""})
        clients = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wayland_display_name(tmp)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                    XDG_STATE_HOME=str(tmp / "client-state"), REDIWM_TEST_DECORATION="server")

                def launch(app_id):
                    with (tmp / (app_id + ".log")).open("a") as stream:
                        child = subprocess.Popen([str(tmp / "client"), "--app-id", app_id], env=env, stdout=stream, stderr=stream)
                    clients.append(child)
                    top = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == app_id), None), "map " + app_id)
                    return top["id"], child

                def close(id, child):
                    stop_process(child)
                    wait_for(lambda: all(w["id"] != id for w in ipc.get_windows()), "close")

                def placement(id):
                    return next(w for w in ipc.get_windows() if w["id"] == id)["placement"]

                # A tiled window, so the app's window is not alone in the layout.
                launch("org.example.Neighbor")
                id, child = launch(APP_ID)
                wait_for(lambda: placement(id) == "automatic", "tiles by default")
                ipc.action("tiling_action", {"id": id, "action": "always_float_app"})
                wait_for(lambda: placement(id) == "floating", "the open window floats at once")
                close(id, child)

                id, child = launch(APP_ID)
                wait_for(lambda: placement(id) == "floating", "opens floating again")
                assert next(w for w in ipc.get_windows() if w["id"] == id)["floating_override"] is None, "the choice is the app's, not this window's"
                ipc.action("tiling_action", {"id": id, "action": "forget_app_floating"})
                wait_for(lambda: placement(id) == "automatic", "forgetting tiles the open window")
                close(id, child)

                id, child = launch(APP_ID)
                wait_for(lambda: placement(id) == "automatic", "opens tiled after forgetting")

                state = tmp / "state" / "rediwm"
                key = state / "app_key"
                saved = state / "app_float"
                assert key.stat().st_size == 32 and key.stat().st_mode & 0o777 == 0o600, key.stat()
                assert saved.exists() and saved.stat().st_mode & 0o777 == 0o600, "app_float"
                # window_sizes and the layout autosave still keep plain app
                # IDs (a later change); the floating choice adds none.
                for part in (APP_ID, "FloatChoice", "org.example"):
                    for path in (key, saved):
                        assert part.encode() not in path.read_bytes(), f"{path} holds {part}"
                    assert not any(part in path.name for path in state.rglob("*")), f"a file is named after {part}"
                assert process.poll() is None
        finally:
            stop_process(process)
            for child in clients: stop_process(child)
            log.close()
    print("PASS: saved app floating choice, forget, no app ID on disk", flush=True)


if __name__ == "__main__":
    main()
