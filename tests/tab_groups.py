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
Top is the group's, and undoing a tab switch switches back."""
import os
from pathlib import Path
import subprocess
import tempfile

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
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock")), None), "display")
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
                env.pop("WAYLAND_DEBUG", None)

                def window(name):
                    return next((w for w in ipc.get_windows() if w["app_id"] == name), None)

                def start(name, extra_env=None):
                    path = tmp / f"{name}.log"
                    with path.open("w") as out:
                        child = subprocess.Popen([str(tmp / "tabs-client"), name, "5"], env=dict(env, **(extra_env or {})),
                                                 stdin=subprocess.PIPE, stdout=out, stderr=out, text=True)
                    clients[name] = child
                    wait_for(lambda: "ready\n" in path.read_text(), f"{name} failed to start")
                    wait_for(lambda: window(name), f"{name} did not map")
                    child.stdin.write(f"publish {name}\n")
                    child.stdin.flush()
                    wait_for(lambda: "ack publish" in path.read_text(), f"{name} did not publish")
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

    # The front leaves: it stays shown, and its left neighbour takes the group's place.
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


def run():
    run_session("rediwm-tab-groups-", "", canvas)
    run_session("rediwm-tab-groups-tiled-", 'desktop_mode = "tiling"\nwindow_gap = 8\n', tiled)


if __name__ == "__main__":
    run()
