#!/usr/bin/env python3
"""Clint's read-only queries for keyboard layouts and input sources, in an
ordinary session: what they say follows the real keymap, the keyboard's own
keys and the configuration. Private simulated KMS, no host session."""
from ctypes.util import find_library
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

CONFIG = """[ipc]
automation = false
[compositor]
xwayland = false
[input]
xkb_layout = "{layouts}"
xkb_labels = "{labels}"
"""
SHIFT, SPACE, SUPER = 42, 57, 125
KEYBOARD = 0


def run():
    with tempfile.TemporaryDirectory(prefix="clint-input-state-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(layouts="us,de,jp", labels="EN,DE,JP"),
                                           env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        inject = lambda kind, first=0, second=0: compositor.input_events.sendall(struct.pack("=iii", ord(kind), first, second))
        fixture = Path(tempfile.mkdtemp(prefix="input-state-lock-"))
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                layouts = lambda: ipc.query("get_keyboard_layouts")
                sources = lambda: ipc.query("get_input_sources")
                three = ["English (US)", "German", "Japanese"]

                def refused(command, params=None):
                    try:
                        ipc.action(command, params) if params else ipc.query(command)
                    except IPCError as error:
                        return str(error)
                    raise AssertionError(f"{command} was taken")

                # As tests/input_sources.py expects of Classic. The names come
                # from a worker, or stay codes without libxkbregistry.
                wait_for(lambda: len(sources()["sources"]) == 3 and layouts()["current_idx"] == 0, "the keyboard")
                named = lambda: [row["name"] for row in sources()["sources"]] == three
                if not find_library("xkbregistry"):
                    named = lambda: [row["name"] for row in sources()["sources"]] == ["us", "de", "jp"]
                wait_for(named, f"names, {sources()}")
                data = sources()
                assert [row["label"] for row in data["sources"]] == ["EN", "DE", "JP"], data
                assert [row["id"] for row in data["sources"]] == ["us", "de", "jp"] and {row["kind"] for row in data["sources"]} == {"xkb"}, data
                # No input method service on this bus.
                assert (data["active"], data["active_layout"], data["fcitx_running"]) == (0, 0, False), data
                assert layouts() == {"names": three, "current_idx": 0}, layouts()

                # The user's own shortcut, not the query, changes it.
                for index in (1, 2, 0, 1):
                    for code, state in ((SUPER, 1), (SHIFT, 1), (SPACE, 1), (SPACE, 0), (SHIFT, 0), (SUPER, 0)):
                        inject("k", code, state)
                    wait_for(lambda: layouts()["current_idx"] == index, f"layout {index}")
                    now = sources()
                    assert (now["active"], now["active_layout"]) == (index, index) and now["sources"] == data["sources"], now
                for command, params in (("switch_layout", {"layout": 0}), ("switch_input_source", {"source": 0})):
                    assert refused(command, params) == "Unsupported"
                assert layouts()["current_idx"] == 1 == sources()["active"]
                assert ipc.query("capabilities").count("get_input_sources") == 1

                # Without a keyboard there are no layouts to report.
                inject("r", KEYBOARD)
                wait_for(lambda: layouts() == {"names": [], "current_idx": None}, f"no keyboard, {layouts()}")
                inject("a", KEYBOARD)
                wait_for(lambda: layouts()["names"] == three, "the keyboard is back")

                Path(ipc.query("get_config_status")["config_path"]).write_text(CONFIG.format(layouts="fr", labels=""))
                wait_for(lambda: layouts() == {"names": ["French"], "current_idx": 0}, f"one layout, {layouts()}")
                one = sources()
                assert [row["id"] for row in one["sources"]] == ["fr"] and (one["active"], one["active_layout"]) == (0, 0), one

                compile_fixture(fixture)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                assert lock.stdout.readline() == "locked\n"
                for command in ("get_keyboard_layouts", "get_input_sources"):
                    assert refused(command) == "SessionLocked"
                lock.stdin.write("unlock\n")
                lock.stdin.flush()
                assert lock.wait(timeout=5) == 0
                assert layouts()["names"] == ["French"]
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(fixture)
            stop_process(compositor)
            log.close()
    print("PASS: keyboard layouts and input sources, read only")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
