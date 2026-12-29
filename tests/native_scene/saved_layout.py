#!/usr/bin/env python3
"""save_layout and restore_layout in Clint, with Classic's files.
Private simulated KMS, no host session."""
import json
import os
from pathlib import Path
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
import layout_undo
from layout_undo import Desk

BINDS = """
"super+f6" = "save_layout desk"
"super+f7" = "restore_layout desk"
"super+f8" = "restore_layout broken"
"super+f9" = "restore_layout absent"
"super+f10" = "restore_layout odd"
"""
CONFIG = f"{layout_undo.CONFIG}[keybinds]{BINDS}[keybinds.workspace]{BINDS}"
SAVE, RESTORE, BROKEN, ABSENT, ODD = 64, 65, 66, 67, 68


def press(ipc, code):
    for key, pressed in ((125, True), (code, True), (code, False), (125, False)):
        try:
            ipc.key(key, pressed)
        except IPCError as error:
            # Clint lets go of an injected key itself when the focus moves.
            assert not pressed and str(error) == "KeyNotHeld", error


def save(desk, path):
    path.unlink(missing_ok=True)
    press(desk.ipc, SAVE)
    wait_for(path.exists, "the layout was not saved")
    assert path.stat().st_mode & 0o777 == 0o600 and [entry.name for entry in path.parent.iterdir() if entry.suffix == ".tmp"] == []
    return path.read_text()


def shown(desk, rows):
    """Clint lays a hidden workspace out when it is next shown: no box for it."""
    here = desk.workspace()
    return {wid: row if row["workspace_id"] == here else {key: row[key] for key in ("placement", "workspace_id", "floating_override")} for wid, row in rows.items()}


def restored(desk, expected, what):
    press(desk.ipc, RESTORE)
    deadline = time.monotonic() + 8
    while shown(desk, now := desk.settle()) != shown(desk, expected):
        assert time.monotonic() < deadline, (what, expected, now)
    return now


def ignored(desk, code, what):
    before = desk.settle()
    press(desk.ipc, code)
    time.sleep(0.5)
    assert desk.settle() == before, what


def tiling(desk, folder):
    ipc = desk.ipc
    a, b, d, e = (desk.open(name) for name in ("saved-a", "saved-b", "saved-c", "saved-e"))
    desk.do("tiling_action", id=a, action="swap_right")
    desk.do("tiling_action", id=b, action="resize_split_right")
    desk.do("tiling_action", id=d, action="toggle_floating")
    desk.do("set_window_size", id=d, width=300, height=200)
    desk.do("move_window_to", id=d, x=150, y=140)
    desk.do("move_to_workspace", id=e, workspace=2)
    desk.do("switch_workspace", workspace=1)
    ipc.focus_window(b)
    saved = desk.settle()
    content = save(desk, folder / "desk.toml")
    data = json.loads(content)
    # App names are what it is matched by; what the windows show is not kept.
    assert all(row["title"] == "" for row in data["windows"]) and len(data["windows"]) == 4, data
    assert data["version"] == 3 and len(data["workspaces"][0]["nodes"]) == 3, data

    desk.do("tiling_action", id=a, action="toggle_split")
    desk.do("tiling_action", id=b, action="toggle_floating")
    desk.do("move_window_to", id=d, x=20, y=60)
    desk.do("move_to_workspace", id=a, workspace=2)
    restored(desk, saved, "everything returns")
    assert ipc.get_focused_window()["id"] == b
    # Nothing from before the restore is left to undo.
    assert shown(desk, desk.undo()) == shown(desk, saved)
    # The other workspace has its window alone again.
    assert desk.do("switch_workspace", workspace=2)[e] == saved[e]
    desk.do("switch_workspace", workspace=1)
    desk.do("maximize_window", id=b)
    restored(desk, saved, "a maximized window returns to its tile")

    # Refused whole: a file that is damaged, missing, or has impossible values.
    (folder / "broken.toml").write_text(content[: len(content) // 2])
    data["workspaces"][0]["nodes"][0]["ratio"] = 7
    (folder / "odd.toml").write_text(json.dumps(data))
    desk.do("tiling_action", id=a, action="toggle_split")
    for code, what in ((BROKEN, "damaged"), (ABSENT, "missing"), (ODD, "impossible")):
        ignored(desk, code, what)

    # Without one of its windows the other takes the tile, and an app that was
    # not saved is let in.
    desk.clients[a].kill()
    ipc.wait_for("window_closed", window_id=a)
    new = desk.open("saved-new")
    desk.do("move_window_to", id=d, x=20, y=60)
    press(ipc, RESTORE)
    wait_for(lambda: desk.settle()[d] == saved[d], "the floating window returned")
    now = desk.settle()
    assert set(now) == {b, d, e, new} and now[e]["workspace_id"] == 2, now
    assert now[b]["placement"] == now[new]["placement"] == "automatic", now

    # Save right after restore: it stores the restored layout, not the one before.
    desk.do("move_window_to", id=d, x=31, y=61)
    (folder / "desk.toml").write_text(content)
    for code in (RESTORE, SAVE):
        press(ipc, code)
    wait_for(lambda: (folder / "desk.toml").read_text() != content, "saved after the restore")
    row = next(row for row in json.loads((folder / "desk.toml").read_text())["windows"] if row["app_id"] == "saved-c")
    assert (row["geometry"]["x"], row["geometry"]["y"]) == (150, 140), row


def stacking(desk, folder):
    ipc = desk.ipc
    a, b = desk.open("saved-a"), desk.open("saved-b")
    desk.do("move_window_to", id=a, x=70, y=90)
    desk.do("move_window_to", id=b, x=200, y=160)
    saved = desk.settle()
    content = save(desk, folder / "desk.toml")
    assert content.count("[[window]]") == 2 and "title" not in content, content
    desk.do("move_window_to", id=a, x=140, y=60)
    desk.do("move_window_to", id=b, x=10, y=70)
    restored(desk, saved, "places return")
    # A window the user has maximized keeps that.
    desk.do("maximize_window", id=a)
    ignored(desk, RESTORE, "maximized")
    ipc.action("set_desktop_mode", {"mode": "tiling", "persist": False})
    ignored(desk, RESTORE, "places in a tiling desktop")


def run(mode, scenario):
    with tempfile.TemporaryDirectory(prefix="clint-saved-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(mode=mode), env_extra={"REDIWM_IPC_AUTOMATION": "1"})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Desk(ipc, tmp)
                scenario(desk, tmp / "layouts")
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
    print(f"PASS: saved layouts, {mode} desktop")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run("tiling", tiling)
    run("classic", stacking)
