#!/usr/bin/env python3
"""The Scrolling desktop in Clint: columns, focus, workspaces, windows that
leave the strip and come back, undo and saved layouts. Private simulated KMS,
one display, no host session."""
import os
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from layout_undo import Desk
from saved_layout import RESTORE, SAVE, press

BINDS = """
"super+f6" = "save_layout strip"
"super+f7" = "restore_layout strip"
"""
CONFIG = f"""[ipc]
automation = true
[compositor]
desktop_mode = "scrolling"
xwayland = false
scroll_column_width = 0.6
scroll_column_widths = [0.4, 0.6, 0.8]
[keybinds]{BINDS}[keybinds.workspace]{BINDS}"super+left" = "focus_left"
"super+right" = "focus_right"
"""
LEFT, RIGHT = 105, 106


def order(rows, ids):
    """The windows from left to right."""
    return sorted(ids, key=lambda wid: rows[wid]["x"])


def strip(desk):
    ipc = desk.ipc
    a, b, d = (desk.open(name) for name in ("strip-a", "strip-b", "strip-c"))
    ids = (a, b, d)
    rows = desk.settle()
    assert all(rows[wid]["placement"] == "automatic" for wid in ids), rows
    assert order(rows, ids) == [a, b, d], "a new window opens to the right of the selected one"
    assert all(abs(rows[wid]["width"] - rows[a]["width"]) <= 1 and rows[wid]["y"] == rows[a]["y"] and rows[wid]["height"] == rows[a]["height"] for wid in ids), rows
    screen = ipc.get_outputs()[0]["logical_width"]
    assert 0.5 * screen < rows[a]["width"] < 0.7 * screen
    assert rows[a]["x"] + rows[a]["width"] <= 0 and 0 <= rows[d]["x"] and rows[d]["x"] + rows[d]["width"] <= screen, (screen, rows)

    # Focus brings a column into view and changes no size.
    ipc.focus_window(a)
    left = desk.settle()
    assert 0 <= left[a]["x"] and left[a]["x"] + left[a]["width"] <= screen <= left[d]["x"], left
    assert [left[wid]["width"] for wid in ids] == [rows[wid]["width"] for wid in ids]

    # Arrows follow the strip, and stop at its end.
    for code, expected in ((RIGHT, b), (RIGHT, d), (RIGHT, d), (LEFT, b), (LEFT, a), (LEFT, a)):
        press(ipc, code)
        now = desk.settle()
        assert ipc.get_focused_window()["id"] == expected, (code, expected, ipc.get_focused_window())
        assert 0 <= now[expected]["x"] and now[expected]["x"] + now[expected]["width"] <= screen, now

    # Movement, width and stacking: each is one step for undo.
    desk.back("swap", lambda: desk.do("tiling_action", id=a, action="swap_right"))
    desk.back("width", lambda: desk.do("tiling_action", id=a, action="cycle_column_width"))
    desk.back("resize", lambda: desk.do("tiling_action", id=a, action="resize_split_right"))
    desk.back("stack", lambda: desk.do("tiling_action", id=b, action="consume_left"))
    assert order(desk.do("tiling_action", id=a, action="swap_right"), ids) == [b, a, d]
    desk.do("tiling_action", id=a, action="swap_left")
    stacked = desk.do("tiling_action", id=b, action="consume_left")
    assert stacked[a]["x"] == stacked[b]["x"] and stacked[a]["y"] < stacked[b]["y"], stacked
    assert stacked[a]["height"] < rows[a]["height"]
    desk.undo()

    # Floating, hidden, maximized: the others close up, and it returns to its place.
    ipc.focus_window(b)
    before = desk.settle()
    floating = desk.do("tiling_action", id=b, action="toggle_floating")
    assert floating[b]["placement"] != "automatic" and 0 <= floating[b]["x"] < screen, floating[b]
    assert floating[d]["x"] - floating[a]["x"] == before[b]["x"] - before[a]["x"], "the gap closes"
    desk.do("tiling_action", id=b, action="toggle_floating")
    ipc.focus_window(b)
    assert set(order(desk.settle(), ids)) == set(ids)
    before = desk.settle()
    hidden = desk.do("minimize_window", id=b)
    assert abs(hidden[d]["x"] - hidden[a]["x"]) < 1.5 * hidden[a]["width"], "the gap closes"
    desk.do("restore_window", id=b)
    ipc.focus_window(b)
    assert desk.settle() == before, "a restored window takes its own column"
    covered = desk.do("maximize_window", id=b)
    assert covered[b]["is_maximized"] and covered[b]["width"] >= screen - 2, covered[b]
    assert desk.do("restore_window", id=b) == before

    # A fullscreen window covers the display in its place in the strip.
    full = desk.do("fullscreen_window", id=b)
    assert full[b]["placement"] == "fullscreen" and (full[b]["x"], full[b]["width"]) == (0, screen), full[b]
    assert desk.do("fullscreen_window", id=b) == before or desk.do("restore_window", id=b) == before

    # Another workspace has a strip of its own, and this one keeps its view.
    desk.do("switch_workspace", workspace=2)
    e = desk.open("strip-e")
    f = desk.open("strip-f")
    second = desk.settle()
    assert order(second, (e, f)) == [e, f] and all(second[wid]["workspace_id"] == 2 for wid in (e, f))
    desk.do("switch_workspace", workspace=1)
    assert {wid: desk.settle()[wid] for wid in ids} == {wid: before[wid] for wid in ids}

    # One workspace may split or float instead; the other still scrolls.
    layouts = lambda: {row["id"]: row["layout"] for row in ipc.query("workspaces") if row["id"] < 3}
    assert layouts() == {1: "scrolling", 2: "scrolling"}
    split = desk.do("set_workspace_layout", workspace=1, layout="split")
    assert layouts() == {1: "split", 2: "scrolling"}
    assert all(0 <= split[wid]["x"] and split[wid]["x"] + split[wid]["width"] <= screen for wid in ids), split
    desk.do("set_workspace_layout", workspace=1, layout="default")
    assert {wid: desk.settle()[wid] for wid in ids} == {wid: before[wid] for wid in ids}, "the strip was kept"

    # A saved layout returns after another arrangement.
    press(ipc, SAVE)
    wait_for(lambda: list(desk.tmp.rglob("strip.toml")), "the layout was not saved")
    desk.do("tiling_action", id=b, action="consume_left")
    desk.do("tiling_action", id=d, action="cycle_column_width")
    assert desk.settle() != before
    press(ipc, RESTORE)
    wait_for(lambda: all(desk.settle()[wid] == before[wid] for wid in ids), "the saved strip did not return")

    # A closed window leaves no hole.
    desk.clients[b].kill()
    ipc.wait_for("window_closed", window_id=b)
    closed = desk.settle()
    assert set(closed) == {a, d, e, f}
    assert abs(closed[d]["x"] - closed[a]["x"]) < 2 * closed[a]["width"]

    # Split and back: the desktop mode moves both workspaces.
    ipc.action("set_desktop_mode", {"mode": "tiling", "persist": False})
    assert layouts() == {1: "split", 2: "split"}
    ipc.action("set_desktop_mode", {"mode": "scrolling", "persist": False})
    desk.settle()
    assert layouts() == {1: "scrolling", 2: "scrolling"}


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    with tempfile.TemporaryDirectory(prefix="clint-strip-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG, env_extra={"REDIWM_IPC_AUTOMATION": "1"})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Desk(ipc, tmp)
                strip(desk)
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
    print("PASS: scrolling desktop")
