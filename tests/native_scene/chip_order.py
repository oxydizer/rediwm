#!/usr/bin/env python3
"""Clint's taskbar chips keep Classic's order and are dragged as there. Real
button, motion and key events from the private libinput fixture, simulated KMS."""
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from native_scene.chrome_parity import Chrome, GREEN, LEFT, RED, run


def order(desk: Chrome):
    return [chip["window_id"] for chip in chips(desk)]


def chips(desk: Chrome):
    return desk.ipc.get_shell_state()["taskbars"][0]["chips"]


def middle(desk: Chrome, wid):
    box = next(chip["box"] for chip in chips(desk) if chip["window_id"] == wid)
    return box["x"] + box["width"] // 2, box["y"] + box["height"] // 2


def hold(desk: Chrome, wid):
    desk.point(*middle(desk, wid))
    desk.send("b", LEFT, 1)


def drag(desk: Chrome, wid, to, before=False, off=0):
    """Drags the chip of `wid` past that of `to`, `off` pixels off the bar."""
    x, y = middle(desk, to)
    hold(desk, wid)
    vertical = chips(desk)[0]["box"]["x"] == chips(desk)[1]["box"]["x"]
    step = -10 if before else 10
    desk.point(*((x - off, y + step) if vertical else (x + step, y - off)))
    desk.send("b", LEFT, 0)
    return desk.settle()


def windows(desk: Chrome, count):
    return [desk.window(f"chip-{name}", color, 60 + 200 * i, 120) for i, (name, color) in enumerate(zip("abcd"[:count], (RED, GREEN) * 2))]


def saved(desk: Chrome):
    a, b, c = windows(desk, 3)
    first = desk.settle()
    assert order(desk) == [a, b, c]
    assert desk.focused() == c
    # The drag moves the chip, and neither focuses nor minimizes a window.
    assert drag(desk, a, c) == first
    assert order(desk) == [b, c, a] and desk.focused() == c, order(desk)
    assert drag(desk, a, b, before=True, off=200) == first, "off the bar, still along it"
    assert order(desk) == [a, b, c] and desk.focused() == c, order(desk)
    # It follows the pointer while held, and stays where it was left.
    hold(desk, c)
    desk.point(*middle(desk, a))
    desk.point(middle(desk, a)[0] - 10, middle(desk, a)[1])
    desk.settle()
    assert order(desk) == [c, a, b], order(desk)
    desk.send("b", LEFT, 0)
    # A press that hardly moves is a click: focus, then minimize and back.
    x, y = middle(desk, a)
    assert desk.click(x, y, tremor=3) == first and desk.focused() == a
    assert desk.click(x, y)[a]["is_minimized"]
    assert not desk.click(x, y)[a]["is_minimized"] and desk.focused() == a
    # Travel within the chip is no click.
    assert desk.click(x, y, tremor=9)[a]["is_minimized"] is False
    assert order(desk) == [c, a, b], "clicks, focus and minimize keep the order"
    # A new window comes last. One that closes while held ends its drag.
    d = desk.window("chip-new", GREEN, 300, 300)
    assert order(desk) == [c, a, b, d]
    hold(desk, a)
    desk.send("m", 10, 0)
    desk.clients[a].kill()
    desk.ipc.wait_for("window_closed", window_id=a)
    held = desk.focused()
    desk.point(*middle(desk, d))
    desk.send("b", LEFT, 0)
    desk.settle()
    assert order(desk) == [c, b, d] and desk.focused() == held, order(desk)
    # Covered by a fullscreen window: the release belongs to nothing.
    hold(desk, c)
    os.environ["REDIWM_TEST_INITIAL_STATE"] = "fullscreen"
    full = desk.open("chip-full")
    del os.environ["REDIWM_TEST_INITIAL_STATE"]
    assert not desk.ipc.get_shell_state()["taskbars"], "the taskbar still shows"
    desk.send("b", LEFT, 0)
    desk.settle()
    assert desk.focused() == full
    desk.clients[full].kill()
    desk.ipc.wait_for("window_closed", window_id=full)
    desk.settle()
    assert order(desk) == [c, b, d], order(desk)


def middle_close(desk: Chrome):
    """A first middle press asks just that window to close, without focus."""
    a, b, c = windows(desk, 3)
    assert desk.focused() == c
    # Another held button must not turn a middle press into a close.
    hold(desk, a)
    desk.send("b", 0x112, 1)
    desk.send("b", 0x112, 0)
    desk.send("b", LEFT, 0)
    desk.settle()
    assert set(order(desk)) == {a, b, c}
    desk.ipc.focus_window(c)
    desk.settle()
    # Close the inactive chip on press, with the release delivered over
    # another chip. A cooperating client exits normally, not via SIGKILL.
    desk.point(*middle(desk, a))
    desk.send("b", 0x112, 1)
    desk.ipc.wait_for("window_closed", window_id=a)
    assert desk.clients[a].wait(timeout=5) == 0
    desk.point(*middle(desk, b))
    desk.send("b", 0x112, 0)
    desk.settle()
    assert order(desk) == [b, c] and desk.focused() == c
    # The client's confirmation handler can refuse the close. Observe an
    # actual modal dialog and keep both original clients alive.
    (desk.tmp / "client").touch()
    desk.click(*middle(desk, b), button=0x112)
    from desktop_zoom import wait_for
    wait_for(lambda: any(row.get("parent_id") == b and row.get("is_modal")
                         for row in desk.ipc.get_windows()), "polite chip close confirmation")
    assert desk.clients[b].poll() is None and desk.clients[c].poll() is None


def side(desk: Chrome):
    """A taskbar on the left orders from top to bottom."""
    a, b, c = windows(desk, 3)
    desk.settle()
    assert order(desk) == [a, b, c]
    drag(desk, c, a, before=True)
    assert order(desk) == [c, a, b], order(desk)
    drag(desk, c, a, off=-100)
    assert order(desk) == [a, c, b], order(desk)


def strip(desk: Chrome):
    """On a scrolling workspace the chips are the strip, then the rest."""
    a, b, c, d = (desk.on(desk.screen, f"chip-{name}", color) for name, color in zip("abcd", (RED, GREEN) * 2))
    for wid in (c, d):
        desk.do("move_window_to", id=wid, x=300, y=200)
    desk.ipc.focus_window(b)
    desk.settle()
    columns = lambda: sorted((a, b), key=lambda wid: desk.settle()[wid]["x"])
    assert order(desk) == [a, b, c, d]
    # Dragging a member's chip moves the window; another's only its chip.
    drag(desk, a, b)
    assert columns() == [b, a] and order(desk) == [b, a, c, d], (columns(), order(desk))
    before = desk.settle()
    assert drag(desk, d, c, before=True) == before
    assert order(desk) == [b, a, d, c]
    drag(desk, d, b, before=True)
    assert order(desk) == [b, a, d, c], "a floating window does not enter the strip"
    # Moved another way, the chips follow.
    desk.do("tiling_action", id=a, action="swap_left")
    assert columns() == [a, b] and order(desk) == [a, b, d, c], order(desk)
    assert desk.focused() == b
    desk.do("move_to_workspace", id=d, workspace=2)
    assert order(desk) == [d], order(desk)
    desk.do("move_to_workspace", id=d, workspace=1)
    assert order(desk) == [a, b, d, c], "a chip keeps its place across workspaces"


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    cases = [(saved,), (middle_close,), (side, "classic", "border", 'taskbar_position = "left"\n'),
             (strip, "scrolling")]
    for case in cases:
        if len(sys.argv) < 2 or case[0].__name__ in sys.argv[1:]:
            run(*case)
