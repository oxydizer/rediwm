#!/usr/bin/env python3
"""Tab groups (docs/plans/heterogeneous-tabs.md, phase 1): windows of
different clients joined over IPC show as one window with one strip; the
wheel over it steps across clients. Hidden members are
minimized and left out of the taskbar; restoring one brings it to the
front in the front's place; leaving and closing hand the front on, and a
group of one dissolves. Dragging a window's only tab onto another window's
strip joins it there, in front; dragging it out of a group onto no strip
takes it out, under the pointer. Closing the window (Alt+F4, like the
close button) closes every member, one after another, unless the user
answers one of them (a prompt), which leaves the rest open. On a tiling
desktop the group keeps one tile whichever member is in front, Always on
Top is the group's, and undoing a tab switch switches back.

Phase 2, single tabs between applications: a tab dropped on another
client's strip is torn off by its client into a window that joins that
strip's group before it is ever shown on its own; over a segment of its own
client it moves into that window's strip (drop_on), in a group or not."""
from wayland_test_socket import find_wayland_display_name
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from always_on_top_protocol import compile_client
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process


def run_session(prefix, config, scenario):
    """Runs `scenario` against a private compositor with `config` added."""
    with tempfile.TemporaryDirectory(prefix=prefix) as directory:
        tmp = Path(directory)
        compile_client(tmp)
        process, log = spawn_compositor(tmp, config_content=(
            # The test client asks for no decorations: give it our titlebar, where the strip is.
            '[compositor]\nxwayland = false\nother_app_chrome = "always"\n' + config + '[animations]\nenabled = false\n'),
            env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp / "cache"),
                       "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data")})
        clients = {}
        try:
            with IPCClient(tmp) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wait_for(lambda: find_wayland_display_name(tmp), "display")
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
                env.pop("WAYLAND_DEBUG", None)

                def window(name):
                    return next((w for w in ipc.get_windows() if w["app_id"] == name), None)

                def start(name, extra_env=None, strip=None):
                    path = tmp / f"{name}.log"
                    with path.open("w") as out:
                        child = subprocess.Popen([str(tmp / "tabs-client"), name, "5"], env=dict(env, **(extra_env or {})),
                                                 stdin=subprocess.PIPE, stdout=out, stderr=out, text=True)
                    clients[name] = child
                    wait_for(lambda: "ready\n" in path.read_text(), f"{name} failed to start")
                    wait_for(lambda: window(name), f"{name} did not map")
                    # One tab named after the window, or a detachable strip of several.
                    command = f"tabs {strip}" if strip else f"publish {name}"
                    child.stdin.write(command + "\n")
                    child.stdin.flush()
                    wait_for(lambda: f"ack {command}" in path.read_text(), f"{name} did not publish")
                    return window(name)["id"]

                def chips():
                    return {c["window_id"] for bar in ipc.get_shell_state()["taskbars"] for c in bar.get("chips", [])}

                def settled():
                    # Every shown window; hidden members do not move.
                    for shown in ipc.get_windows():
                        if not shown["is_minimized"]:
                            ipc.wait_for("window_geometry_settled", timeout_ms=5000, window_id=shown["id"])
                    ipc.wait_for_frame()

                scenario(ipc, window, start, chips, settled, tmp, process, clients)
                assert process.poll() is None
        except Exception:
            log.flush()
            for path in tmp.glob("tabs.*.log"):
                print(f"{path.name}:\n{path.read_text(errors='replace')[-3000:]}")
            print((tmp / "compositor.log").read_text()[-3000:])
            raise
        finally:
            for client in clients.values():
                stop_process(client)
            stop_process(process)
            log.close()


