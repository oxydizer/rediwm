#!/usr/bin/env python3
"""Private Clint fixture: exact window-mode and numbered-workspace IPC."""
from pathlib import Path
import os
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from xwayland_support import wayland_display_name


def expect_error(call, expected):
    try:
        call()
    except IPCError as error:
        assert str(error) == expected, error
    else:
        raise AssertionError(f"expected {expected}")


def row(ipc, wid):
    return next(window for window in ipc.get_windows() if window["id"] == wid)


def settled(ipc, wid):
    assert ipc.wait_for("window_geometry_settled", window_id=wid)["condition"] == "window_geometry_settled"


def check_modes(ipc, ids, clients, logs):
    a, b = ids
    ipc.focus_window(b)
    assert ipc.wait_for("window_focused", window_id=b)["condition"] == "window_focused"
    settled(ipc, a)
    settled(ipc, b)
    old = ipc.get_window_debug(a)
    other = ipc.get_window_debug(b)["client_box"]

    def command(text):
        clients[0].stdin.write(text + "\n")
        clients[0].stdin.flush()

    # A real XDG client withholds its acknowledgment and buffer commit.
    # A request may change desired mode but must not apply new geometry.
    command("hold")
    wait_for(lambda: "holding" in logs[0].read_text(), "fixture holding configure")
    ipc.action("maximize_window", {"id": a})
    wait_for(lambda: "configure held" in logs[0].read_text(), "maximize configure reached client")
    pending = ipc.get_window_debug(a)
    assert pending["configure_serial"] != old["configure_serial"], pending
    assert pending["ack_serial"] == old["ack_serial"], pending
    assert pending["client_box"] == old["client_box"], pending
    assert ipc.get_focused_window()["id"] == b
    ipc.action("maximize_window", {"id": a})
    assert ipc.get_window_debug(a)["configure_serial"] == pending["configure_serial"]
    command("release")
    settled(ipc, a)
    maximized = ipc.get_window_debug(a)
    assert maximized["maximized"] and maximized["client_box"] != old["client_box"], maximized
    assert maximized["ack_serial"] == maximized["configure_serial"], maximized
    assert ipc.get_window_debug(b)["client_box"] == other

    ipc.action("restore_window", {"id": a})
    settled(ipc, a)
    assert not row(ipc, a)["is_maximized"]
    assert ipc.get_window_debug(a)["client_box"] == old["client_box"]
    ipc.action("fullscreen_window", {"id": a})
    settled(ipc, a)
    assert row(ipc, a)["placement"] == "fullscreen"
    ipc.action("fullscreen_window", {"id": a})
    settled(ipc, a)
    assert row(ipc, a)["placement"] == "floating"
    ipc.action("fullscreen_window", {"id": a})
    settled(ipc, a)
    ipc.action("restore_window", {"id": a})
    settled(ipc, a)
    assert row(ipc, a)["placement"] == "floating"
    ipc.action("minimize_window", {"id": a})
    wait_for(lambda: row(ipc, a)["is_minimized"], "exact window minimized")
    assert not row(ipc, b)["is_minimized"]
    ipc.action("restore_window", {"id": a})
    assert ipc.wait_for("window_focused", window_id=a)["condition"] == "window_focused"
    assert not row(ipc, a)["is_minimized"]

    for action in ("minimize_window", "restore_window", "maximize_window", "fullscreen_window"):
        expect_error(lambda: ipc.action(action, {"id": 0}), "UnknownWindow")
    expect_error(lambda: ipc.action("switch_workspace", {"workspace": 2}), "WorkspaceModeRequired")
    print("PASS: exact native mode requests; withheld configure ACK, idempotent maximize, restore/fullscreen, minimize")


