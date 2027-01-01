#!/usr/bin/env python3
"""Clint's ordinary IPC queries: capabilities that are true, window rules, and
the processes behind windows. Private simulated KMS, no host session."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name

CONFIG = """[ipc]
automation = {automation}
[compositor]
xwayland = false
[[window_rules]]
app_id = "someone-else"
width = 10
[[window_rules]]
app_id = "query-*"
floating = true
opacity = 0.5
"""


def raw(ipc, command, params=None):
    request = {"version": 1, "id": 9, "command": command, **({"params": params} if params else {})}
    return ipc.send_raw(json.dumps(request))


def check_capabilities(ipc, private):
    listed = raw(ipc, "capabilities")["Ok"]["Capabilities"]
    described = raw(ipc, "describe_ipc")["Ok"]["DescribeIPC"]
    assert sorted(command["name"] for command in described["commands"]) == sorted(listed), described
    assert described["backend"] == "drm" and described["unavailable_reasons"], described
    # What is not listed is refused, and what is listed is not. Only queries
    # without parameters are tried: an action might really act.
    for command in ("get_scene_tree", "get_text_input", "get_client_tree", "get_idle_state", "get_night_light", "get_services", "get_camera", "get_capture_state", "theme.list",
                    "get_wallpaper", "get_touchscreens", "get_state", "get_theme", "get_runtime_info", "get_sounds", "get_processes",
                    "get_layer_surfaces", "get_input_state", "get_notifications", "list_panels", "windows", "outputs", "workspaces"):
        reply = raw(ipc, command)
        refused = reply.get("Err") in ("Unsupported", "PermissionDenied") or "InvalidRequest" in str(reply.get("Err"))
        assert refused == (command not in listed), (command, command in listed, reply)
    for command in ("get_input_state", "get_widget_tree", "list_panels", "move_cursor", "screenshot"):
        assert (command in listed) == private, (command, private)
    assert "focus_window" in listed and "move_to_workspace" in listed
    if not private:
        assert raw(ipc, "move_cursor", {"x": 1, "y": 1})["Err"] == "Unsupported"


def check_window_commands(ipc, windows):
    a, b = windows["query-a"]["id"], windows["plain-b"]["id"]

    def state(wid):
        return next(row for row in ipc.get_windows() if row["id"] == wid)

    def do(command, **params):
        reply = raw(ipc, command, params)
        assert "Ok" in reply, (command, reply)

    for wid in (a, b):
        do("focus_window", id=wid)
        wait_for(lambda: state(wid)["is_focused"], "focus")
    do("maximize_window", id=a)
    wait_for(lambda: state(a)["is_maximized"], "maximize")
    do("restore_window", id=a)
    wait_for(lambda: not state(a)["is_maximized"], "restore from maximize")
    do("minimize_window", id=a)
    wait_for(lambda: state(a)["is_minimized"], "minimize")
    do("restore_window", id=a)
    wait_for(lambda: not state(a)["is_minimized"], "restore from minimize")
    assert raw(ipc, "focus_window", {"id": 99999})["Err"] == "UnknownWindow: 99999"
    assert raw(ipc, "minimize_window", {"id": 99999})["Err"] == "UnknownWindow"


def check_waits_and_geometry(ipc, tmp, env, windows, private):
    a, b = windows["query-a"]["id"], windows["plain-b"]["id"]

    def wait(condition, timeout=5000):
        return raw(ipc, "wait_for", {"condition": condition, "timeout_ms": timeout})

    if not private:
        for condition in ("catalog_published", "menu_opened", {"output_frame": {}}):
            assert wait(condition)["Err"] == "Unsupported", condition
    assert wait({"window_mapped": {"app_id": "query-a"}})["Ok"]["WaitFor"]["elapsed_ms"] == 0
    assert wait({"window_mapped": {"app_id": "absent"}}, 50)["Err"].startswith("Timeout")
    # The answer comes with the change: this client maps while the wait is open.
    late = subprocess.Popen(["sh", "-c", 'sleep .3; exec "$0" --app-id late --title late', str(tmp / "client")], env=env)
    try:
        assert wait({"window_mapped": {"app_id": "late"}})["Ok"]["WaitFor"]["elapsed_ms"] > 100
        late_id = next(row["id"] for row in ipc.get_windows() if row["app_id"] == "late")
    finally:
        late.kill()
        late.wait()
    assert "Ok" in wait({"window_closed": {"id": late_id}})
    assert "Ok" in raw(ipc, "focus_window", {"id": a})
    assert "Ok" in wait({"window_focused": {"id": a}})

    def row(wid):
        return next(window for window in ipc.get_windows() if window["id"] == wid)

    assert "Ok" in raw(ipc, "set_window_size", {"id": a, "width": 420, "height": 300})
    assert "Ok" in wait({"window_geometry_settled": {"id": a}})
    assert (row(a)["width"], row(a)["height"]) == (420, 300), row(a)
    assert "Ok" in raw(ipc, "move_window_to", {"id": a, "x": 77, "y": 88})
    assert (row(a)["x"], row(a)["y"]) == (77, 88), row(a)
    other = row(b)
    assert raw(ipc, "set_window_size", {"id": a, "width": 0, "height": 5})["Err"] == "InvalidCoordinates"
    assert raw(ipc, "move_window_to", {"id": a, "output": "absent"})["Err"] == "UnknownOutput: absent"
    assert raw(ipc, "move_window_to", {"id": 99999, "x": 1, "y": 1})["Err"] == "UnknownWindow: 99999"
    # No workspaces in this desktop, so no layout to change.
    assert raw(ipc, "tiling_action", {"id": a, "action": "toggle_floating"})["Err"] == "WorkspaceModeRequired"
    assert raw(ipc, "tab_group_leave", {"id": a})["Err"] == "NotInTabGroup"
    assert row(b) == other, "the other window stayed"


def check_events(ipc, tmp, env, windows):
    """Window events match the window list, one per change, in sequence."""
    a, b = windows["query-a"]["id"], windows["plain-b"]["id"]
    kinds = ["window_opened", "window_changed", "window_closed", "window_moved", "window_focused"]
    refused = raw(ipc, "event_stream", {"events": ["window_opened", "output_added"]})
    assert refused["Err"] == "Unsupported", refused
    # Mixed: the acknowledgment, the snapshot, the config outcome, then changes.
    with IPCClient(tmp, timeout=15) as mixed:
        mixed.sock.sendall(b'{"version":1,"command":"event_stream","params":{"events":["window_focused","config_loaded","settings_changed"]}}\n')
        lines = Lines(mixed.sock)
        assert [list(lines.next())[0] for _ in range(3)] == ["Ok", "StateSnapshot", "ConfigLoaded"]
        for wid in (b, a):
            raw(ipc, "focus_window", {"id": wid})
            lines.until("WindowFocused", lambda event: event["id"] == wid)
    raw(ipc, "focus_window", {"id": a})
    wait_for(lambda: ipc.get_focused_window()["id"] == a, "focus before the stream")
    with IPCClient(tmp, timeout=15) as stream, IPCClient(tmp, timeout=15) as closed:
        for client, params in ((stream, {"events": kinds}), (closed, {"events": ["window_closed"], "window_id": b})):
            client.sock.sendall((json.dumps({"version": 1, "id": 1, "command": "event_stream", "params": params}) + "\n").encode())
        lines, only = Lines(stream.sock), Lines(closed.sock)
        for reader in (lines, only):
            assert "Ok" in reader.next()
            snapshot = reader.next()["StateSnapshot"]
            assert {row["id"] for row in snapshot["windows"]} == {a, b}, snapshot
        lines.seq = snapshot["seq"]
        raw(ipc, "focus_window", {"id": b})
        lines.until("WindowFocused", lambda event: event["id"] == b)
        raw(ipc, "maximize_window", {"id": b})
        lines.until("WindowChanged", lambda event: event["window"]["id"] == b and event["window"]["is_maximized"])
        raw(ipc, "restore_window", {"id": b})
        lines.until("WindowChanged", lambda event: event["window"]["id"] == b and not event["window"]["is_maximized"])
        third = subprocess.Popen([str(tmp / "client"), "--app-id", "third-c", "--title", "third-c"], env=env)
        try:
            opened = lines.until("WindowOpened", lambda event: event["window"]["app_id"] == "third-c")["window"]["id"]
        finally:
            third.kill()
            third.wait()
        lines.until("WindowClosed", lambda event: event["id"] == opened)
        raw(ipc, "close_window", {"id": b})
        lines.until("WindowClosed", lambda event: event["id"] == b)
        # The narrow stream heard of one window and one kind only.
        assert list(only.next()) == ["WindowClosed"] and not only.waiting()


class Lines:
    def __init__(self, sock):
        self.sock, self.data, self.seq = sock, b"", 0

    def next(self):
        while b"\n" not in self.data:
            got = self.sock.recv(65536)
            assert got, "the stream ended"
            self.data += got
        line, self.data = self.data.split(b"\n", 1)
        return json.loads(line)

    def until(self, kind, matches):
        while True:
            (name, event), = self.next().items()
            assert event["seq"] > self.seq, (name, event, self.seq)
            self.seq = event["seq"]
            if name == kind and matches(event):
                return event

    def waiting(self):
        return bool(self.data) or bool(select.select([self.sock], [], [], 0.2)[0])


def run(private):
    with tempfile.TemporaryDirectory(prefix="clint-queries-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(automation="true" if private else "false"),
                                           env_extra={"REDIWM_IPC_AUTOMATION": "1" if private else "0"})
        clients = []
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                check_capabilities(ipc, private)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                for name in ("query-a", "plain-b"):
                    clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name], env=env))
                windows = wait_for(lambda: (w if len(w := {row["app_id"]: row for row in ipc.get_windows()}) == 2 else None), "windows did not map")

                rows = {row["app_id"]: row for row in raw(ipc, "get_processes")["Ok"]["Processes"]["processes"]}
                for name, client in zip(("query-a", "plain-b"), clients):
                    assert rows[name]["pid"] == client.pid and rows[name]["running"], rows
                    assert rows[name]["window_ids"] == [windows[name]["id"]] and rows[name]["rss_bytes"] > 0, rows

                rules = raw(ipc, "get_window_rules", {"id": windows["query-a"]["id"]})["Ok"]["WindowRules"]
                assert rules["matched_rules"] == [2] and rules["live"]["floating"] is True, rules
                # Clint draws every window opaque, so it does not claim the rule.
                assert rules["live"].get("opacity") is None, rules
                none = raw(ipc, "get_window_rules", {"id": windows["plain-b"]["id"]})["Ok"]["WindowRules"]
                assert none["matched_rules"] == [] and none["live"].get("floating") is None, none
                assert raw(ipc, "get_window_rules", {"id": 99999})["Err"] == "UnknownWindow: 99999"
                preview = raw(ipc, "match_window_rules", {"app_id": "someone-else"})["Ok"]["MatchWindowRules"]
                assert preview["matched_rules"] == [1] and preview["open"]["width"] == 10, preview
                assert raw(ipc, "match_window_rules", {"backend": "gem"})["Err"] == "InvalidBackend"

                # Without a sound server the commands are neither listed nor taken.
                assert raw(ipc, "toggle_mute")["Err"] == "Unsupported"
                check_window_commands(ipc, windows)
                check_waits_and_geometry(ipc, tmp, env, windows, private)
                check_events(ipc, tmp, env, windows)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            for client in clients:
                client.kill()
                client.wait()
            stop_process(compositor)
            log.close()
    print(f"PASS: capabilities, rules and processes, {'private test session' if private else 'as an ordinary session'}")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    for private in (False, True):
        run(private)