def canvas(ipc, window, start, chips, settled, tmp, process, clients):
    """Joining, switching, leaving, dragging and closing on a canvas desktop."""
    files, editor, term = start("tabs.files"), start("tabs.editor"), start("tabs.term")
    settled()
    ipc.action("move_window_to", {"id": files, "x": 200, "y": 150})
    settled()

    # A window cannot join itself.
    try:
        ipc.action("tab_group_join", {"id": files, "into": files})
        raise AssertionError("a window joined itself")
    except IPCError:
        pass

    ipc.action("tab_group_join", {"id": editor, "into": files})
    settled()
    front = window("tabs.files")
    assert front["tab_group_front"] == files and front["tab_group_index"] == 0, front
    hidden = window("tabs.editor")
    assert hidden["tab_group_front"] == files and hidden["tab_group_index"] == 1, hidden
    assert hidden["is_minimized"] and not front["is_minimized"], (front, hidden)
    wait_for(lambda: editor not in chips() and files in chips(), "taskbar chips did not follow the group")

    # The wheel over the front's strip steps into the hidden member's
    # tab and back: one strip for both clients.
    def wheel_over_strip(shown):
        # Raised first: another test window may cover its titlebar.
        ipc.action("focus_window", {"id": window(shown)["id"]})
        settled()
        debug = ipc.get_window_debug(window(shown)["id"])
        assert debug["decoration_mode"] == "server", f"{shown} has no titlebar: {debug['decoration_mode']}"
        box = debug["chrome_box"]
        # Inside the first tab: it starts 8 px in and fills the
        # titlebar's height but for 6 px above and below.
        ipc.move_cursor(box["x"] + 40, box["y"] + debug["titlebar_height"] // 2)
        ipc.scroll(0, 40)
        settled()

    def expect_front(name, wid, why):
        try:
            wait_for(lambda: window(name)["tab_group_front"] == wid, why)
        except AssertionError:
            raise AssertionError(f"{why}: {[(w['app_id'], w.get('tab_group_front'), w['is_minimized']) for w in ipc.get_windows()]}")

    wheel_over_strip("tabs.files")
    expect_front("tabs.editor", editor, "the wheel did not switch to the editor")
    assert window("tabs.files")["is_minimized"] and not window("tabs.editor")["is_minimized"]
    wheel_over_strip("tabs.editor")
    expect_front("tabs.files", files, "the wheel did not switch back to files")

    # Restoring a hidden member brings it to the front, in the front's place.
    place = (front["x"], front["y"])
    ipc.action("restore_window", {"id": editor})
    settled()
    shown, behind = window("tabs.editor"), window("tabs.files")
    assert not shown["is_minimized"] and behind["is_minimized"], (shown, behind)
    assert shown["tab_group_front"] == editor and behind["tab_group_front"] == editor
    wait_for(lambda: (window("tabs.editor")["x"], window("tabs.editor")["y"]) == place,
             "the new front did not take the old front's place")
    wait_for(lambda: editor in chips() and files not in chips(), "taskbar chips did not follow the group")

    # Join at the start of the strip: order is term, files, editor.
    ipc.action("tab_group_join", {"id": term, "into": files, "index": 0})
    settled()
    assert [window(n)["tab_group_index"] for n in ("tabs.term", "tabs.files", "tabs.editor")] == [0, 1, 2]
    assert window("tabs.term")["is_minimized"]

    # The front leaves: it stays shown, and its left neighbor takes the group's place.
    ipc.action("tab_group_leave", {"id": editor})
    settled()
    assert window("tabs.editor").get("tab_group_front") is None and not window("tabs.editor")["is_minimized"]
    assert window("tabs.files")["tab_group_front"] == files and not window("tabs.files")["is_minimized"]
    assert window("tabs.term")["is_minimized"]

    # The front closes: the last member comes forward and the group dissolves.
    stop_process(clients.pop("tabs.files"))
    wait_for(lambda: window("tabs.files") is None, "files did not close")
    settled()
    last = window("tabs.term")
    assert last.get("tab_group_front") is None and not last["is_minimized"], last
    wait_for(lambda: term in chips(), "taskbar chips did not follow the group")

    # Drag the terminal's only tab onto the start of the editor's
    # strip: it joins in front, before the editor.
    ipc.action("move_window_to", {"id": editor, "x": 40, "y": 40})
    settled()
    ipc.action("move_window_to", {"id": term, "x": 240, "y": 200})
    ipc.action("focus_window", {"id": term})
    settled()
    target = ipc.get_window_debug(editor)
    source = ipc.get_window_debug(term)
    assert source["chrome_box"]["y"] > target["chrome_box"]["y"] + target["titlebar_height"], (source, target)

    def tab_point(debug):
        return debug["chrome_box"]["x"] + 40, debug["chrome_box"]["y"] + debug["titlebar_height"] // 2

    def drag_tab(debug, to_x, to_y):
        x, y = tab_point(debug)
        ipc.move_cursor(x, y)
        ipc.pointer_button(0x110, True)
        ipc.move_cursor(x + 12, y)
        # Well below the titlebar: the tab is out of its window.
        ipc.move_cursor(x + 12, y + 4 * debug["titlebar_height"])
        ipc.move_cursor(to_x, to_y)
        ipc.pointer_button(0x110, False)
        settled()

    drag_tab(source, target["chrome_box"]["x"] + 12, target["chrome_box"]["y"] + target["titlebar_height"] // 2)
    expect_front("tabs.term", term, "dragging the terminal's only tab onto the editor did not join it in front")
    assert window("tabs.term")["tab_group_index"] == 0 and window("tabs.editor")["tab_group_index"] == 1
    assert window("tabs.editor")["is_minimized"] and not window("tabs.term")["is_minimized"]
    wait_for(lambda: term in chips() and editor not in chips(), "taskbar chips did not follow the drag join")

    # Drag it out again, onto no strip: it leaves under the pointer
    # and the editor, alone again, shows in the group's place.
    shown = ipc.get_window_debug(term)
    drop_x, drop_y = shown["chrome_box"]["x"] + 300, shown["chrome_box"]["y"] + 200
    drag_tab(shown, drop_x, drop_y)
    wait_for(lambda: window("tabs.term").get("tab_group_front") is None, "dragging the only tab out did not leave the group")
    left, rest = window("tabs.term"), window("tabs.editor")
    assert not left["is_minimized"] and not rest["is_minimized"], (left, rest)
    assert rest.get("tab_group_front") is None, rest
    assert abs(left["x"] - (drop_x - 100)) < 40 and abs(left["y"] - drop_y) < 60, (left, drop_x, drop_y)

    # Closing the window closes the whole group: the front first,
    # then each member that comes forward (the test clients exit
    # on close).
    viewer = start("tabs.viewer")
    settled()
    ipc.action("tab_group_join", {"id": editor, "into": term})
    ipc.action("tab_group_join", {"id": viewer, "into": term})
    ipc.action("focus_window", {"id": term})
    settled()
    assert window("tabs.term")["tab_group_front"] == term
    alt, f4 = 56, 62
    ipc.key(alt, True)
    ipc.key(f4, True)
    ipc.key(f4, False)
    ipc.key(alt, False)
    for name in ("tabs.term", "tabs.editor", "tabs.viewer"):
        wait_for(lambda: window(name) is None, f"closing the group left {name} open")

    # A member that asks before closing and is answered stops the
    # rest: here the front shows a confirm dialog, the user clicks
    # in it, and when the front later closes the other member stays.
    marker = tmp / "confirm-close"
    marker.touch()
    asking = start("tabs.asking", {"REDIWM_TEST_CLOSE_MARKER": str(marker)})
    quiet = start("tabs.quiet")
    settled()
    ipc.action("tab_group_join", {"id": quiet, "into": asking})
    ipc.action("focus_window", {"id": asking})
    settled()
    ipc.key(alt, True)
    ipc.key(f4, True)
    ipc.key(f4, False)
    ipc.key(alt, False)

    def confirm():
        return next((w for w in ipc.get_windows() if w.get("title") == "Confirm close"), None)

    wait_for(confirm, "the asking member showed no confirm dialog")
    ipc.wait_for("window_geometry_settled", timeout_ms=5000, window_id=confirm()["id"])
    dialog = confirm()
    ipc.click_at(dialog["x"] + dialog["width"] // 2, dialog["y"] + dialog["height"] // 2)
    ipc.wait_for_frame()
    marker.unlink()
    ipc.action("close_window", {"id": dialog["id"]})
    wait_for(lambda: confirm() is None, "the confirm dialog did not close")
    ipc.action("close_window", {"id": asking})
    wait_for(lambda: window("tabs.asking") is None, "the asking member did not close")
    settled()
    rest = window("tabs.quiet")
    assert rest is not None and not rest["is_minimized"], "an answered close went on to the next member"
    assert rest.get("tab_group_front") is None, rest
    assert process.poll() is None
    print("PASS: tab groups: join, hidden members, restore to front, leave, close dissolves, drag joins and leaves, close closes every member, an answered close stops")


def tiled(ipc, window, start, chips, settled, tmp, process, clients):
    """On a tiling desktop the group keeps one tile: the member that comes to
    the front takes the old front's tile, and the other windows stay put."""
    del chips, process

    def box(name):
        shown = window(name)
        return (shown["x"], shown["y"], shown["width"], shown["height"])

    first, second = start("tabs.first"), start("tabs.second")
    start("tabs.third")
    settled()
    ipc.action("tab_group_join", {"id": second, "into": first})
    settled()
    group_tile, other_tile = box("tabs.first"), box("tabs.third")
    assert window("tabs.second")["is_minimized"]

    def expect(front, why):
        try:
            wait_for(lambda: window(front)["tab_group_front"] == window(front)["id"] and box(front) == group_tile
                     and box("tabs.third") == other_tile, why)
        except AssertionError:
            raise AssertionError(f"{why}: {[(w['app_id'], w['x'], w['y'], w['width'], w['height'], w['is_minimized']) for w in ipc.get_windows()]}, "
                                 f"group tile {group_tile}, other {other_tile}")

    ipc.action("restore_window", {"id": second})
    settled()
    expect("tabs.second", "the new front did not take the group's tile")
    ipc.action("restore_window", {"id": first})
    settled()
    expect("tabs.first", "switching back did not keep the group's tile")

    # Always on Top is the group's: set from the front's menu, the hidden
    # member's menu hears it and a new front comes forward pinned.
    def log(name):
        return (tmp / f"{name}.log").read_text()

    ipc.action("focus_window", {"id": first})
    settled()
    clients["tabs.first"].stdin.write("set 1\n")
    clients["tabs.first"].stdin.flush()
    wait_for(lambda: window("tabs.first").get("is_always_on_top"), "the front did not become Always on Top")
    wait_for(lambda: "on_top 1" in log("tabs.second"), "the hidden member's menu was not told")
    ipc.action("restore_window", {"id": second})
    settled()
    expect("tabs.second", "the new front did not take the group's tile")
    assert window("tabs.second").get("is_always_on_top"), "the new front is not Always on Top"
    clients["tabs.second"].stdin.write("set 0\n")
    clients["tabs.second"].stdin.flush()
    wait_for(lambda: not window("tabs.second").get("is_always_on_top"), "turning Always on Top off did not apply")
    wait_for(lambda: log("tabs.first").count("on_top 0") >= 2, "the hidden member's menu did not hear it end")
    ipc.action("restore_window", {"id": first})
    settled()
    expect("tabs.first", "switching back did not keep the group's tile")
    assert not window("tabs.first").get("is_always_on_top")

    # Undo right after a tab switch switches back, in the group's tile,
    # instead of focusing the member that is now hidden.
    ipc.action("restore_window", {"id": second})
    settled()
    expect("tabs.second", "the new front did not take the group's tile")
    ipc.action("undo")
    settled()
    expect("tabs.first", "undoing the tab switch did not bring the old front back")
    assert window("tabs.second")["is_minimized"]

    # The front leaves: the other member keeps the tile, the leaver gets one of its own.
    ipc.action("tab_group_leave", {"id": first})
    settled()
    assert window("tabs.first").get("tab_group_front") is None and window("tabs.second").get("tab_group_front") is None
    assert not window("tabs.first")["is_minimized"] and not window("tabs.second")["is_minimized"]

    def overlap(one, two):
        (ax, ay, aw, ah), (bx, by, bw, bh) = box(one), box(two)
        return ax < bx + bw and bx < ax + aw and ay < by + bh and by < ay + ah

    wait_for(lambda: not overlap("tabs.first", "tabs.second") and not overlap("tabs.first", "tabs.third")
             and not overlap("tabs.second", "tabs.third"), "the window that left got no tile of its own")
    print("PASS: tab groups on a tiling desktop: the front takes the group's tile")


def between_apps(ipc, window, start, chips, settled, tmp, process, clients):
    """One tab at a time between applications' windows (phase 2)."""
    # Titles tell windows apart: a torn-off tab's window has its app id.
    del window, chips, process, clients

    def log(name):
        return (tmp / f"{name}.log").read_text()

    left = start("tabs.left", strip="a1 a2 a3")
    right = start("tabs.right", strip="r1 r2")
    settled()
    # Wide enough for every tab: the widget tree lists only the tabs shown,
    # and a tab is at least 85 px.
    for wid in (left, right):
        ipc.action("set_window_size", {"id": wid, "width": 900, "height": 200})
    ipc.action("move_window_to", {"id": right, "x": 60, "y": 60})
    ipc.action("move_window_to", {"id": left, "x": 60, "y": 400})
    settled()

    def titled(title):
        return next((w for w in ipc.get_windows() if w.get("title") == title), None)

    def tabs(wid):
        """The strip `wid` shows, in order: (title, global box) per tab."""
        widgets = ipc.get_widget_tree(f"window/{wid}")["widgets"]
        return [(w["label"], w["global_box"]) for w in widgets
                if w["name"].startswith("tab/") and not w["name"].endswith("/close")]

    def titles(wid):
        return [title for title, _ in tabs(wid)]

    def expect_strip(wid, expected, why):
        try:
            wait_for(lambda: titles(wid) == expected, why)
        except AssertionError:
            raise AssertionError(f"{why}: {titles(wid)}, expected {expected}")

    def tab_box(wid, title):
        return next(b for t, b in tabs(wid) if t == title)

    def drag_tab(wid, title, to_x, to_y):
        """Presses tab `title` of window `wid`, takes it out of the window
        well below its strip, and releases it at `to_x`, `to_y`."""
        ipc.action("focus_window", {"id": wid})
        settled()
        b = tab_box(wid, title)
        x, y = b["x"] + min(18, b["width"] // 2), b["y"] + b["height"] // 2
        ipc.move_cursor(x, y)
        ipc.pointer_button(0x110, True)
        ipc.move_cursor(x + 12, y)
        ipc.move_cursor(x + 12, y + 4 * b["height"])
        ipc.move_cursor(to_x, to_y)
        ipc.wait_for_frame()
        ipc.pointer_button(0x110, False)
        settled()

    def after(wid, title):
        """A point over the right end of tab `title`: the marker goes after it."""
        b = tab_box(wid, title)
        return b["x"] + b["width"] - 3, b["y"] + b["height"] // 2

    def before(wid, title):
        b = tab_box(wid, title)
        return b["x"] + 3, b["y"] + b["height"] // 2

    expect_strip(left, ["a1", "a2", "a3"], "the left window did not show its tabs")
    expect_strip(right, ["r1", "r2"], "the right window did not show its tabs")

    # a3 onto the end of the other client's strip: its client tears it off
    # and the new window joins the right window's group, in front.
    drag_tab(left, "a3", *after(right, "r2"))
    wait_for(lambda: "tear_off" in log("tabs.left"), "dropping a3 on another client's strip asked for no tear-off")
    torn = wait_for(lambda: titled("tabs.left #1"), "the torn-off tab opened no window")["id"]
    try:
        wait_for(lambda: titled("tabs.left #1").get("tab_group_front") == torn, "the torn-off tab's window did not join in front")
    except AssertionError:
        raise AssertionError(f"not joined: {[(w['title'], w.get('tab_group_front'), w.get('tab_group_index'), w['is_minimized'], w['x'], w['y']) for w in ipc.get_windows()]}")
    assert titled("tabs.right")["tab_group_front"] == torn and titled("tabs.right")["is_minimized"]
    assert titled("tabs.right")["tab_group_index"] == 0 and titled("tabs.left #1")["tab_group_index"] == 1
    expect_strip(torn, ["r1", "r2", "a3"], "the group's strip does not end with the moved tab")
    expect_strip(left, ["a1", "a2"], "the moved tab stayed in its old window")

    # a2 onto the a3 segment: the same client's window, inside a group,
    # takes it with drop_on at the exact place, after a3.
    drag_tab(left, "a2", *after(torn, "a3"))
    wait_for(lambda: "drop_on" in log("tabs.left"), "a2 over its own client's segment asked for no drop_on")
    expect_strip(torn, ["r1", "r2", "a3", "a2"], "drop_on into the group's segment did not land after a3")
    expect_strip(left, ["a1"], "a2 stayed in its old window")
    assert titled("tabs.left #1")["tab_group_front"] == torn

    # And back: a2 out of the group onto its first window's strip.
    drag_tab(torn, "a2", *after(left, "a1"))
    expect_strip(left, ["a1", "a2"], "a2 did not move back")
    expect_strip(torn, ["r1", "r2", "a3"], "a2 stayed in the group")

    # The other way round: r1, from inside the group, onto the start of
    # the left window's strip. Its new window comes first in a new group.
    drag_tab(torn, "r1", *before(left, "a1"))
    back = wait_for(lambda: titled("tabs.right #1"), "r1 opened no window")["id"]
    wait_for(lambda: titled("tabs.right #1").get("tab_group_front") == back, "r1's window did not join the left window's group")
    assert titled("tabs.right #1")["tab_group_index"] == 0 and titled("tabs.left")["tab_group_index"] == 1
    expect_strip(back, ["r1", "a1", "a2"], "r1 did not join at the start of the strip")
    expect_strip(torn, ["r2", "a3"], "r1 stayed in its old group")

    def reorder(wid, title, to_x):
        """Drags tab `title` along the strip, never leaving it, to `to_x`."""
        b = tab_box(wid, title)
        x, y = b["x"] + min(18, b["width"] // 2), b["y"] + b["height"] // 2
        ipc.move_cursor(x, y)
        ipc.pointer_button(0x110, True)
        ipc.move_cursor(x + 12, y)
        ipc.move_cursor(to_x, y)
        ipc.wait_for_frame()
        ipc.pointer_button(0x110, False)
        settled()

    # Reordering inside a group's strip crosses applications too: r1, its
    # window's only tab, past the other client's tabs moves its window.
    reorder(back, "r1", after(back, "a2")[0])
    expect_strip(back, ["a1", "a2", "r1"], "reordering a window's only tab past another client's did not move it")
    assert titled("tabs.right #1")["tab_group_index"] == 1 and titled("tabs.left")["tab_group_index"] == 0
    # a1 past r1: one tab of several leaves its window and joins at the end.
    reorder(back, "a1", after(back, "r1")[0])
    moved = wait_for(lambda: titled("tabs.left #2"), "reordering a1 past another client's tab opened no window")["id"]
    wait_for(lambda: titled("tabs.left #2").get("tab_group_index") == 2, "a1's window did not join at the end")
    expect_strip(moved, ["a2", "r1", "a1"], "reordering a1 past r1 did not put it last")

    # A whole group moved by its titlebar onto another group's strip joins
    # it with every member, at the end, in front.
    ipc.action("focus_window", {"id": torn})
    settled()
    debug = ipc.get_window_debug(torn)
    last = tab_box(torn, "a3")
    # The titlebar past the last tab and the new-tab button: empty, it moves the window.
    grab_x = last["x"] + last["width"] + 120
    grab_y = debug["chrome_box"]["y"] + debug["titlebar_height"] // 2
    assert grab_x < debug["chrome_box"]["x"] + debug["chrome_box"]["width"] - 160, (grab_x, debug["chrome_box"])
    to_x, to_y = after(moved, "a1")
    ipc.move_cursor(grab_x, grab_y)
    ipc.pointer_button(0x110, True)
    for step in range(1, 9):
        ipc.move_cursor(grab_x + (to_x - grab_x) * step // 8, grab_y + (to_y - grab_y) * step // 8)
    ipc.wait_for_frame()
    ipc.pointer_button(0x110, False)
    settled()
    try:
        wait_for(lambda: all(titled(t).get("tab_group_front") == torn for t in
                             ("tabs.left", "tabs.left #1", "tabs.left #2", "tabs.right", "tabs.right #1")),
                 "moving a group by its titlebar onto a strip did not join it")
    except AssertionError:
        raise AssertionError(f"not joined: {[(w['title'], w.get('tab_group_front'), w.get('tab_group_index')) for w in ipc.get_windows()]}")
    expect_strip(torn, ["a2", "r1", "a1", "r2", "a3"], "the moved group's tabs did not join at the end")
    print("PASS: tab groups between applications: a tab joins another client's group, moves within its own client's segment, and back; reordering crosses clients; a moved window joins a strip")


def maximized_handoff(ipc, window, start, chips, settled, tmp, process, clients):
    """A committed sized buffer, not merely a configure ACK, reveals the new front."""
    del chips, process
    first = start("tabs.front", strip="Front")
    target = start("tabs.target", strip="Target")
    slow = start("tabs.slow", strip="Slow")
    for wid in (target, slow):
        ipc.action("tab_group_join", {"id": wid, "into": first})
    ipc.focus_window(first)
    ipc.maximize(first)
    settled()

    def frame(wid):
        return ipc.get_window_debug(wid)["chrome_box"]

    def select(wid, title):
        tree = ipc.get_widget_tree(f"window/{wid}")["widgets"]
        tab = next(w["global_box"] for w in tree if w["name"].startswith("tab/") and w["label"] == title)
        ipc.click_at(tab["x"] + min(18, tab["width"] // 2), tab["y"] + tab["height"] // 2)

    def command(name, verb):
        child = clients[name]
        child.stdin.write(verb + "\n")
        child.stdin.flush()
        wait_for(lambda: f"ack {verb}\n" in (tmp / f"{name}.log").read_text(), verb)

    def held(name):
        return "held_size" in (tmp / f"{name}.log").read_text()

    original = frame(first)
    command("tabs.target", "hold-size")
    select(first, "Target")
    wait_for(lambda: held("tabs.target"), "hidden target did not receive a size configure")
    assert window("tabs.front")["is_focused"] and window("tabs.target")["is_minimized"]
    assert frame(first) == original
    command("tabs.target", "ack-held-size")
    ipc.wait_for_frame()
    assert window("tabs.front")["is_focused"] and window("tabs.target")["is_minimized"], "ACK alone switched the tab"

    command("tabs.target", "release-held-size")
    wait_for(lambda: window("tabs.target")["is_focused"], "correctly sized target did not take focus")
    assert frame(target) == original, (frame(target), original)
    assert window("tabs.front")["is_minimized"]

    command("tabs.slow", "hold-size")
    select(target, "Slow")
    wait_for(lambda: held("tabs.slow"), "second target did not receive a size configure")
    # Timeout sends the old size back to the hidden client. Its first hold
    # remains in the log; cancellation should leave the current front as is.
    time.sleep(0.7)
    command("tabs.slow", "release-held-size")
    ipc.wait_for_frame()
    assert window("tabs.target")["is_focused"] and window("tabs.slow")["is_minimized"], "late commit switched the tab"
    assert frame(target) == original
    print("PASS: maximized tab handoff waits for size, keeps the frame, and ignores a timed-out commit")


def scrolling_detach(ipc, window, start, chips, settled, tmp, process, clients):
    """Tearing a window tab off a scrolling tile leaves both in the strip."""
    terminal = start("tabs.strip-terminal", strip="First Second Third")
    files = start("tabs.strip-files")
    settled()
    ipc.action("tab_group_join", {"id": files, "into": terminal})
    ipc.action("restore_window", {"id": files})
    settled()
    wait_for(lambda: window("tabs.strip-files").get("tab_group_front") == files,
             "Files did not become the group's shown member")

    widgets = ipc.get_widget_tree(f"window/{files}")["widgets"]
    tab = next(w["global_box"] for w in widgets
               if w["name"].startswith("tab/") and not w["name"].endswith("/close")
               and w.get("label") == "tabs.strip-files" and w["visible"])
    x, y = tab["x"] + tab["width"] // 2, tab["y"] + tab["height"] // 2
    frame = ipc.get_window_debug(files)["chrome_box"]
    # Drop inside the body, well away from any tab strip and far below the
    # top of a scrolling column. Coordinates come from live window geometry.
    drop_y = frame["y"] + frame["height"] // 2
    assert drop_y > y + 2 * tab["height"], (frame, tab)
    ipc.move_cursor(x, y)
    ipc.pointer_button(0x110, True)
    # Start the drag along the horizontal strip; vertical travel alone
    # leaves the tab in its pressed (click) state.
    drag_x = x + tab["width"] // 4
    ipc.move_cursor(drag_x, y)
    ipc.move_cursor(drag_x, y + 2 * tab["height"])
    ipc.move_cursor(drag_x, drop_y)
    ipc.wait_for_frame()
    ipc.pointer_button(0x110, False)
    settled()

    a, b = window("tabs.strip-terminal"), window("tabs.strip-files")
    assert not a.get("tab_group_front") and not b.get("tab_group_front"), (a, b)
    assert not a["is_minimized"] and not b["is_minimized"], (a, b)
    assert a["placement"] == b["placement"] == "automatic", (a, b)
    frames = sorted((ipc.get_window_debug(w)["chrome_box"] for w in (terminal, files)),
                    key=lambda rect: rect["x"])
    left, right = frames
    assert left["y"] == right["y"] and left["x"] + left["width"] <= right["x"], frames
    print("PASS: a mixed tab tear-off stays in the scrolling strip without refocusing")


def border_close(ipc, window, start, chips, settled, tmp, process, clients):
    """Close is separate from the tab targets and uses normal group close."""
    first = start("tabs.border-first", strip="First Second Third Fourth")
    second = start("tabs.border-second", strip="Another")
    ipc.action("tab_group_join", {"id": second, "into": first})
    ipc.focus_window(first)
    settled()
    nodes = ipc.get_widget_tree(f"window/{first}")["widgets"]
    close = next(w for w in nodes if w["name"] == "close" and w["visible"])
    tabs = [w for w in nodes if w["name"].startswith(("tab/", "tab_")) and w["visible"]]
    assert tabs, nodes
    assert all(w["box"]["x"] + w["box"]["width"] <= close["box"]["x"] for w in tabs), nodes
    assert not any(w["name"] in {"maximize", "minimize", "restore"} for w in nodes), nodes
    ipc.click_widget(close["path"])
    wait_for(lambda: not window("tabs.border-first") and not window("tabs.border-second"),
             "the Border close button did not close the window group")
    print("PASS: Border close stays to the right of the tabs and closes the group")


def scrolling_join(ipc, window, start, chips, settled, tmp, process, clients):
    """Joining adjacent tiles at the end of the strip must not overlap the first tile."""
    browser_app, terminal_app, files_app = ("tabs.join-browser", "tabs.join-terminal", "tabs.join-files")
    browser = start(browser_app)
    terminal = start(terminal_app, strip="One Two Three")
    files = start(files_app)
    ipc.focus_window(files)
    settled()

    def strip():
        workspace = window(files_app)["workspace_id"]
        return next(w for w in ipc.get_workspaces() if w["id"] == workspace)

    def frame(wid):
        return ipc.get_window_debug(wid)["chrome_box"]

    def tab(wid, fixture_label):
        # Each fixture publishes a unique, untranslated tab identity.
        matches = [w for w in ipc.get_widget_tree(f"window/{wid}")["widgets"]
                   if w["name"].startswith("tab/") and not w["name"].endswith("/close")
                   and w["visible"] and w.get("label") == fixture_label]
        assert len(matches) == 1, (wid, fixture_label, matches)
        return matches[0]["global_box"]

    before = strip()
    assert before["direction"] == "horizontal" and before["view"] > 0
    assert len(before["columns"]) == 3
    old_files = frame(files)
    old_browser = frame(browser)
    assert old_browser["width"] == frame(terminal)["width"] == old_files["width"]
    assert old_browser["x"] + old_browser["width"] <= ipc.get_outputs()[0]["x"]
    terminal_order = window(terminal_app)["workspace_order"]
    source, target = tab(files, files_app), tab(terminal, "Two")
    sx, sy = source["x"] + source["width"] // 2, source["y"] + source["height"] // 2
    tx, ty = target["x"] + target["width"] // 2, target["y"] + target["height"] // 2
    step = min(source["width"] // 3, max(12, source["height"]))
    assert step >= 12, source

    ipc.move_cursor(sx, sy)
    ipc.pointer_button(0x110, True)
    try:
        ipc.move_cursor(sx + step, sy)  # Start the drag along the source strip.
        ipc.move_cursor(sx + step, sy + 4 * source["height"])
        ipc.move_cursor(tx, ty)
        ipc.wait_for_frame()
    finally:
        ipc.pointer_button(0x110, False)
    wait_for(lambda: window(files_app).get("tab_group_front") == files and window(terminal_app)["is_minimized"],
             "Files did not join Terminal as the front tab")
    settled()

    assert window(files_app)["workspace_order"] == terminal_order
    assert strip()["view"] == 0, strip()
    left, right = frame(browser), frame(files)
    assert (right["x"], right["y"]) == (old_files["x"], old_files["y"]), (left, right, old_files)
    assert left["x"] + left["width"] <= right["x"], (left, right)
    print("PASS: joining scrolling tabs keeps the group in its column without overlap", flush=True)


def run_scrolling_join():
    run_session("rediwm-tab-groups-scrolling-join-",
                'desktop_mode = "scrolling"\nwindow_controls = "border"\n'
                'scroll_column_width = 0.5\nscroll_center = "never"\nwindow_gap = 8\n',
                scrolling_join)


def run():
    run_scrolling_join()
    run_session("rediwm-tab-groups-", "", canvas)
    run_session("rediwm-tab-groups-between-", "", between_apps)
    run_session("rediwm-tab-groups-tiled-", 'desktop_mode = "tiling"\nwindow_gap = 8\n', tiled)
    run_session("rediwm-tab-groups-scrolling-detach-", 'desktop_mode = "scrolling"\nwindow_controls = "border"\n', scrolling_detach)
    run_session("rediwm-tab-groups-maximized-", 'desktop_mode = "canvas"\n', maximized_handoff)


if __name__ == "__main__":
    if "--scrolling-join-only" in sys.argv:
        run_scrolling_join()
    elif "--scrolling-detach-only" in sys.argv:
        run_session("rediwm-tab-groups-scrolling-detach-", 'desktop_mode = "scrolling"\nwindow_controls = "border"\n', scrolling_detach)
    elif "--border-close-only" in sys.argv:
        run_session("rediwm-tab-groups-border-close-", 'desktop_mode = "classic"\nwindow_controls = "border"\n', border_close)
    elif "--maximized-handoff-only" in sys.argv:
        run_session("rediwm-tab-groups-maximized-", 'desktop_mode = "canvas"\n', maximized_handoff)
    else:
        run()
