#!/usr/bin/env python3
"""IPC stays dispatchable while a persistent configuration write waits on disk."""
import json
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process


CONFIG = """[compositor]
desktop_mode = "canvas"
taskbar_material = "frosted"
taskbar_material_intensity = 0.5
[night_light]
enabled = false
schedule = "always"
temperature = 3500
"""


def wait_for_gate(gate, child):
    until = time.monotonic() + 5
    while time.monotonic() < until and child.poll() is None:
        if gate.exists():
            return
        time.sleep(0.01)
    raise AssertionError("persistent configuration save did not enter the fsync gate")


def enqueue(client, request_id, command="set_night_light", persist=True, **params):
    wire = {"version": 1, "id": request_id, "command": command,
            "params": dict(params, persist=persist)}
    client.sock.sendall(json.dumps(wire).encode() + b"\n")


def reply(client, expected_id):
    message = json.loads(client.reader.readline())
    assert message["id"] == expected_id, message
    return message


def run_phase(tmp, hook, binary, external_change):
    tmp.mkdir()
    gate = tmp / "config-fsync"
    config = tmp / "rediwm-config.toml"
    compositor, log = spawn_compositor(
        tmp, config_content=CONFIG, binary=binary,
        env_extra={
            "LD_PRELOAD": str(hook),
            "REDIWM_TEST_WORKSPACE_STAGING": str(config) + ".setting-save.tmp",
            "REDIWM_TEST_WORKSPACE_GATE": str(gate),
        },
    )
    try:
        with IPCClient(tmp, timeout=10) as first, IPCClient(tmp, timeout=10) as second:
            enqueue(first, "blocked-enable", enabled=True)
            wait_for_gate(gate, compositor)

            # An IPC round trip from a different connection cannot complete
            # if the compositor dispatch thread is in fsync.
            assert second.query("version", timeout=2)
            assert not select.select([first.sock], [], [], 0)[0], "save replied before disk commit"
            assert "enabled = false" in config.read_text()

            if external_change:
                config.write_text(CONFIG + "\n# concurrent external edit\n")
                gate.unlink()
                assert "ConfigChanged" in str(reply(first, "blocked-enable").get("Err")),                     "writer should reject an external edit rather than overwrite it"
                assert "# concurrent external edit" in config.read_text()
                assert not second.get_night_light()["enabled"]
                return

            enqueue(second, "queued-temperature", temperature=4100)
            # Same-socket version arrives even while this client's save is
            # pending, so the second save has actually entered the queue.
            assert second.query("version", timeout=2)
            gate.unlink()

            assert "Ok" in reply(first, "blocked-enable")
            assert "Ok" in reply(second, "queued-temperature")
            text = config.read_text()
            assert "enabled = true" in text, text
            assert "temperature = 4100" in text, text
            assert second.get_night_light()["enabled"]
    finally:
        gate.unlink(missing_ok=True)
        stop_process(compositor)
        log.close()


def run_override_phase(tmp, hook, binary):
    tmp.mkdir()
    gate = tmp / "config-fsync"
    config = tmp / "rediwm-config.toml"
    compositor, log = spawn_compositor(
        tmp, config_content=CONFIG, binary=binary,
        env_extra={
            "LD_PRELOAD": str(hook),
            "REDIWM_TEST_WORKSPACE_STAGING": str(config) + ".setting-save.tmp",
            "REDIWM_TEST_WORKSPACE_GATE": str(gate),
        },
    )
    try:
        with IPCClient(tmp, timeout=10) as first, IPCClient(tmp, timeout=10) as second:
            enqueue(first, "persist-tiling", "set_desktop_mode", mode="tiling")
            wait_for_gate(gate, compositor)
            enqueue(second, "live-canvas", "set_desktop_mode", persist=False, mode="canvas")
            # The next unrelated in-memory adjustment runs immediately on
            # the very same connection; the Canvas reply must still wait.
            assert second.action("set_night_light", {"enabled": True, "persist": False}, timeout=2)
            assert second.get_night_light()["enabled"]
            assert not select.select([second.sock], [], [], 0)[0], "temporary mode overtook an earlier save"
            gate.unlink()

            assert "Ok" in reply(first, "persist-tiling")
            assert "Ok" in reply(second, "live-canvas")
            assert 'desktop_mode = "tiling"' in config.read_text()
            # The matching saved mode does not kill the later temporary
            # override if a watcher reload is still queued.
            second.action("reload_config")
            assert second.get_workspaces()[0]["name"] == "Canvas"
    finally:
        gate.unlink(missing_ok=True)
        stop_process(compositor)
        log.close()


def run(binary):
    with tempfile.TemporaryDirectory(prefix="rediwm-ipc-config-writes-") as directory:
        tmp = Path(directory)
        hook = tmp / "workspace_save_hook.so"
        subprocess.run(
            ["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
             str(ROOT / "tests/workspace_save_hook.c"), "-o", str(hook), "-ldl"],
            check=True,
        )
        run_phase(tmp / "ordered", hook, binary, False)
        run_phase(tmp / "conflict", hook, binary, True)
        run_override_phase(tmp / "live-override", hook, binary)
    print("PASS: IPC stays responsive, acknowledges only persisted edits, and preserves external changes and ordered overrides")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else None)
