#!/usr/bin/env python3
"""Scrolling on two displays in Clint: a strip window is drawn and takes input
on its own display alone, horizontal and vertical strips, dialogs, workspaces,
dragged column edges and the layout buttons of the workspace menu. Private simulated KMS.

Windows are told apart by their own colors, so none is dimmed for lack of focus."""
import os
from pathlib import Path
import sys
import tempfile
import time

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from layout_undo import Desk
from saved_layout import press
from xwayland_support import build_client as build_x11, start_x11_client

UP, LEFT, RIGHT, DOWN = 103, 105, 106, 108
CONFIG = """[ipc]
automation = true
[compositor]
desktop_mode = "scrolling"
xwayland = {xwayland}
scroll_column_width = 0.8
inactive_dim = false
taskbar_items = ["left:desktop_mode", "left:start", "left:windows", "right:capture", "right:tray", "~right:transfers", "right:battery", "~right:wifi", "~right:wired", "~right:input_source", "right:volume", "right:clock", "-right:power", "right:notifications"]
[keybinds.workspace]
"super+left" = "focus_left"
"super+right" = "focus_right"
"super+up" = "focus_up"
"super+down" = "focus_down"
{extra}"""
COLORS = {"left": 0x00CC00, "right": 0xCC0000, "second": 0xCCCC00}


class Displays(Desk):
    def on(self, output, name, color):
        """A new window of one color on `output`."""
        self.ipc.move_cursor(200, 200, output=output["name"])
        os.environ["REDIWM_TEST_FILL"] = f"FF{color:06X}"
        os.environ["REDIWM_TEST_NO_CHILD"] = "1"
        os.environ["REDIWM_TEST_CLOSE_MARKER"] = str(self.tmp / "client")  # closing asks first
        wid = self.open(name)
        assert self.outputs(wid) == [output["name"]], (name, self.outputs(wid), self.settle()[wid])
        return wid

    def outputs(self, wid):
        return self.ipc.get_window_debug(wid)["outputs"]

    def color(self, x, y, output):
        path = self.tmp / "shot.png"
        path.unlink(missing_ok=True)
        self.ipc.screenshot(str(path), output=output["name"])
        with Image.open(path) as shot:
            r, g, b = shot.convert("RGB").getpixel((x - output["x"], y - output["y"]))
        return r << 16 | g << 8 | b

    def near(self, x, y, output, expected):
        wait_for(lambda: all(abs((self.color(x, y, output) >> shift & 255) - (expected >> shift & 255)) < 24 for shift in (0, 8, 16)),
                 f"{expected:06x} at {x},{y}, not {self.color(x, y, output):06x}")

    def hit(self, x, y, output):
        return self.ipc.hit_test(x - output["x"], y - output["y"], output=output["name"]).get("window_id")


def displays(ipc):
    wait_for(lambda: len(ipc.get_outputs()) == 2, "two displays")
    return sorted(ipc.get_outputs(), key=lambda row: row["x"])


