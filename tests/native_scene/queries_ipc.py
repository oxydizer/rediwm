#!/usr/bin/env python3
"""Clint's ordinary IPC queries: capabilities that are true, window rules, and
the processes behind windows. Private simulated KMS, no host session."""
import json
import os
from pathlib import Path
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
    for command in ("get_scene_tree", "get_text_input", "get_client_tree", "get_idle_state", "get_night_light", "get_services",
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
    do("close_window", id=b)
    wait_for(lambda: all(row["id"] != b for row in ipc.get_windows()), "close")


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