def check_workspaces(ipc, ids):
    a, b = ids
    ipc.action("switch_workspace", {"workspace": 1})
    for wid in ids:
        settled(ipc, wid)
    wait_for(lambda: all(row(ipc, wid)["placement"] == "automatic" for wid in ids),
             "native automatic split placement")
    before = ipc.get_window_debug(a)["client_box"]
    ipc.action("tiling_action", {"id": a, "action": "toggle_split"})
    wait_for(lambda: ipc.get_window_debug(a)["client_box"] != before, "actual split rotation applied")
    settled(ipc, a)
    ipc.action("tiling_action", {"id": a, "action": "toggle_floating"})
    wait_for(lambda: row(ipc, a)["placement"] == "floating", "only requested target floats")
    settled(ipc, a)
    assert row(ipc, b)["placement"] == "automatic"
    ipc.action("tiling_action", {"id": a, "action": "toggle_floating"})
    wait_for(lambda: row(ipc, a)["placement"] == "automatic", "requested target rejoins split")

    def workspace(wid):
        return next(slot for slot in ipc.get_workspaces() if slot["id"] == wid)

    ipc.action("set_workspace_layout", {"workspace": 2, "layout": "floating"})
    assert workspace(2)["layout"] == "floating"
    ipc.focus_window(b)
    assert ipc.wait_for("window_focused", window_id=b)["condition"] == "window_focused"
    # Move the nonfocused A. Classic IPC selects the destination; it must
    # not move B by routing the action through the shortcut selection.
    ipc.action("move_to_workspace", {"id": a, "workspace": 2})
    assert ipc.wait_for("window_focused", window_id=a)["condition"] == "window_focused"
    assert row(ipc, a)["workspace_id"] == 2 and row(ipc, b)["workspace_id"] == 1
    assert workspace(2)["is_focused"] and not workspace(1)["is_focused"]
    ipc.action("switch_workspace", {"workspace": 1})
    assert ipc.wait_for("window_focused", window_id=b)["condition"] == "window_focused"
    # The mapped hidden window is a real ID, but native minimize needs a
    # visible scene root. Refuse rather than pretend that it was minimized.
    expect_error(lambda: ipc.action("minimize_window", {"id": a}), "WindowUnavailable")
    assert not row(ipc, a)["is_minimized"]
    # Explicit ID may refer to a hidden window; preserve the exact mapping.
    ipc.action("move_to_workspace", {"id": a, "workspace": 1})
    assert ipc.wait_for("window_focused", window_id=a)["condition"] == "window_focused"
    assert all(row(ipc, wid)["workspace_id"] == 1 for wid in ids)
    ipc.action("set_workspace_layout", {"workspace": 1, "layout": "floating"})
    wait_for(lambda: all(row(ipc, wid)["placement"] == "floating" for wid in ids), "floating workspace committed")
    ipc.action("set_workspace_layout", {"workspace": 1, "layout": "default"})
    wait_for(lambda: all(row(ipc, wid)["placement"] == "automatic" for wid in ids), "default native split restored")
    expect_error(lambda: ipc.action("move_to_workspace", {"id": 0, "workspace": 2}), "UnknownWindow")
    expect_error(lambda: ipc.action("tiling_action", {"id": a, "action": "consume_left"}), "Unsupported")
    expect_error(lambda: ipc.action("tiling_action", {"id": a, "action": "always_float_app"}), "Unsupported")
    expect_error(lambda: ipc.action("set_workspace_layout", {"workspace": 1, "layout": "scrolling"}), "Unsupported")
    assert all(row(ipc, wid)["workspace_id"] == 1 for wid in ids)
    print("PASS: actual split/floating, exact nonfocused/hidden transfer, destination focus and unsupported scrolling refusal")