def across(desk):
    """Columns that reach over the edge between two displays."""
    ipc = desk.ipc
    left, right = displays(ipc)
    seam = right["x"]
    assert left["x"] + left["logical_width"] == seam
    witness = desk.on(left, "left", COLORS["left"])
    a = desk.on(right, "right", COLORS["right"])
    b = desk.on(right, "second", COLORS["second"])
    rows = desk.settle()
    y = rows[a]["y"] + rows[a]["height"] // 2
    assert rows[a]["x"] < seam - 40 and rows[a]["x"] + rows[a]["width"] > seam + 40, rows
    assert rows[witness]["x"] + rows[witness]["width"] > rows[a]["x"], rows
    assert desk.outputs(a) == [right["name"]] and desk.outputs(witness) == [left["name"]]

    # Drawn, and hit, on its own display alone. The rim and titlebar as well.
    overlap = rows[witness]["x"] + rows[witness]["width"] - 40
    desk.near(seam + 20, y, right, COLORS["right"])
    desk.near(overlap, y, left, COLORS["left"])
    assert desk.hit(seam + 20, y, right) == a and desk.hit(overlap, y, left) == witness
    empty = seam - 20
    assert rows[witness]["x"] + rows[witness]["width"] < empty
    for at in (rows[a]["y"] - 10, rows[a]["y"] + 1, y):
        assert desk.hit(empty, at, left) != a, at
    background = desk.color(empty, y, left)

    # A click there reaches what is shown there, and moves no strip.
    ipc.move_cursor(overlap - left["x"], y - left["y"], output=left["name"])
    ipc.click()
    wait_for(lambda: ipc.get_focused_window()["id"] == witness, "the left window takes the focus")
    assert desk.settle() == rows, "the strip on the other display stays"

    # Arrows stay in the strip of the focused window.
    press(ipc, RIGHT)
    desk.settle()
    assert ipc.get_focused_window()["id"] == witness
    ipc.focus_window(b)
    press(ipc, LEFT)
    now = desk.settle()
    assert ipc.get_focused_window()["id"] == a and now[a]["x"] >= seam and now[witness] == rows[witness]
    ipc.focus_window(b)
    assert desk.settle() == rows

    # Workspaces cover both displays; each strip returns as it was.
    desk.do("switch_workspace", workspace=2)
    other = desk.on(right, "other", 0x0000CC)
    desk.do("switch_workspace", workspace=1)
    assert {wid: desk.settle()[wid] for wid in rows} == rows and desk.outputs(a) == [right["name"]]
    assert desk.color(empty, y, left) == background
    desk.clients[other].kill()
    ipc.wait_for("window_closed", window_id=other)

    # A dialog goes with its window, and stays on its display too.
    ipc.focus_window(a)
    desk.settle()
    ipc.close_window(a)
    wait_for(lambda: len(ipc.get_windows()) == 4, "the dialog opened")
    dialog = next(row["id"] for row in ipc.get_windows() if row["id"] not in rows)
    before = desk.settle()
    ipc.focus_window(b)
    after = desk.settle()
    assert after[dialog]["x"] - before[dialog]["x"] == after[a]["x"] - before[a]["x"] != 0, (before, after)
    assert desk.outputs(dialog) in ([right["name"]], []), desk.outputs(dialog)
    desk.clients[a].kill()
    ipc.wait_for("window_closed", window_id=a)

    desk.settle()

    # Floating, moved over and tiled again: a column of the other strip.
    desk.do("move_window_to", id=b, x=left["x"] + 200, y=200)
    assert desk.outputs(b) == [left["name"]]
    desk.do("tiling_action", id=b, action="toggle_floating")
    rows = desk.settle()
    assert rows[b]["placement"] == "automatic" and rows[b]["x"] > rows[witness]["x"] and desk.outputs(b) == [left["name"]], rows
    ipc.focus_window(witness)
    rows = desk.settle()
    assert rows[b]["x"] < seam < rows[b]["x"] + rows[b]["width"] and desk.outputs(b) == [left["name"]], rows
    assert desk.hit(seam + 20, y, right) is None


def vertical(desk):
    """One display scrolls downward, the other one sideways."""
    ipc = desk.ipc
    left, right = displays(ipc)
    witness = desk.on(left, "left", COLORS["left"])
    a = desk.on(right, "right", COLORS["right"])
    b = desk.on(right, "second", COLORS["second"])
    rows = desk.settle()
    assert rows[a]["x"] == rows[b]["x"] and rows[a]["width"] > 0.9 * right["logical_width"] and rows[a]["y"] < 0 < rows[b]["y"], rows
    for code, expected in ((RIGHT, b), (UP, a), (UP, a), (DOWN, b)):
        press(ipc, code)
        desk.settle()
        assert ipc.get_focused_window()["id"] == expected, (code, expected)
    assert desk.settle() == rows
    desk.back("swap", lambda: desk.do("tiling_action", id=b, action="swap_up"))
    stacked = desk.do("tiling_action", id=b, action="consume_left")
    assert stacked[a]["y"] == stacked[b]["y"] and stacked[a]["x"] < stacked[b]["x"], stacked
    assert stacked[witness] == rows[witness]


