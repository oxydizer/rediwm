#!/usr/bin/env python3
"""rediwm-settings is a process of its own: killing it, freezing it or sending
its requests with nonsense leaves the session running and nothing half done."""
import json
import os
from pathlib import Path
import signal
import socket
import tempfile
import time
import tomllib

from hardware_keys import wait
from ipc_client import IPCClient, settings_process, spawn_compositor, stop_process
from ui_driver import UIDriver

CONFIG = """[compositor]
xwayland = false
[animations]
reduced_motion = "on"
[input]
key_repeat_rate = 30
cursor_theme = "phinger-cursors-light"
"""


def state(ipc):
    return ipc.request(raw_cmd={"version": 1, "command": "get_settings_state"})


def ask(ipc, action):
    return ipc.send_raw(json.dumps({"version": 1, "id": 7, "command": "settings_action", "params": {"action": action}}))


def check_alive(ipc, process, what):
    assert process.poll() is None, f"the compositor ended: {what}"
    assert state(ipc)["outputs"], what


def check_killed(ipc, process):
    ipc.open_control_center()
    first = settings_process(process.pid)
    assert first, "Settings runs as a child of the compositor"
    os.kill(first, signal.SIGKILL)
    ipc.wait_for("control_center_closed", timeout_ms=10000)
    check_alive(ipc, process, "Settings killed")
    # Its socket was left behind; the next one takes over.
    ipc.open_control_center()
    second = settings_process(process.pid)
    assert second and second != first
    ipc.open_control_center()
    assert settings_process(process.pid) == second, "one window per session"


def check_frozen(ipc, process):
    pid = settings_process(process.pid)
    os.kill(pid, signal.SIGSTOP)
    try:
        worst = 0
        for _ in range(100):
            start = time.monotonic()
            check_alive(ipc, process, "Settings frozen")
            ipc.move_cursor(200, 200)
            worst = max(worst, time.monotonic() - start)
        # A wait for Settings would be a socket timeout, so seconds.
        assert worst < 1, f"the compositor waited {worst:.2f} s for a frozen Settings"
    finally:
        os.kill(pid, signal.SIGCONT)
    ipc.close_panel("control_center")


def check_preview(ipc, process, tmp):
    """A preview is shown, never written, and goes with the client."""
    config = tmp / "rediwm-config.toml"
    before = config.read_text()
    rate = state(ipc)["key_repeat_rate"]
    assert rate == 30
    with IPCClient(tmp) as other:
        reply = ask(other, {"preview": before.replace("key_repeat_rate = 30", "key_repeat_rate = 44")})
        assert "Ok" in reply, reply
        wait(lambda: state(ipc)["key_repeat_rate"] == 44, "preview shown")
        assert config.read_text() == before
    wait(lambda: state(ipc)["key_repeat_rate"] == 30, "preview gone with its client")
    ask(ipc, {"preview": "[input\nkey_repeat_rate = = 9"})
    ask(ipc, {"end_preview": {}})
    wait(lambda: state(ipc)["key_repeat_rate"] == 30, "a broken preview changes nothing")
    assert config.read_text() == before


def check_close_after_change(ipc, tmp):
    """The compositor loads a cursor theme before Settings saves it: closing
    right after the click must not lose the second step."""
    config = tmp / "rediwm-config.toml"
    ui = UIDriver(ipc)
    for index, name in ((1, "dark"), (0, "light"), (1, "dark")):
        ipc.action("open_control_center", {"page": "appearance"})
        wait(lambda: ipc.settings_tree()["page"] == "appearance", "Appearance page")
        ui.wait_settled("control_center")
        ui.click(ui.scroll_into_view("cursor_appearance"), fraction=(index + .5) / 2)
        ipc.close_panel("control_center")
        wait(lambda: tomllib.loads(config.read_text()).get("input", {}).get("cursor_theme", "").endswith(name),
             f"{name} cursor saved although Settings closed")


def check_nonsense(ipc, process):
    big = 2**31 - 1
    output = state(ipc)["outputs"][0]["name"]
    actions = [{"workspace_layout": {"workspace": n, "layout": "scrolling"}} for n in (0, 33, 64, 65, 255)]
    actions += [{"zone_arrangement": {"workspace": n, "choice": c}} for n in (0, 33, 255) for c in (0, 2, 3, 255)]
    actions += [{"zone_wallpaper": {"zone": n, "path": p}} for n in (0, 1, 33, 65, 255) for p in (None, "relative.png", "/nonexistent")]
    actions += [{"arrange": items} for items in (
        [], [{"name": "NOPE-1", "x": 0, "y": 0}], [{"name": output, "x": 0, "y": 0}] * 33,
        [{"name": output, "x": 0, "y": 0}] * 2,
        [{"name": output, "x": big, "y": big}], [{"name": output, "x": -big - 1, "y": -big - 1}])]
    actions += [{"output": {"output": output, **patch}} for patch in (
        {"x": big, "y": big}, {"scale": 0}, {"scale": -1}, {"scale": 1e30}, {"width": big, "height": big},
        {"width": -5, "height": 0}, {"refresh_mhz": big}, {"enabled": False})]
    actions += [{"output": {"output": "NOPE-1", "scale": 1}}]
    actions += [{kind: value} for kind in ("brightness", "bass", "treble", "balance") for value in (-1e30, 0, 1e30, "nan", "inf", None)]
    actions += [{"cursor_theme": {"xcursor": "../../etc", "hyprcursor": "x" * 5000}}, {"no_such_action": {}}, {}, None, 5, []]
    for action in actions:
        reply = ask(ipc, action)
        assert "Ok" in reply or "Err" in reply, (action, reply)
        check_alive(ipc, process, action)


def check_instance_socket(ipc, process):
    """Rubbish, silence and hangups on the window's own socket."""
    ipc.open_control_center()
    pid = settings_process(process.pid)
    path = ipc.socket_path.with_name("settings." + ipc.socket_path.name)
    assert path.stat().st_mode & 0o077 == 0, "only the user may talk to it"
    for data in (b"", b"\n", b" \n", b"--page\n", b"--page nothing t\n", b"--zone 0 t\n", b"--zone 999 t\n",
                 b"show - " + b"t" * 4000 + b"\n", bytes(range(256)) * 8, b"inspect\n"):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.connect(str(path))
            sock.sendall(data)
    wait(lambda: ipc.settings_tree()["settled"], "Settings still answers")
    assert settings_process(process.pid) == pid
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.connect(str(path))
        sock.sendall(b"--page network t\n")
        assert sock.recv(1) == b"+"
    wait(lambda: ipc.settings_tree()["page"] == "network", "the page another launch asked for")


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-settings-process-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, config_content=CONFIG)
        try:
            with IPCClient(tmp) as ipc:
                check_killed(ipc, process)
                check_frozen(ipc, process)
                check_preview(ipc, process, tmp)
                check_close_after_change(ipc, tmp)
                check_nonsense(ipc, process)
                check_instance_socket(ipc, process)
                pid = settings_process(process.pid)
                process.terminate()
                process.wait(10)
                wait(lambda: not Path(f"/proc/{pid}/exe").exists(), "Settings ends with the session")
        finally:
            stop_process(process)
            log.close()
    print("settings_process: ok")


if __name__ == "__main__":
    main()