def check_temporary_layout(ipc, ids, tmp):
    config_path = tmp / "rediwm-config.toml"
    original = config_path.read_bytes()

    def state():
        return ipc.request(raw_cmd={"version": 1, "command": "get_settings_state"})

    def slot():
        return next(workspace for workspace in ipc.get_workspaces() if workspace["id"] == 1)

    def separated_gap():
        a, b = (ipc.get_window_debug(wid)["chrome_box"] for wid in ids)
        x = max(a["x"], b["x"]) - min(a["x"] + a["width"], b["x"] + b["width"])
        y = max(a["y"], b["y"]) - min(a["y"] + a["height"], b["y"] + b["height"])
        return max(x, y)

    def set_live(command, args):
        # A real saved reload may be finishing when this private session starts.
        # Retry only its explicit pre-mutation Busy refusal.
        def apply():
            try:
                ipc.action(command, args)
                return True
            except IPCError as error:
                if str(error) == "Busy":
                    return False
                raise
        wait_for(apply, f"temporary {command} did not become idle")

    for mode in ("canvas", "scrolling"):
        expect_error(lambda: ipc.action("set_desktop_mode", {"mode": mode, "persist": False}), "Unsupported")
    expect_error(lambda: ipc.action("set_desktop_mode", {"mode": "tiling"}), "Unsupported")
    expect_error(lambda: ipc.action("set_window_gap", {"gap": 24}), "Unsupported")
    assert config_path.read_bytes() == original

    set_live("set_desktop_mode", {"mode": "tiling", "persist": False})
    wait_for(lambda: all(row(ipc, wid)["placement"] == "automatic" for wid in ids), "live native split entered")
    for wid in ids:
        settled(ipc, wid)
    assert state()["temporary_mode"] == "tiling"
    set_live("set_window_gap", {"gap": 24, "persist": False})
    wait_for(lambda: separated_gap() == 24, "actual applied split gap is 24 logical pixels")
    for wid in ids:
        settled(ipc, wid)
    assert slot()["window_gap"] == 24
    set_live("set_window_gap", {"gap": 0, "persist": False})
    wait_for(lambda: separated_gap() == 0, "actual applied split gap is zero")
    assert slot()["window_gap"] == 0
    set_live("set_desktop_mode", {"mode": "classic", "persist": False})
    wait_for(lambda: all(row(ipc, wid)["placement"] == "floating" for wid in ids), "live native stacking restored")
    for wid in ids:
        settled(ipc, wid)
    assert state().get("temporary_mode") is None
    assert config_path.read_bytes() == original
    print("PASS: temporary classic/tiling and logical gap change, real applied geometry, saved file untouched")


def run(mode):
    with tempfile.TemporaryDirectory(prefix="clint-ipc-window-actions-") as directory:
        tmp = Path(directory)
        process, log = spawn_compositor(tmp, outputs="1", renderer="pixman",
                                       config_content=f'[compositor]\nxwayland = false\ndesktop_mode = "{mode}"\n')
        clients, logs = [], []
        try:
            assert wayland_display_name(tmp) == "native-ipc-suite"
            build_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY="native-ipc-suite",
                       REDIWM_TEST_COMMANDS="1")
            env.pop("DISPLAY", None)
            with IPCClient(tmp, timeout=15) as ipc:
                ids = []
                for name in ("ipc-window-action-a", "ipc-window-action-b"):
                    path = tmp / (name + ".log")
                    with path.open("w") as out:
                        client = subprocess.Popen([str(tmp / "client"), "--app-id", name, "--title", name],
                                                  env=env, text=True, stdin=subprocess.PIPE,
                                                  stdout=out, stderr=subprocess.STDOUT)
                    clients.append(client)
                    logs.append(path)
                    assert ipc.wait_for("window_mapped", app_id=name)["condition"] == "window_mapped"
                    ids.append(next(win["id"] for win in ipc.get_windows() if win["app_id"] == name))
                if mode == "classic":
                    check_modes(ipc, ids, clients, logs)
                    check_temporary_layout(ipc, ids, tmp)
                else:
                    check_workspaces(ipc, ids)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace"))
            for path in logs:
                print(path.read_text(errors="replace"))
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()
        assert process.returncode == 0, process.returncode


if __name__ == "__main__":
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint"
    for mode in ("classic", "tiling"):
        run(mode)
