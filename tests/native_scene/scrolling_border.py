#!/usr/bin/env python3
"""First-click Border commands on a private Clint scrolling session."""
import os
from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client
from ipc_client import IPCClient, spawn_compositor, stop_process
from layout_undo import Desk
from native_scene.scrolling import CONFIG, order

CONFIG = CONFIG.replace('xwayland = false', 'xwayland = false\nwindow_controls = "border"\nother_app_chrome = "always"')


def click(desk, wid, slot):
    ipc = desk.ipc
    ipc.focus_window(wid)
    desk.settle()
    frame = ipc.get_window_debug(wid)
    box = frame["chrome_box"]
    depth = frame["frame_border"]
    assert frame["decoration_mode"] == "server" and depth >= 4, frame
    # Middle of the painted side or its bottom-quarter L segment, safely
    # away from the rounded actual corner, titlebar and divider reach.
    x = box["x"] + (box["width"] - max(2, depth // 2) if slot.endswith("right") else max(2, depth // 2))
    y = box["y"] + box["height"] * (7 if slot.startswith("bottom") else 1 if slot.startswith("top") else 4) // 8
    output = ipc.get_outputs()[0]
    assert output["x"] <= x < output["x"] + output["logical_width"]
    assert output["y"] <= y < output["y"] + output["logical_height"]
    ipc.move_cursor(x, y)
    ipc.pointer_button(272, True)
    ipc.pointer_button(272, False)
    return desk.settle()


def check(desk):
    a, b, c = (desk.open(name) for name in ("rim-a", "rim-b", "rim-c"))
    ids = (a, b, c)
    desk.ipc.focus_window(a)
    before = desk.settle()
    assert order(before, ids) == list(ids)
    after = click(desk, a, "right")
    assert order(after, ids) == [b, a, c], after
    assert all(after[wid]["placement"] == "automatic" for wid in ids)
    assert desk.undo() == before

    joined = click(desk, a, "bottom_right")
    assert joined[a]["x"] == joined[b]["x"] and joined[a]["y"] > joined[b]["y"], joined
    assert all(joined[wid]["placement"] == "automatic" for wid in ids)
    assert desk.undo() == before

    desk.do("tiling_action", id=c, action="consume_left")
    desk.ipc.focus_window(a)
    stacked = desk.settle()
    assert stacked[b]["x"] == stacked[c]["x"] and stacked[b]["y"] < stacked[c]["y"], stacked
    exchanged = click(desk, a, "bottom_right")
    assert exchanged[a]["x"] == exchanged[b]["x"] > exchanged[c]["x"], exchanged
    assert exchanged[a]["y"] > exchanged[b]["y"], exchanged
    assert all(exchanged[wid]["placement"] == "automatic" for wid in ids)
    desk.ipc.focus_window(c)
    end = desk.settle()
    assert click(desk, c, "top_left") == end, "unavailable corner became a manual snap"


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    with tempfile.TemporaryDirectory(prefix="clint-strip-border-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG, env_extra={"REDIWM_IPC_AUTOMATION": "1"})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Desk(ipc, tmp)
                check(desk)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-4000:])
            raise
        finally:
            for client in desk.clients.values() if desk else ():
                client.kill()
                client.wait()
            stop_process(compositor)
    print("PASS: Scrolling Border side, lone corner, occupied corner, unavailable and undo")