def edge(desk):
    """A held edge changes the column's width, and the share of a stacked window."""
    ipc = desk.ipc
    os.environ["REDIWM_TEST_NO_CHILD"] = os.environ["REDIWM_TEST_RESIZE"] = "1"
    a, b = desk.open("edge-a"), desk.open("edge-b")
    del os.environ["REDIWM_TEST_RESIZE"]

    def pull(wid, dx, dy, cancel=False):
        # The client asks for a resize by its top left corner.
        row = desk.settle()[wid]
        x, y = row["x"] + row["width"] // 2, row["y"] + row["height"] // 2
        ipc.move_cursor(x, y)
        ipc.pointer_button(272, True)
        time.sleep(0.1)
        for step in range(1, 5):
            ipc.move_cursor(x + dx * step // 4, y + dy * step // 4)
        if cancel:
            wait_for(lambda: next(now for now in ipc.get_windows() if now["id"] == wid)["width"] != row["width"], "the edge moved")
            ipc.key(1, True)
            ipc.key(1, False)
        try:
            ipc.pointer_button(272, False)
        except IPCError as error:
            # Escape has ended the press of the simulated button already.
            assert cancel and str(error) == "Unavailable", error
        return desk.settle()

    before = desk.settle()
    desk.back("column width", lambda: pull(b, 160, 0))
    after = pull(b, 160, 0)
    assert after[b]["width"] == before[b]["width"] - 160 and after[a]["width"] == before[a]["width"], (before, after)
    assert abs(after[b]["x"] + after[b]["width"] - before[b]["x"] - before[b]["width"]) <= 1, "the other edge stays"
    desk.undo()
    stacked = desk.do("tiling_action", id=b, action="consume_left")
    after = pull(b, 0, 80)
    assert after[b]["height"] == stacked[b]["height"] - 80 and after[a]["height"] == stacked[a]["height"] + 80, (stacked, after)
    held = desk.settle()
    assert pull(b, 90, 60, cancel=True) == held, "Escape takes it back"


def x11(desk):
    """An X11 window is a column like any other, with its own idea of where it is."""
    ipc = desk.ipc
    left, right = displays(ipc)
    witness = desk.on(right, "right", COLORS["right"])
    first = desk.on(left, "left", COLORS["left"])
    build_x11(desk.tmp)
    log = desk.tmp / "x11.log"
    display = wait_for(lambda: ipc.get_runtime().get("xwayland_display"), "Xwayland")
    os.environ["XAUTHORITY"] = str(next(path for path in desk.tmp.rglob("*") if "xauth" in path.name.lower() and path.is_file()))
    client = start_x11_client(desk.tmp, display, log, "--class", "strip-x11", "StripX11")
    x = wait_for(lambda: next((row["id"] for row in ipc.get_windows() if row["app_id"] == "StripX11"), None), "the X11 window")
    desk.clients[x] = client
    # Where it asks to be is on the left display.
    shown = desk.settle()
    assert shown[x]["placement"] == "automatic" and shown[x]["x"] > shown[first]["x"] and desk.outputs(x) == [left["name"]], shown
    desk.near(shown[x]["x"] + 60, 300, left, 0xFFFFFF)
    ipc.focus_window(first)
    rows = desk.settle()
    seam, y = right["x"], 300
    assert rows[x]["x"] < seam - 40 and rows[x]["x"] + rows[x]["width"] > seam + 200 and desk.outputs(x) == [left["name"]], rows
    assert desk.hit(seam - 20, y, left) == x and desk.hit(seam + 60, y, right) == witness
    desk.near(seam - 20, y, left, 0xFFFFFF)
    desk.near(seam + 60, y, right, COLORS["right"])
    assert rows[x]["width"] == shown[x]["width"] and rows[witness] == shown[witness]
    ipc.focus_window(x)
    assert desk.settle() == shown
    desk.back("X11 width", lambda: desk.do("tiling_action", id=x, action="resize_split_left"))


def menu(desk):
    """Classic, Tiling and Scrolling are choices of the workspace menu."""
    ipc = desk.ipc
    wid = desk.open("menu")
    layout = lambda: next(row["layout"] for row in ipc.query("workspaces") if row["id"] == 1)

    def click(x, y):
        ipc.move_cursor(x, y)
        ipc.click()

    # IPC does not list this button or its menu: the first thing in the bar,
    # and the menu above it.
    bar = ipc.get_shell_state()["taskbars"][0]["box"]
    left, middle = 12 + 15, bar["y"] - 12 - 260 + 218 + 15

    def open_menu():
        click(bar["x"] + 22, bar["y"] + bar["height"] // 2)
        desk.settle()

    names = ("classic", "tiling", "scrolling", "floating")
    # Floating is for this workspace: another tiled mode leaves it floating.
    for name, expected in (("tiling", "split"), ("scrolling", "scrolling"), ("floating", "floating"), ("tiling", "floating"),
                           ("scrolling", "floating"), ("floating", "scrolling"), ("classic", "floating"), ("scrolling", "scrolling")):
        open_menu()
        click(left + 81 * names.index(name) + 38, middle)
        wait_for(lambda: layout() == expected, f"{name}: {expected}, not {layout()}")
        desk.settle()
    open_menu()
    if directory := os.environ.get("REDIWM_TEST_SHOTS"):
        ipc.move_cursor(400, 300)
        desk.settle()
        ipc.screenshot(f"{directory}/menu.png")
    assert desk.settle()[wid]["placement"] == "automatic"


def run(scenario, outputs="2", extra="", xwayland="false"):
    with tempfile.TemporaryDirectory(prefix="clint-strips-") as directory:
        tmp = Path(directory)
        build_client(tmp, modal_confirmation=True)
        compositor, log = spawn_compositor(tmp, renderer="pixman", outputs=outputs, config_content=CONFIG.format(extra=extra, xwayland=xwayland), env_extra={"REDIWM_IPC_AUTOMATION": "1", "REDIWM_TEST_CLINT_XWAYLAND": "1" if xwayland == "true" else ""})
        desk = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                print([(row["name"], row["x"], row["y"], row["logical_width"], row["logical_height"]) for row in ipc.get_outputs()])
                desk = Displays(ipc, tmp)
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
    print(f"PASS: scrolling, {scenario.__name__}")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    only = sys.argv[1:]
    if not only or "across" in only:
        run(across)
    if not only or "vertical" in only:
        run(vertical, extra='[[outputs]]\nname = "NATIVE-2"\nscroll_direction = "vertical"\n')
    if not only or "x11" in only:
        run(x11, xwayland="true")
    if not only or "edge" in only:
        run(edge, outputs="1")
    if not only or "menu" in only:
        run(menu, outputs="1")
