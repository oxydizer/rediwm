"""An owned Xwayland and a restart of a disposable nested Clint desktop."""
import os
from pathlib import Path
import select
import subprocess
import tempfile

from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name


def run():
    binary = Path(os.environ["REDIWM_TEST_CLINT_BINARY"]).resolve()
    with tempfile.TemporaryDirectory(prefix="clint-restart-") as directory:
        root = Path(directory)
        private = {key: str(root / key.lower()) for key in
                   ("HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME")}
        for path in private.values():
            Path(path).mkdir()
        private.update(XDG_RUNTIME_DIR=str(root), REDIWM_TEST_NO_AUDIO="1", REDIWM_FILES_DEVICES="0",
                       DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/absent", DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/absent")
        os.environ["REDIWM_TEST_BACKEND"] = "classic"
        parent, log = spawn_compositor(root, renderer="gles2", config_content="[compositor]\nxwayland=false\n", env_extra=private)
        try:
            display = wayland_display_name(root)
            env = dict(os.environ, **private)
            for key in ("DISPLAY", "XAUTHORITY", "WAYLAND_SOCKET", "REDIWM_SOCKET", "REDIWM_SESSION_FD",
                        "REDIWM_NATIVE_BENCH_FD", "REDIWM_LOGIN_SESSION"):
                env.pop(key, None)
            config = root / "nested.toml"
            config.write_text("[compositor]\nxwayland=true\n")
            env["REDIWM_CONFIG"] = str(config)
            child = subprocess.Popen([binary, "--xwayland", display, "native-restart"], stdout=subprocess.PIPE, env=env)
            def ready():
                assert select.select([child.stdout], [], [], 15)[0], "missing nested ready signal"
                assert child.stdout.readline() == b"ready native-restart\n"
                assert child.poll() is None
            try:
                ready()
                endpoint = root / "rediwm-native-restart.sock"
                with IPCClient(endpoint) as ipc:
                    runtime = lambda: ipc.query("get_runtime_info")
                    before = runtime()
                    assert before["xwayland_enabled"] and before["xwayland_display"], before
                    assert ipc.action("stop_xwayland") == "Handled"
                    wait_for(lambda: not runtime()["xwayland_enabled"], "owned Xwayland stayed active")
                    try:
                        ipc.action("stop_xwayland")
                    except IPCError as error:
                        assert str(error) == "XwaylandNotRunning", error
                    else:
                        raise AssertionError("a second stop was accepted")
                    assert ipc.action("restart_shell") == "Handled"
                ready()
                with IPCClient(endpoint) as ipc:
                    after = ipc.query("get_runtime_info")
                    assert after["session_id"] != before["session_id"] and after["xwayland_enabled"], after
            finally:
                stop_process(child)
        finally:
            stop_process(parent)
            log.close()
    print("PASS: stopped owned Xwayland and restarted nested Clint in place")


if __name__ == "__main__":
    run()
