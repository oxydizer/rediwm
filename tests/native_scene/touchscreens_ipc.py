#!/usr/bin/env python3
"""Clint's read-only touchscreen list in an ordinary session: which display
each works on and why, and nothing else about it. Private simulated KMS with
two displays, no host session."""
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

CONFIG = "[ipc]\nautomation = false\n[compositor]\nxwayland = false\n"
TOUCHSCREEN = 3


def run():
    with tempfile.TemporaryDirectory(prefix="clint-touchscreens-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", outputs="2", config_content=CONFIG, env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        inject = lambda kind: compositor.input_events.sendall(struct.pack("=iii", ord(kind), TOUCHSCREEN, 0))
        fixture = Path(tempfile.mkdtemp(prefix="touchscreens-lock-"))
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                screens = lambda: ipc.query("get_touchscreens")

                def refused(command, params=None):
                    try:
                        ipc.action(command, params) if params else ipc.query(command)
                    except IPCError as error:
                        return str(error)
                    raise AssertionError(f"{command} was taken")

                def says(mapping, configured, effective):
                    want = [{"id": identity, "name": "Fixture touchscreen", "configured_output": configured,
                             "effective_output": effective, "mapping": mapping}]
                    wait_for(lambda: screens() == want, f"{mapping}, not {screens()}")

                assert screens() == []
                inject("a")
                wait_for(screens, "the touchscreen")
                identity = screens()[0]["id"]
                assert identity.startswith("touch-v1:") and "app-touchscreen" not in json.dumps(screens()), screens()
                says("layout", None, None)  # over both displays

                config = Path(ipc.query("get_config_status")["config_path"])
                base = config.read_text()
                assign = lambda output: config.write_text(base + f'\n[[input_device]]\nid = "{identity}"\noutput = "{output}"\n')
                assign("NATIVE-2")
                says("configured", "NATIVE-2", "NATIVE-2")
                # Its display is not there: the choice stays, and it rests.
                assign("ABSENT-1")
                says("suspended", "ABSENT-1", None)
                inject("r")
                wait_for(lambda: screens() == [], "unplugged")
                inject("a")
                says("suspended", "ABSENT-1", None)
                config.write_text(base)
                says("layout", None, None)

                assert ipc.query("capabilities").count("get_touchscreens") == 1
                assert refused("set_touch_mapping", {"id": identity, "output": "NATIVE-2"}) == "Unsupported"
                assert refused("get_wallpaper") == "Unsupported"
                says("layout", None, None)

                compile_fixture(fixture)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                assert lock.stdout.readline() == "locked\n"
                assert refused("get_touchscreens") == "SessionLocked"
                lock.stdin.write("unlock\n")
                lock.stdin.flush()
                assert lock.wait(timeout=5) == 0
                says("layout", None, None)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(fixture)
            stop_process(compositor)
            log.close()
    print("PASS: touchscreens, read only")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
