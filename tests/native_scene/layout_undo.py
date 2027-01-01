#!/usr/bin/env python3
"""Super+Z in Clint: one step back for layout changes, by key, IPC and pointer.
Private simulated KMS, no host session."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name

CONFIG = """[ipc]
automation = true
[compositor]
desktop_mode = "{mode}"
xwayland = false
"""
KEYS = ("x", "y", "width", "height", "placement", "workspace_id", "floating_override", "is_maximized", "is_minimized")


class Desk:
    def __init__(self, ipc, tmp):
        self.ipc, self.tmp, self.clients = ipc, tmp, {}

    def open(self, name):
        env = dict(os.environ, XDG_RUNTIME_DIR=str(self.tmp), WAYLAND_DISPLAY=wayland_display_name(self.tmp))
        client = subprocess.Popen([str(self.tmp / "client"), "--app-id", name, "--title", name], env=env)
        self.ipc.wait_for("window_mapped", app_id=name)
        wid = next(row["id"] for row in self.ipc.get_windows() if row["app_id"] == name)
        self.clients[wid] = client
        self.settle()
        return wid

    def settle(self):
        """The windows, once two looks in a row agree."""
        last = None
        for _ in range(100):
            for row in self.ipc.get_windows():
                if not row["is_minimized"] and row["workspace_id"] == self.workspace():
                    self.ipc.wait_for("window_geometry_settled", window_id=row["id"])
            now = {row["id"]: {key: row.get(key) for key in KEYS} for row in self.ipc.get_windows()}
            if now == last:
                return now
            last = now
            time.sleep(0.03)
        raise AssertionError(f"never settled: {last}")

    def workspace(self):
        return next((row["id"] for row in self.ipc.query("workspaces") if row["is_visible"]), 1)

    def do(self, command, **params):
        self.ipc.action(command, params)
        return self.settle()

    def undo(self, by_key=False):
        if by_key:
            for code, pressed in ((125, True), (44, True), (44, False), (125, False)):
                self.ipc.key(code, pressed)
        else:
            self.ipc.action("undo", {})
        return self.settle()

    def back(self, what, change, by_key=False):
        """`change` changes something, one undo restores all, another nothing."""
        before = self.settle()
        after = change()
        assert after != before, f"{what} did nothing"
        undone = self.undo(by_key)
        assert undone == before, (what, before, after, undone)
        assert self.undo() == before, f"{what}: a second undo changed something"


def drag(ipc, start, end):
    ipc.action("move_cursor", {"x": start[0], "y": start[1]})
    ipc.action("key", {"keycode": 125, "pressed": True})
    ipc.action("pointer_button", {"button": 272, "pressed": True})
    for step in range(1, 5):
        ipc.action("move_cursor", {"x": start[0] + (end[0] - start[0]) * step // 4, "y": start[1] + (end[1] - start[1]) * step // 4})
    ipc.action("pointer_button", {"button": 272, "pressed": False})
    ipc.action("key", {"keycode": 125, "pressed": False})


def middle(row):
    return row["x"] + row["width"] // 2, row["y"] + row["height"] // 2


def tiling(desk):
    ipc = desk.ipc
    a, b, d = desk.open("undo-a"), desk.open("undo-b"), desk.open("undo-c")
    assert all(row["placement"] == "automatic" for row in desk.settle().values())
    desk.back("swap", lambda: desk.do("tiling_action", id=a, action="swap_right"), by_key=True)
    desk.back("rotate", lambda: desk.do("tiling_action", id=b, action="toggle_split"))
    desk.back("divider", lambda: desk.do("tiling_action", id=a, action="resize_split_right"))
    desk.back("float", lambda: desk.do("tiling_action", id=b, action="toggle_floating"))
    desk.back("workspace floating", lambda: desk.do("set_workspace_layout", workspace=1, layout="floating"))
    desk.back("size", lambda: desk.do("set_window_size", id=b, width=333, height=222))
    desk.back("move out of the tiles", lambda: desk.do("move_window_to", id=b, x=90, y=70))

    # Moved to another workspace and followed there: undo returns both.
    ipc.focus_window(a)
    desk.back("workspace transfer", lambda: desk.do("move_to_workspace", id=a, workspace=2))
    assert desk.workspace() == 1 and ipc.get_focused_window()["id"] == a

    # A floating window moved and dragged: each is one step.
    desk.do("tiling_action", id=b, action="toggle_floating")
    desk.back("floating move", lambda: desk.do("move_window_to", id=b, x=120, y=99))

    def pull():
        ipc.focus_window(b)
        x, y = middle(desk.settle()[b])
        drag(ipc, (x, y), (x + 80, y + 40))
        return desk.settle()
    desk.back("floating drag", pull)
    desk.do("tiling_action", id=b, action="toggle_floating")

    # Refused commands and no-ops keep the older step.
    before = desk.settle()
    desk.do("tiling_action", id=a, action="swap_right")
    changed = desk.settle()
    desk.do("set_workspace_layout", workspace=1, layout="default")
    assert desk.settle() == changed and desk.undo() == before

    # A window that closed since is left out, and the rest still return.
    desk.do("tiling_action", id=a, action="resize_split_right")
    wide = desk.settle()[a]["width"]
    desk.clients[d].kill()
    ipc.wait_for("window_closed", window_id=d)
    assert desk.undo()[a]["width"] != wide and set(desk.settle()) == {a, b}

    # A maximized window stays so; what is under it is restored.
    before = desk.settle()
    desk.do("tiling_action", id=a, action="toggle_split")
    desk.do("maximize_window", id=a)
    assert desk.undo()[a]["is_maximized"]
    assert desk.do("restore_window", id=a) == before

    # Another desktop mode starts afresh.
    desk.do("tiling_action", id=a, action="toggle_split")
    ipc.action("set_desktop_mode", {"mode": "classic", "persist": False})
    ipc.action("set_desktop_mode", {"mode": "tiling", "persist": False})
    kept = desk.settle()
    assert desk.undo() == kept


def stacking(desk):
    ipc = desk.ipc
    a, b = desk.open("undo-a"), desk.open("undo-b")
    desk.do("move_window_to", id=a, x=60, y=80)
    before = desk.settle()
    assert desk.undo() == before, "as in Classic, a stacking desktop records drags, not commands"
    ipc.focus_window(a)

    def pull():
        x, y = middle(desk.settle()[a])
        drag(ipc, (x, y), (x + 200, y + 60))
        return desk.settle()
    desk.back("drag", pull, by_key=True)
    pull()
    desk.clients[a].kill()
    ipc.wait_for("window_closed", window_id=a)
    left = desk.settle()
    assert desk.undo() == left and set(left) == {b}


def run(mode, scenario):
    with tempfile.TemporaryDirectory(prefix="clint-undo-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(mode=mode), env_extra={"REDIWM_IPC_AUTOMATION": "1"})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Desk(ipc, tmp)
                scenario(desk)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-2000:])
            raise
        finally:
            for client in desk.clients.values() if desk else ():
                client.kill()
                client.wait()
            stop_process(compositor)
            log.close()
    print(f"PASS: layout undo, {mode} desktop")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run("tiling", tiling)
    run("classic", stacking)
