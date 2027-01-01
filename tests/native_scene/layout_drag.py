#!/usr/bin/env python3
"""Dragging tiles and columns to another place in Clint: the preview shows where
the window lands, nothing moves before the drop, and one undo takes it back.
Private simulated KMS, one and two displays."""
import os
from pathlib import Path
import sys
import tempfile
import time

from PIL import Image, ImageChops

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from layout_undo import middle
from saved_layout import press
from native_scene.scrolling_outputs import Displays, displays

CONFIG = """[ipc]
automation = true
[compositor]
desktop_mode = "{mode}"
xwayland = false
scroll_column_width = 0.4
{extra}"""
RED, GREEN, BLUE = 0xCC0000, 0x00CC00, 0x0000CC


class Drags(Displays):
    def boxes(self):
        return {row["id"]: tuple(row[key] for key in ("x", "y", "width", "height")) for row in self.ipc.get_windows()}

    def picture(self, output):
        path = self.tmp / "drag.png"
        path.unlink(missing_ok=True)
        self.ipc.screenshot(str(path), output=output["name"])
        with Image.open(path) as shot:
            return shot.convert("RGB")

    def point(self, x, y):
        output = next(row for row in self.ipc.get_outputs() if 0 <= x - row["x"] < row["logical_width"])
        self.ipc.move_cursor(x - output["x"], y - output["y"], output=output["name"])

    def hold(self, wid, x, y):
        """Super and the left button on a window, then to `x`, `y`."""
        a, b = middle(self.settle()[wid])
        self.point(a, b)
        self.ipc.key(125, True)
        self.ipc.pointer_button(272, True)
        for step in range(1, 5):
            self.point(a + (x - a) * step // 4, b + (y - b) * step // 4)

    def release(self):
        for act in (lambda: self.ipc.pointer_button(272, False), lambda: self.ipc.key(125, False)):
            try:
                act()
            except IPCError as error:
                # Clint has ended the press itself.
                assert str(error) in ("Unavailable", "ButtonNotHeld", "KeyNotHeld"), error
        return self.settle()

    def preview(self, before, output):
        """The part of `output` that a held drag has changed, in desktop pixels."""
        time.sleep(0.15)
        box = ImageChops.difference(before, self.picture(output)).getbbox()
        return box and (box[0] + output["x"], box[1] + output["y"], box[2] - box[0], box[3] - box[1])

    def move(self, wid, x, y, output):
        """One drag. The preview is where the window ends, and nothing moves early."""
        # The press alone gives the focus, which scrolls and repaints.
        self.ipc.focus_window(wid)
        self.settle()
        self.point(x, y)
        time.sleep(0.15)
        boxes, picture = self.boxes(), self.picture(output)
        self.hold(wid, x, y)
        shown = self.preview(picture, output)
        assert self.boxes() == boxes, "a window moved before the drop"
        after = self.release()
        frame = self.ipc.get_window_debug(wid)["chrome_box"]
        landed = tuple(frame[key] for key in ("x", "y", "width", "height"))
        assert shown == landed, f"preview {shown}, window with its frame {landed}"
        return after

    def nothing(self, wid, x, y, what):
        before = self.settle()
        self.hold(wid, x, y)
        assert self.release() == before, what


def disjoint(rows):
    rows = list(rows.values())
    for i, a in enumerate(rows):
        for b in rows[i + 1:]:
            assert a["x"] + a["width"] <= b["x"] or b["x"] + b["width"] <= a["x"] or a["y"] + a["height"] <= b["y"] or b["y"] + b["height"] <= a["y"], (a, b)


def area(rows):
    return sum(row["width"] * row["height"] for row in rows.values())


def split(desk):
    ipc, screen = desk.ipc, displays_of(desk)[0]
    a, b, d = desk.on(screen, "drag-a", RED), desk.on(screen, "drag-b", GREEN), desk.on(screen, "drag-c", BLUE)
    first = desk.settle()
    disjoint(first)

    # Beside, above and below another tile.
    x, y = middle(first[b])
    right = first[b]["x"] + first[b]["width"] - 30
    after = desk.move(a, right, y, screen)
    disjoint(after)
    assert after[a]["x"] > after[b]["x"] and after[a]["y"] == after[b]["y"] and after[a]["placement"] == "automatic", after
    assert abs(area(after) - area(first)) < 0.06 * area(first), "a hole was left"
    assert desk.undo() == first and desk.undo() == first, "one step"
    after = desk.move(a, x, first[b]["y"] + 20, screen)
    disjoint(after)
    assert after[a]["x"] == after[b]["x"] and after[a]["y"] < after[b]["y"], after
    assert desk.undo() == first

    # By the titlebar, without a key: the same.
    frame = ipc.get_window_debug(a)["chrome_box"]
    desk.point(frame["x"] + frame["width"] // 2, frame["y"] + 20)
    ipc.pointer_button(272, True)
    desk.point(x, y)
    desk.point(right, y)
    after = desk.release()
    assert after[a]["x"] > after[b]["x"], after
    assert desk.undo() == first

    # Nothing: on itself, a click, Escape.
    desk.nothing(a, middle(first[a])[0] + 60, middle(first[a])[1] + 60, "dropped on itself")
    desk.nothing(a, middle(first[a])[0] + 5, middle(first[a])[1] + 5, "a click")
    desk.hold(a, right, y)
    ipc.key(1, True)
    ipc.key(1, False)
    assert desk.release() == first, "Escape"
    assert desk.undo() == first, "nothing to undo"

    # A tile that closes under the pointer leaves no slot behind.
    desk.hold(a, right, y)
    desk.clients[b].kill()
    ipc.wait_for("window_closed", window_id=b)
    left = desk.release()
    assert set(left) == {a, d}
    disjoint(left)
    # And the dragged one.
    desk.hold(a, *middle(left[d]))
    desk.clients[a].kill()
    ipc.wait_for("window_closed", window_id=a)
    alone = desk.release()
    assert set(alone) == {d} and area(alone) > 1.8 * area({d: left[d]}), (left, alone)


def displays_of(desk):
    return sorted(desk.ipc.get_outputs(), key=lambda row: row["x"])


def scrolling(desk):
    screen = displays_of(desk)[0]
    a, b, d = desk.on(screen, "drag-a", RED), desk.on(screen, "drag-b", GREEN), desk.on(screen, "drag-c", BLUE)
    desk.ipc.focus_window(a)
    first = desk.settle()
    order = lambda rows: sorted(rows, key=lambda wid: (rows[wid]["x"], rows[wid]["y"]))
    assert order(first) == [a, b, d], first

    # After the next column, and into it above its window.
    y = middle(first[b])[1]
    after = desk.move(a, first[b]["x"] + first[b]["width"] - 20, y, screen)
    assert order(after) == [b, a, d] and after[a]["width"] == first[a]["width"], after
    disjoint(after)
    desk.undo()
    assert order(desk.settle()) == [a, b, d]
    desk.ipc.focus_window(a)
    after = desk.move(a, middle(first[b])[0], first[b]["y"] + 60, screen)
    assert after[a]["x"] == after[b]["x"] and after[a]["y"] < after[b]["y"], after
    disjoint(after)

    # Out of the stack again, before its own column.
    after = desk.move(a, after[b]["x"] + 15, middle(after[b])[1], screen)
    assert order(after) == [a, b, d] and after[a]["y"] == after[b]["y"], after
    desk.nothing(a, *(value + 4 for value in middle(after[a])), "a click")


def across(desk):
    """Onto the other display: a neighbor there, then an empty one."""
    left, right = displays(desk.ipc)
    a, b = desk.on(left, "drag-a", RED), desk.on(left, "drag-b", GREEN)
    d = desk.on(right, "drag-c", BLUE)
    first = desk.settle()
    after = desk.move(a, first[d]["x"] + 20, middle(first[d])[1], right)
    assert desk.outputs(a) == [right["name"]] and after[a]["x"] < after[d]["x"] and after[a]["x"] >= right["x"], after
    assert after[b]["x"] < right["x"] and desk.outputs(b) == [left["name"]]
    disjoint(after)
    assert desk.undo() == first and desk.outputs(a) == [left["name"]]
    desk.clients[d].kill()
    desk.ipc.wait_for("window_closed", window_id=d)
    first = desk.settle()
    after = desk.move(a, right["x"] + 500, 300, right)
    assert desk.outputs(a) == [right["name"]] and after[a]["placement"] == "automatic", after
    disjoint(after)
    assert desk.undo() == first


def frame_of(desk, wid):
    box = desk.ipc.get_window_debug(wid)["chrome_box"]
    return tuple(box[key] for key in ("x", "y", "width", "height"))


def floats(desk, wid, x, y):
    """Takes a window out of the strip, small, with its frame around `x`, `y`."""
    if desk.settle()[wid]["placement"] == "automatic":
        desk.do("tiling_action", id=wid, action="toggle_floating")
    desk.do("set_window_size", id=wid, width=160, height=90)
    return desk.do("move_window_to", id=wid, x=x - 80, y=y - 45)


def snapped(desk, wid, x, y, output, sides):
    """Drags a floating window to an edge. The preview covers where it lands on
    `sides`; the window under the pointer hides the others."""
    boxes = desk.boxes()
    before = desk.picture(output)
    desk.hold(wid, x, y)
    time.sleep(0.15)
    held = desk.boxes()
    assert {key: box for key, box in held.items() if key != wid} == {key: box for key, box in boxes.items() if key != wid}, "another window moved early"
    assert held[wid][2:] == boxes[wid][2:], "resized before the drop"
    box = ImageChops.difference(before, desk.picture(output)).getbbox()
    after = desk.release()
    assert after[wid]["placement"] == "automatic", after[wid]
    scale = output["scale"]
    left, top, width, height = frame_of(desk, wid)
    landed = [value * scale for value in (left - output["x"], top - output["y"], left - output["x"] + width, top - output["y"] + height)]
    for side in sides:
        assert abs(box[side] - landed[side]) <= (0 if scale == 1 else 1.5), (side, box, landed)
    return after


def edges(desk):
    """A floating window snaps into the strip at the display's edges."""
    ipc, screen = desk.ipc, displays_of(desk)[0]
    a, b, f = desk.on(screen, "drag-a", RED), desk.on(screen, "drag-b", GREEN), desk.on(screen, "drag-f", BLUE)
    width = screen["logical_width"]
    order = lambda rows: sorted(rows, key=lambda wid: (rows[wid]["x"], rows[wid]["y"]))
    first = floats(desk, f, 300, 400)
    ipc.focus_window(a)
    ipc.focus_window(f)
    first = desk.settle()
    assert first[f]["placement"] == "floating" and order({key: first[key] for key in (a, b)}) == [a, b]

    # The left half is a column before the first one in view.
    after = snapped(desk, f, 0, 400, screen, (1, 2, 3))
    assert order(after) == [f, a, b], after
    disjoint(after)
    assert desk.undo() == first, "one step, back to where it floated"
    # The right half goes after that one, and a quarter into the nearest column.
    after = snapped(desk, f, width - 1, 400, screen, (1, 3))
    assert order(after) == [a, f, b], after
    disjoint(after)
    # It floats again where it was before the drag.
    assert desk.do("tiling_action", id=f, action="toggle_floating")[f] == {**first[f], "floating_override": True}, desk.settle()[f]
    after = snapped(desk, f, 0, 60, screen, (2,))
    assert after[f]["x"] == after[a]["x"] and after[f]["y"] < after[a]["y"], after
    disjoint(after)

    # Nothing: Escape, away from the edge again, a shortcut for another workspace, a fixed size.
    first = floats(desk, f, 300, 400)
    desk.hold(f, 0, 400)
    ipc.key(1, True)
    ipc.key(1, False)
    assert desk.release() == first, "Escape"
    desk.hold(f, 0, 400)
    desk.point(500, 300)
    left = desk.release()
    assert left[f]["placement"] == "floating" and left[a] == first[a] and left[b] == first[b], left
    first = floats(desk, f, 300, 400)
    desk.hold(f, 0, 400)
    # Super is held already.
    ipc.key(3, True)
    ipc.key(3, False)
    time.sleep(0.3)
    assert desk.workspace() == 1, "a shortcut does not switch the workspace under a drag"
    ipc.key(1, True)
    ipc.key(1, False)
    assert desk.release() == first
    press(ipc, 3)
    wait_for(lambda: desk.workspace() == 2, "but it does without one")
    assert desk.do("switch_workspace", workspace=1) == first
    os.environ["REDIWM_TEST_CONSTRAINTS"] = str(desk.tmp / "fixed")
    (desk.tmp / "fixed").write_text("200 120 200 120\n")
    fixed = desk.open("drag-fixed")
    del os.environ["REDIWM_TEST_CONSTRAINTS"]
    first = desk.do("move_window_to", id=fixed, x=300, y=300)
    desk.hold(fixed, 0, 400)
    left = desk.release()
    assert left[fixed]["placement"] == "floating" and {key: left[key] for key in (a, b, f)} == {key: first[key] for key in (a, b, f)}, left

    # It closes at the edge: no slot is left behind.
    floats(desk, f, 300, 400)
    before = desk.settle()
    desk.hold(f, 0, 400)
    desk.clients[f].kill()
    ipc.wait_for("window_closed", window_id=f)
    left = desk.release()
    assert left[a] == before[a] and left[b] == before[b], (before, left)


def down(desk):
    """A strip that scrolls downward on a display of another scale."""
    left, right = displays(desk.ipc)
    assert right["scale"] == 1.25, right
    witness = desk.on(left, "drag-w", GREEN)
    a, f = desk.on(right, "drag-a", RED), desk.on(right, "drag-f", BLUE)
    floats(desk, f, right["x"] + 700, 345)
    first = desk.settle()
    after = snapped(desk, f, right["x"] + right["logical_width"] - 1, 345, right, (0, 1, 3))
    assert after[f]["x"] == after[a]["x"] and after[f]["y"] > after[a]["y"] and desk.outputs(f) == [right["name"]], after
    assert after[witness] == first[witness]
    disjoint({key: after[key] for key in (a, f)})
    assert desk.undo() == first


def run(mode, scenario, outputs):
    with tempfile.TemporaryDirectory(prefix="clint-drag-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = spawn_compositor(tmp, renderer="pixman", outputs=outputs, config_content=CONFIG.format(mode=mode, extra='[[outputs]]\nname = "NATIVE-2"\nscale = 1.25\nscroll_direction = "vertical"\n' if scenario is down else ""), env_extra={"REDIWM_IPC_AUTOMATION": "1"})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                desk = Drags(ipc, tmp)
                wait_for(lambda: len(ipc.get_outputs()) == int(outputs), "the displays")
                scenario(desk)
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-1500:])
            raise
        finally:
            for client in desk.clients.values() if desk else ():
                client.kill()
                client.wait()
            stop_process(compositor)
            log.close()
    print(f"PASS: layout drag, {mode}, {scenario.__name__}")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    only = sys.argv[1:]
    for mode, scenario, outputs in (("tiling", split, "1"), ("scrolling", scrolling, "1"), ("tiling", across, "2"), ("scrolling", across, "2"),
                                    ("scrolling", edges, "1"), ("scrolling", down, "2")):
        if not only or f"{mode}-{scenario.__name__}" in only:
            run(mode, scenario, outputs)
