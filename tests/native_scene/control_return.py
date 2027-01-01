#!/usr/bin/env python3
"""Taking a Border control back in Clint, by Undo and by the same control
again. Real button events from the private libinput fixture, simulated KMS."""
import os
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from native_scene.chrome_parity import Chrome, GREEN, LEFT, RED, run
from tab_groups import compile_client
from wayland_test_socket import wayland_display_name


def corner(desk: Chrome, wid, slot):
    """Inside a corner segment, on the vertical rim."""
    x, y, w, h = desk.frame(wid)
    depth = desk.ipc.get_window_debug(wid)["frame_border"] // 2
    return (x + w - 1 - depth if slot.endswith("right") else x + depth, y + h * (7 if slot.startswith("bottom") else 1) // 8)


def undo(desk: Chrome):
    """One control is one step for Undo, from and to every layout."""
    a, b = desk.window("undo-a", RED, 100, 120), desk.window("undo-b", GREEN, 700, 200)
    first = desk.settle()

    def click(slot):
        time.sleep(0.65)  # two controls within 600 ms are one step, as in Classic
        after = desk.click(*desk.rim(a, slot))
        assert desk.focused() == b, "a control moved the focus"
        return after

    tiled = click("left")
    assert tiled[a]["placement"] == "manual"
    assert desk.undo() == first, "a snap is undone"
    assert desk.undo() == first, "in one step"
    maximized = click("top")
    assert maximized[a]["is_maximized"]
    assert desk.undo() == first, "a maximize is undone"
    click("top")
    snapped = click("right")
    assert snapped[a]["placement"] == "manual" and not snapped[a]["is_maximized"]
    assert desk.undo() == maximized, "back to the maximize it was snapped from"
    assert click("top") == snapped, "which then came from that tile, as in Classic"
    assert click("right") == first
    assert click("left") == tiled
    click("top")
    assert desk.undo() == tiled, "back to the tile it was maximized from"
    assert click("left") == first, "which still knows where the window floated"


def again(desk: Chrome):
    """The same segment again takes a strip snap back: a quarter returns to
    the column it left, a window that came from floating floats again."""
    a, b, c = (desk.on(desk.screen, f"again-{name}", color) for name, color in (("a", RED), ("b", GREEN), ("c", RED)))

    def settle():
        """Without the choice to tile, which a control leaves on a window."""
        return {wid: {**row, "floating_override": None} for wid, row in desk.settle().items()}

    # A width of its own, which the return keeps.
    desk.ipc.focus_window(a)
    first = settle()
    desk.do("tiling_action", id=a, action="cycle_column_width")
    wide = settle()
    assert wide[a]["width"] > first[a]["width"], (first[a], wide[a])
    held = desk.focused()

    def click(slot, wid=a):
        desk.click(*corner(desk, wid, slot))
        after = settle()
        assert desk.focused() == held, f"{slot} moved the focus"
        return after

    joined = click("bottom_right")
    assert joined[a]["x"] == joined[b]["x"] and joined[a]["y"] > joined[b]["y"], joined
    assert click("bottom_right") == wide, "the corner again: its own column and width"
    assert desk.undo() and settle() == joined, "which Undo takes back"
    assert click("bottom_right") == wide, "with what the corner remembers"
    # Undo of the join forgets it: the corner joins again.
    assert click("bottom_right") == joined
    assert desk.undo() and settle() == wide
    assert click("bottom_right") == joined

    # A press that travels off its segment changes nothing.
    desk.point(*corner(desk, a, "bottom_right"))
    desk.send("b", LEFT, 1)
    for _ in range(4):
        desk.send("m", 0, -40)
    desk.send("b", LEFT, 0)
    assert settle() == joined, "a canceled press changed the layout"

    # Moved out of that stack: the corner has nothing to return from.
    desk.do("tiling_action", id=a, action="consume_right")
    out = settle()
    assert out[a]["x"] != out[b]["x"], out
    desk.ipc.focus_window(a)
    out = settle()
    assert click("bottom_right") == out, "a stale corner ran another command"

    # Its partner is gone: refused as well.
    desk.clients[b].kill()
    while any(row["id"] == b for row in desk.ipc.get_windows()):
        time.sleep(0.02)
    left = settle()
    assert click("bottom_right") == left, "a return without its partner"

    # A side trades whole columns, there and back; it remembers nothing.
    right = "right" if left[a]["x"] < left[c]["x"] else "left"
    traded = click(right)
    assert (traded[a]["x"] < traded[c]["x"]) != (left[a]["x"] < left[c]["x"]), (left, traded)


def stale(desk: Chrome):
    """A window that left its corner another way does not return from it: the
    corner is an ordinary one again, which joins the column on its right."""
    a, b, c, d = (desk.on(desk.screen, f"stale-{name}", color) for name, color in zip("abcd", (RED, GREEN) * 2))
    desk.ipc.focus_window(a)
    desk.settle()

    def corners(what, with_, wid=a):
        after = desk.click(*corner(desk, wid, "bottom_right"))
        assert after[wid]["x"] == after[with_]["x"] and after[wid]["y"] > after[with_]["y"], (what, wid, with_, after)
        return after

    corners("joined", b)
    x, y, w, h = desk.frame(b)
    after = desk.move(a, x + 15, y + h // 2, desk.screen)
    assert after[a]["x"] < after[b]["x"], after
    corners("dragged out", b)

    desk.do("move_to_workspace", id=a, workspace=2)
    desk.do("move_to_workspace", id=a, workspace=1)
    rows = desk.settle()
    assert rows[a]["x"] == rows[b]["x"], "it keeps its place in the strip"
    corners("moved to another workspace and back", c)

    desk.do("minimize_window", id=a)
    desk.ipc.focus_window(a)
    rows = desk.settle()
    assert rows[a]["x"] == rows[c]["x"], rows
    corners("minimized and restored", d)


def tabs(desk: Chrome):
    """A tab in front of the window has its place, not its past."""
    compile_client(desk.tmp)
    env = dict(os.environ, XDG_RUNTIME_DIR=str(desk.tmp), WAYLAND_DISPLAY=wayland_display_name(desk.tmp))

    def tabbed(name):
        client = subprocess.Popen([str(desk.tmp / "tabs-client"), name, "5"], env=env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
        desk.ipc.wait_for("window_mapped", app_id=name)
        wid = next(row["id"] for row in desk.ipc.get_windows() if row["app_id"] == name)
        desk.clients[wid] = client
        client.stdin.write(f"publish {name}\n")
        client.stdin.flush()
        desk.settle()
        return wid

    a, b, c = tabbed("tabs-a"), desk.on(desk.screen, "tabs-b", GREEN), tabbed("tabs-c")
    desk.ipc.focus_window(a)
    desk.settle()
    joined = desk.click(*corner(desk, a, "bottom_right"))
    assert joined[a]["x"] == joined[b]["x"] and joined[a]["y"] > joined[b]["y"], joined
    desk.do("tab_group_join", id=c, into=a)
    desk.ipc.focus_window(c)
    before = desk.settle()
    assert before[c]["x"] == before[b]["x"] and before[a]["is_minimized"], before
    assert desk.click(*corner(desk, c, "bottom_right")) == before, "a tab took back the snap of another"


def floats(desk: Chrome):
    """Into the strip from floating by a side, and out by the same side."""
    a, b = desk.on(desk.screen, "float-a", RED), desk.on(desk.screen, "float-b", GREEN)
    desk.settle()
    desk.do("move_window_to", id=b, x=500, y=200)
    floating = desk.settle()
    assert floating[b]["placement"] == "floating", floating[b]
    held = desk.focused()
    snapped = desk.click(*desk.rim(b, "left"))
    assert snapped[b]["placement"] == "automatic" and snapped[b]["x"] < snapped[a]["x"], snapped
    assert desk.click(*desk.rim(b, "left")) == floating, "the same side floats it where it was"
    assert desk.focused() == held
    assert desk.undo() == snapped, "one step"


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    for case in [(undo,), (again, "scrolling"), (stale, "scrolling"), (tabs, "scrolling"), (floats, "scrolling")]:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            run(*case)
