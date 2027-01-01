#!/usr/bin/env python3
"""The scrolling desktop mode, and the tiled layout kept across mode switches."""
from wayland_test_socket import wayland_display_name
import json
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile

from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from wlr_protocols import compile_fixture


class Session:
    """One headless compositor with the test client built beside it."""

    def __init__(self, tmp, config, outputs=1, state=None, binary=None, env_extra=None, scale=None):
        self.tmp = tmp
        self.clients = {}
        private = {key: str(tmp / key) for key in ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME")}
        self.process, self.log = spawn_compositor(tmp, outputs=str(outputs), config_content=config, binary=binary,
            renderer=os.getenv("REDIWM_TEST_RENDERER", "gles2"), scale=scale or os.getenv("REDIWM_TEST_SCALE", "1"),
            env_extra={**private, "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent-scroll-bus",
                       "XDG_STATE_HOME": str(state or tmp / "state"), **(env_extra or {})})
        self.ipc = IPCClient(tmp, timeout=15).__enter__()
        self.ipc.require_renderer()
        self.ipc.wait_for("wallpaper_presented", timeout_ms=10000)
        display = wayland_display_name(tmp)
        self.env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
            XDG_STATE_HOME=str(state or tmp / "state"), REDIWM_TEST_DECORATION="server")

    def launch(self, name, stdout=subprocess.DEVNULL, stdin=None, **env):
        child = subprocess.Popen([str(self.tmp / "client"), "--app-id", name], env={**self.env, **env},
            stdin=stdin, stdout=stdout, stderr=subprocess.DEVNULL)
        self.clients[name] = child
        return wait_for(lambda: next((w["id"] for w in self.ipc.get_windows() if w["app_id"] == name), None), "map " + name)

    def close(self, name):
        stop_process(self.clients.pop(name))

    def window(self, id):
        return next(w for w in self.ipc.get_windows() if w["id"] == id)

    def frame(self, id):
        box = self.ipc.get_window_debug(id)["chrome_box"]
        return tuple(round(box[k]) for k in ("x", "y", "width", "height"))

    def workspace(self, id):
        return next(w for w in self.ipc.get_workspaces() if w["id"] == id)

    def settled(self, id):
        self.ipc.wait_for("window_geometry_settled", window_id=id, timeout_ms=10000)

    def settle_all(self):
        for window in self.ipc.get_windows():
            self.settled(window["id"])

    def shown(self, id):
        output = self.ipc.get_outputs()[0]
        x, _, width, _ = self.frame(id)
        return x < output["x"] + output["logical_width"] and x + width > output["x"]

    def set_mode(self, mode):
        self.ipc.action("set_desktop_mode", {"mode": mode, "persist": False})
        layout = {"canvas": None, "tiling": "split", "scrolling": "scrolling"}[mode]
        wait_for(lambda: self.ipc.get_workspaces()[0]["name"] == "Canvas" if layout is None
                 else self.ipc.get_workspaces()[0]["layout"] == layout, "mode " + mode)
        self.ipc.wait_for_frame()

    def chord(self, key, shift=False, ctrl=False):
        self.ipc.key(125, True)
        if shift: self.ipc.key(42, True)
        if ctrl: self.ipc.key(29, True)
        self.ipc.key_press(key)
        if ctrl: self.ipc.key(29, False)
        if shift: self.ipc.key(42, False)
        self.ipc.key(125, False)

    def stop(self):
        for child in self.clients.values(): stop_process(child)
        self.clients = {}
        self.ipc.__exit__(None, None, None)
        stop_process(self.process)
        self.log.close()

    def dump_log(self):
        print((self.tmp / "compositor.log").read_text()[-6000:])


BASE = '''[compositor]
xwayland = false
desktop_mode = "{mode}"
window_gap = 8
'''
MOTION_OFF = '''[animations]
enabled = false
'''


def mode_memory():
    """Switching to Canvas and back keeps the tiled layout (plan fix 7)."""
    with tempfile.TemporaryDirectory(prefix="rediwm-mode-memory-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = Session(tmp, BASE.format(mode="tiling") + MOTION_OFF)
        try:
            ipc = s.ipc
            a = s.launch("memory-a")
            b = s.launch("memory-b")
            wait_for(lambda: s.frame(a)[0] < s.frame(b)[0], "two tiles")
            ipc.action("tiling_action", {"action": "resize_split_right", "id": a})
            ipc.action("tiling_action", {"action": "resize_split_right", "id": a})
            wait_for(lambda: s.frame(a)[2] > s.frame(b)[2], "a wider than b")
            c = s.launch("memory-c")
            ipc.action("move_to_workspace", {"id": c, "workspace": 2})
            ipc.action("set_workspace_layout", {"workspace": 4, "layout": "floating"})
            ipc.action("set_workspace_layout", {"workspace": 3, "layout": "scrolling"})
            ipc.action("switch_workspace", {"workspace": 1})
            for id in (a, b): s.settled(id)
            before = {id: s.frame(id) for id in (a, b)}
            nodes = s.workspace(1)["nodes"]
            ipc.action("switch_workspace", {"workspace": 2})
            s.settled(c)
            c_before = s.frame(c)

            s.set_mode("canvas")
            assert all(w["workspace_id"] == 1 for w in ipc.get_windows())
            d = s.launch("memory-d")
            s.launch("memory-e")
            s.close("memory-e")
            wait_for(lambda: all(w["app_id"] != "memory-e" for w in ipc.get_windows()), "e closed")

            # Super+Shift+W returns to the tiled mode used last, as it was.
            s.chord("w", shift=True)
            wait_for(lambda: ipc.get_workspaces()[0]["name"] != "Canvas", "back to workspaces")
            assert ipc.get_workspaces()[0]["layout"] == "split"
            assert next(w["id"] for w in ipc.get_workspaces() if w["is_focused"]) == 2
            assert s.window(c)["workspace_id"] == 2 and s.window(a)["workspace_id"] == 1 == s.window(b)["workspace_id"]
            assert s.workspace(4)["layout"] == "floating" and s.workspace(3)["layout"] == "scrolling", ipc.get_workspaces()
            # The window opened on the canvas joins the shown workspace as a new tile.
            assert s.window(d)["workspace_id"] == 2, s.window(d)
            wait_for(lambda: s.frame(c)[2] < c_before[2], "new window shares workspace 2")
            ipc.action("switch_workspace", {"workspace": 1})
            for id in (a, b): s.settled(id)
            assert {id: s.frame(id) for id in (a, b)} == before, (before, {id: s.frame(id) for id in (a, b)})
            assert s.workspace(1)["nodes"] == nodes, (nodes, s.workspace(1)["nodes"])

            # Each tiled mode is remembered: Scrolling comes back from Canvas too.
            s.set_mode("scrolling")
            assert s.workspace(1)["layout"] == "scrolling" and s.workspace(4)["layout"] == "floating"
            s.chord("w", shift=True)
            wait_for(lambda: ipc.get_workspaces()[0]["name"] == "Canvas", "canvas again")
            s.chord("w", shift=True)
            wait_for(lambda: ipc.get_workspaces()[0].get("layout") == "scrolling", "back to scrolling")
            assert s.process.poll() is None
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: tiled layout kept across Canvas", flush=True)


def mode_entry():
    """An existing stack joins the strip except where settings opt out."""
    with tempfile.TemporaryDirectory(prefix="rediwm-scroll-entry-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        hints = tmp / "fixed.hints"
        hints.write_text("240 160 240 160")
        config = BASE.format(mode="canvas") + 'floating_apps = ["entry-app-float"]\n' + MOTION_OFF + '''
[keybinds]
"Super+F11" = "tile_left"
[[window_rules]]
app_id = "entry-rule-float"
floating = true
'''
        s = Session(tmp, config)
        try:
            ipc = s.ipc
            snapped = s.launch("entry-snapped")
            s.chord("F11")
            maximized = s.launch("entry-maximized")
            ipc.maximize(maximized)
            fullscreen = s.launch("entry-fullscreen")
            ipc.fullscreen(fullscreen)
            fixed = s.launch("entry-fixed", REDIWM_TEST_CONSTRAINTS=str(hints))
            floats = [s.launch(name) for name in ("entry-app-float", "entry-rule-float")]
            s.settle_all()
            original = {snapped: "manual", maximized: "maximized", fullscreen: "fullscreen"}
            assert all(s.window(id)["placement"] == value for id, value in original.items())

            def check_strip():
                ids = [snapped, maximized, fullscreen, fixed]
                wait_for(lambda: all(s.window(id)["placement"] == "automatic" for id in ids), "existing windows join the strip")
                s.settle_all()
                frames = sorted((s.frame(id), id) for id in ids)
                assert all(a[0] + a[2] <= b[0] for (a, _), (b, _) in zip(frames, frames[1:])), frames
                assert all(s.window(id)["placement"] == "floating" for id in floats)
                box = ipc.get_window_debug(fixed)["client_box"]
                assert (box["width"], box["height"]) == (240, 160), box
                ipc.focus_window(frames[0][1])
                for _, id in frames[1:]:
                    s.chord("Right")
                    assert ipc.get_focused_window()["id"] == id
                s.settle_all()
                assert s.shown(frames[-1][1])

            s.set_mode("scrolling")
            check_strip()
            s.set_mode("canvas")
            s.settle_all()
            assert all(s.window(id)["placement"] == value for id, value in original.items())

            s.set_mode("tiling")
            floating_workspace = s.launch("entry-floating-workspace")
            ipc.action("move_to_workspace", {"id": floating_workspace, "workspace": 2})
            ipc.action("set_workspace_layout", {"workspace": 2, "layout": "floating"})
            ipc.action("move_window_to", {"id": fixed, "x": 12, "y": 12})
            s.set_mode("scrolling")
            check_strip()
            assert s.workspace(2)["layout"] == "floating" and s.window(floating_workspace)["placement"] == "floating"
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: existing windows join the strip and configured floats stay out", flush=True)


def entry_keys():
    with tempfile.TemporaryDirectory(prefix="rediwm-scroll-entry-keys-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = Session(tmp, BASE.format(mode="tiling") + MOTION_OFF)
        try:
            s.launch("entry-first")
            middle = s.launch("entry-middle")
            last = s.launch("entry-last")
            s.settle_all()
            assert s.ipc.get_focused_window()["id"] == last

            # Send the mode switch and Super+Left in one IPC dispatch, before
            # the Wayland event loop can run the scheduled tiling reflow.
            requests = [
                ("set_desktop_mode", {"mode": "scrolling", "persist": False}),
                ("key", {"keycode": 125, "pressed": True}),  # Super
                ("key", {"keycode": 105, "pressed": True}),  # Left
                ("key", {"keycode": 105, "pressed": False}),
                ("key", {"keycode": 125, "pressed": False}),
                ("focused_window", {}),
            ]
            lines = [json.dumps({"version": 1, "command": cmd, "params": params}) for cmd, params in requests]
            replies = [s.ipc.send_raw("\n".join(lines))]
            replies.extend(json.loads(s.ipc.reader.readline()) for _ in lines[1:])
            assert all("Ok" in reply for reply in replies), replies
            focused = replies[-1]["Ok"]["FocusedWindow"]
            assert focused["id"] == middle, focused
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: the first arrow after switching mode uses the new strip", flush=True)


def workspace_entry():
    with tempfile.TemporaryDirectory(prefix="rediwm-scroll-workspace-entry-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="tiling") + 'floating_apps = ["entry-float"]\n' + MOTION_OFF + '''
[keybinds.workspace]
"Super+F11" = "tile_left"
'''
        s = Session(tmp, config)
        try:
            floating = s.launch("entry-float")
            ids = [s.launch(name) for name in ("entry-first", "entry-middle", "entry-last")]
            for id in ids:
                s.ipc.focus_window(id)
                s.chord("F11")
            s.settle_all()
            snapped = [s.frame(id) for id in ids]
            assert all(s.window(id)["placement"] == "manual" for id in ids)
            assert snapped[0] == snapped[1] == snapped[2], snapped

            def enter_scrolling():
                s.ipc.action("set_workspace_layout", {"workspace": 1, "layout": "scrolling"})
                s.ipc.wait_for_frame()
                columns = [[m["id"] for m in c["members"]] for c in s.workspace(1)["columns"]]
                assert columns == [[s.window(id)["workspace_order"]] for id in ids], columns
                assert s.window(floating)["placement"] == "floating"

            enter_scrolling()
            s.chord("z")
            s.settle_all()
            assert s.workspace(1)["layout"] == "split"
            assert all(s.window(id)["placement"] == "manual" for id in ids)
            assert [s.frame(id) for id in ids] == snapped

            s.ipc.focus_window(ids[-1])
            enter_scrolling()
            for id in reversed(ids[:-1]):
                s.chord("Left")
                assert s.ipc.get_focused_window()["id"] == id
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: snapped windows join a scrolling workspace and undo restores their snaps", flush=True)



def lattice_swaps():
    """Both the numbered grid and the Border rim use the same strip commands."""
    with tempfile.TemporaryDirectory(prefix="rediwm-lattice-swaps-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="scrolling") + 'window_controls = "border"\nwindow_grid_flick = false\n' + MOTION_OFF
        s = Session(tmp, config)
        try:
            ipc = s.ipc
            a, b, c = [s.launch(f"lattice-{name}") for name in "abc"]
            keys = {wid: s.window(wid)["workspace_order"] for wid in (a, b, c)}

            def expect_columns(expected):
                wanted = [[keys[wid] for wid in column] for column in expected]
                return wait_for(lambda: [[m["id"] for m in col["members"]]
                                         for col in s.workspace(1)["columns"]] == wanted,
                                f"strip columns did not become {expected}")

            expect_columns([[a], [b], [c]])
            ipc.action("tiling_action", {"action": "consume_left", "id": c})
            expect_columns([[a], [b, c]])

            def open_grid(wid):
                ipc.focus_window(wid)
                s.settle_all()
                x, y, w, h = s.frame(wid)
                origin = (x + w // 2, y + h // 2)
                assert ipc.hit_test(*origin)["window_id"] == wid
                ipc.move_cursor(*origin)
                s.chord("g")
                return origin

            def undo():
                s.chord("z")
                expect_columns([[a], [b, c]])

            open_grid(a)
            ipc.key_down_up(77)  # Physical KP_6 (or KP_Right with Num Lock off).
            expect_columns([[b, c], [a]])
            undo()
            open_grid(a)
            ipc.key_press("9")
            expect_columns([[b], [a, c]])
            undo()
            open_grid(a)
            ipc.key_press("3")
            expect_columns([[c], [b, a]])
            undo()

            # Right-click the opening point, which is the grid's center.
            # If it toggles to More instead of closing, Super+G below
            # closes the lingering grid, and the following 6 cannot swap.
            ipc.click_at(*open_grid(a), button=273)
            open_grid(a)
            ipc.key_press("6")
            expect_columns([[b, c], [a]])
            undo()

            # An edge hit is a geometry test: derive it from the actual
            # frame and Border thickness instead of a fixed screen point.
            ipc.focus_window(a)
            s.settle_all()
            x, y, w, h = s.frame(a)
            border = ipc.get_window_debug(a)["frame_border"]
            assert border > 0
            x = x + w - (border + 1) // 2
            y = y + h // 2
            assert ipc.hit_test(x, y)["window_id"] == a
            ipc.click_at(x, y)
            expect_columns([[b, c], [a]])

            # Mirror the order: while B/C is on the left, 7 exchanges A
            # with just the upper-left neighbor rather than the column.
            open_grid(a)
            ipc.key_press("7")
            expect_columns([[a, c], [b]])
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: Lattice keys and Border rim swap one member or a whole column", flush=True)


def border_unstack_half():
    """Start each route from two fresh tiled columns."""
    for route in ("border-6", "border-7", "border-1", "grid-7", "grid-1"):
        border_unstack_case(route)
        print(f"PASS: {route} returns a stacked tile to its own column", flush=True)


def border_unstack_case(route):
    with tempfile.TemporaryDirectory(prefix=f"rediwm-{route}-unstack-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="scrolling") + 'window_controls = "border"\nwindow_grid_flick = false\n' + MOTION_OFF
        s = Session(tmp, config)
        try:
            ipc = s.ipc
            a = s.launch("border-unstack-a")
            s.settled(a)
            b = s.launch("border-unstack-b")
            s.settle_all()
            keys = {window: s.window(window)["workspace_order"] for window in (a, b)}

            def columns():
                return [[m["id"] for m in col["members"]]
                        for col in s.workspace(1)["columns"]]

            def expect_columns(expected, step):
                wanted = [[keys[window] for window in col] for col in expected]
                try:
                    wait_for(lambda: columns() == wanted, f"{route}: {step}")
                except AssertionError as exc:
                    raise AssertionError(
                        f"{route}: {step}; expected columns {wanted!r}, got {columns()!r}; "
                        f"A frame={s.frame(a)!r}, B frame={s.frame(b)!r}, "
                        f"B placement={s.window(b)['placement']!r}"
                    ) from exc

            def click_rim(edge):
                s.settle_all()
                x, y, width, height = s.frame(b)
                rim = ipc.get_window_debug(b)["frame_border"]
                assert rim > 0
                inset = max(1, rim // 2)
                # Exercise the side legs of the L-shaped corners with real
                # pointer events, using the current visible frame.
                point = {
                    "7": (x + inset, y + height // 8),
                    "1": (x + inset, y + height - 1 - height // 8),
                    "6": (x + width - 1 - inset, y + height // 2),
                }[edge]
                hit = ipc.hit_test(*point)
                assert hit["window_id"] == b and hit["target_type"] == "chrome", (route, edge, point, hit)
                ipc.move_cursor(*point)
                state = ipc.get_input_state()
                assert state["cursor_name"] == "pointer", (route, edge, point, state)
                ipc.pointer_button(0x110, True)
                ipc.pointer_button(0x110, False)

            def press_grid(digit):
                s.settle_all()
                x, y, width, height = s.frame(b)
                ipc.move_cursor(x + width // 2, y + height // 2)
                s.chord("g")
                ipc.key_press(digit)

            expect_columns([[a], [b]], "initial columns")
            ipc.focus_window(b)
            controls, digit = route.split("-")
            action = press_grid if controls == "grid" else click_rim
            corner = "7" if digit == "6" else digit
            action(corner)
            expect_columns([[b, a]] if corner == "7" else [[a, b]], f"first {corner} creates a stack")
            action(digit)
            expect_columns([[a], [b]], f"{digit} restores the two columns")
            assert s.window(b)["placement"] == "automatic", route
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()


def border_inactive():
    """An inactive tile's rim can swap or stack it without stealing focus."""
    for gap in (0, 3, 8):
        border_inactive_with_gap(gap)


def border_inactive_with_gap(gap):
    with tempfile.TemporaryDirectory(prefix=f"rediwm-border-inactive-{gap}-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        # Also exercise focus-follows-mouse: it must not activate a window
        # when the pointer is over one of its compositor-owned rim controls.
        config = BASE.format(mode="scrolling").replace("window_gap = 8", f"window_gap = {gap}") + (
            'window_controls = "border"\nfocus_follows_mouse = true\n') + MOTION_OFF
        s = Session(tmp, config)
        try:
            ipc = s.ipc
            a, b = [s.launch(f"border-inactive-{name}") for name in "ab"]
            keys = {wid: s.window(wid)["workspace_order"] for wid in (a, b)}

            def expect_columns(expected):
                wanted = [[keys[wid] for wid in col] for col in expected]
                wait_for(lambda: [[m["id"] for m in col["members"]]
                                  for col in s.workspace(1)["columns"]] == wanted,
                         f"expected strip columns {expected}")

            def expect_focus():
                state = ipc.get_input_state()
                assert state["keyboard_focused_window_id"] == a, state

            def click_inactive_rim(edge):
                s.settle_all()
                expect_focus()
                x, y, width, height = s.frame(b)
                rim = ipc.get_window_debug(b)["frame_border"]
                assert rim > 0
                inset = max(1, rim // 2)
                # Test the actual rim; derive the segment from the live frame.
                points = {
                    "left": (x + inset, y + height // 2),
                    "right": (x + width - 1 - inset, y + height // 2),
                    "upper-left": (x + inset, y + height // 8),
                    "lower-left": (x + inset, y + height - 1 - height // 8),
                }
                point = points[edge]
                hit = ipc.hit_test(*point)
                assert hit["window_id"] == b and hit["target_type"] == "chrome", (edge, hit)
                ipc.move_cursor(*point)
                state = ipc.get_input_state()
                assert state["cursor_name"] == "pointer", (edge, state)
                expect_focus()
                ipc.pointer_button(0x110, True)
                try:
                    expect_focus()
                finally:
                    ipc.pointer_button(0x110, False)
                expect_focus()

            expect_columns([[a], [b]])
            s.settle_all()
            ax, _, aw, _ = s.frame(a)
            bx, _, _, _ = s.frame(b)
            assert bx - (ax + aw) == max(3, gap), ("unexpected Border gutter", gap, ax, aw, bx)
            ipc.focus_window(a)
            click_inactive_rim("left")
            expect_columns([[b], [a]])
            click_inactive_rim("right")
            expect_columns([[a], [b]])
            click_inactive_rim("upper-left")
            expect_columns([[b, a]])
            expect_focus()
            s.chord("z")
            expect_columns([[a], [b]])
            click_inactive_rim("lower-left")
            expect_columns([[a, b]])
            expect_focus()
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print(f"PASS: inactive Border rim swaps and stacks without taking focus at {gap}px gap", flush=True)



def border_offscreen_neighbors():
    """Border commands use the same immediate partner on and off screen."""
    for fits, direction, join in ((False, "right", False), (False, "left", False),
                                  (False, "right", True), (False, "left", True),
                                  (True, "right", True)):
        with tempfile.TemporaryDirectory(prefix="rediwm-border-neighbors-") as directory:
            tmp = Path(directory)
            build_client(tmp)
            width = 0.30 if fits else 0.50
            config = BASE.format(mode="scrolling") + (
                f'window_controls = "border"\nscroll_column_width = {width}\n'
            ) + MOTION_OFF
            s = Session(tmp, config)
            try:
                ipc = s.ipc
                a, b, c = [s.launch(f"border-neighbors-{name}") for name in "abc"]
                keys = {wid: s.window(wid)["workspace_order"] for wid in (a, b, c)}

                def columns():
                    return [[m["id"] for m in col["members"]] for col in s.workspace(1)["columns"]]

                wait_for(lambda: columns() == [[keys[a]], [keys[b]], [keys[c]]], "initial three columns")
                focused, partner = (a, c) if direction == "right" else (c, a)
                ipc.focus_window(focused)
                s.settle_all()
                assert s.shown(b) and s.shown(partner) == fits, (s.workspace(1), s.frame(b), s.frame(partner))
                view = s.workspace(1)["view"]

                # Measure the actual rim from the live frame, not screen fractions.
                x, y, w, h = s.frame(b)
                rim = ipc.get_window_debug(b)["frame_border"]
                assert rim > 0
                inset = max(1, rim // 2)
                point = (x + w - 1 - inset if direction == "right" else x + inset,
                         y + h // (8 if join else 2))
                hit = ipc.hit_test(*point)
                assert hit["window_id"] == b and hit["target_type"] == "chrome", (point, hit)
                ipc.move_cursor(*point)
                state = ipc.get_input_state()
                assert state["cursor_name"] == "pointer", state
                assert state["keyboard_focused_window_id"] == focused
                assert s.workspace(1)["view"] == view, "hover moved the viewport"
                ipc.pointer_button(0x110, True)
                ipc.pointer_button(0x110, False)

                if direction == "right":
                    wanted = [[a], [b, c]] if join else [[a], [c], [b]]
                else:
                    wanted = [[b, a], [c]] if join else [[b], [a], [c]]
                expected = [[keys[wid] for wid in col] for col in wanted]
                wait_for(lambda: columns() == expected, f"{direction} Border operation did not use its neighbor")
                s.settle_all()
                assert s.shown(b), ("result was not revealed", s.workspace(1), s.frame(b))
                assert ipc.get_input_state()["keyboard_focused_window_id"] == focused
            except Exception:
                s.dump_log()
                raise
            finally:
                s.stop()
    print("PASS: Border swaps and joins immediate neighbors regardless of viewport and keeps focus", flush=True)



def grid_and_card_offscreen_neighbors():
    """The grid and preview rims use the same immediate scrolling neighbor."""
    from ui_driver import UIDriver

    # Check both shell panels and directions, plus a corner join and a swap
    # from the numbered grid. The existing Border test covers the live rim.
    cases = (("grid", "right", False), ("grid", "left", True),
             ("start", "right", False), ("launcher", "left", True))
    for surface, direction, join in cases:
        with tempfile.TemporaryDirectory(prefix="rediwm-shared-window-command-") as directory:
            tmp = Path(directory)
            build_client(tmp)
            app_id = "neighbor-fixture"
            apps = tmp / "XDG_DATA_HOME" / "applications"
            apps.mkdir(parents=True)
            (apps / f"{app_id}.desktop").write_text(
                f"[Desktop Entry]\nType=Application\nName=Neighbor Fixture\nStartupWMClass={app_id}\n"
                f"Exec={tmp / 'client'} --app-id {app_id}\n")
            config = BASE.format(mode="scrolling") + (
                'window_controls = "border"\nscroll_column_width = 0.50\n'
                'window_grid_flick = false\n'
            ) + MOTION_OFF
            s = Session(tmp, config, env_extra={"XDG_DATA_DIRS": str(tmp / "empty")})
            try:
                ipc = s.ipc
                ids = []
                for title in ("A", "B", "C"):
                    s.clients[title] = subprocess.Popen(
                        [str(tmp / "client"), "--app-id", app_id, "--title", title],
                        env=s.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    ids.append(wait_for(lambda: next((w["id"] for w in ipc.get_windows()
                        if w["app_id"] == app_id and w["title"] == title), None), title))
                a, b, c = ids
                order = {wid: s.window(wid)["workspace_order"] for wid in ids}

                def columns():
                    return [[member["id"] for member in col["members"]]
                            for col in s.workspace(1)["columns"]]

                wait_for(lambda: columns() == [[order[wid]] for wid in ids], "initial columns")
                focused, partner = (a, c) if direction == "right" else (c, a)
                ipc.focus_window(focused)
                s.settle_all()
                assert s.shown(b) and not s.shown(partner), (surface, s.workspace(1))
                view = s.workspace(1)["view"]

                if surface == "grid":
                    x, y, w, h = s.frame(b)
                    point = (x + w // 2, y + h // 2)
                    assert ipc.hit_test(*point)["window_id"] == b
                    ipc.move_cursor(*point)
                    s.chord("g")
                    assert s.workspace(1)["view"] == view
                    ipc.key_press("6" if direction == "right" else "7")
                else:
                    ui = UIDriver(ipc)
                    ipc.wait_for("catalog_published", timeout_ms=10000)
                    ipc.action("open_start_menu" if surface == "start" else "open_launcher")
                    ipc.wait_for_panel_settled("start_menu")
                    ui.panel_click("start_menu", f"app_row_{app_id}.desktop")
                    ipc.wait_for_panel_settled("start_menu")
                    identity = f"drill_window_{b}"

                    def rim_point():
                        tree = ipc.get_widget_tree("start_menu")["widgets"]
                        nodes = [node for node in tree if node.get("semantic_id") == identity]
                        if len(nodes) != 1:
                            return None
                        box = nodes[0]["global_box"]
                        viewport = ui.panel_target("start_menu", "start_menu/results")["global_box"]
                        # The point is in the painted card rim: measured from
                        # the live box, away from its rounded corners.
                        px = box["x"] + box["width"] - 3 if direction == "right" else box["x"] + 3
                        py = round(box["y"] + box["height"] / (8 if join else 2))
                        if (nodes[0]["visible"] and viewport["x"] <= px < viewport["x"] + viewport["width"]
                                and viewport["y"] + 4 <= py < viewport["y"] + viewport["height"] - 4):
                            return round(px), py
                        ipc.move_cursor(viewport["x"] + viewport["width"] // 2,
                                        viewport["y"] + viewport["height"] // 2)
                        ipc.scroll(0, 60 if py >= viewport["y"] + viewport["height"] - 4 else -60)
                        return None

                    point = wait_for(rim_point, f"{surface} target card rim")
                    assert ipc.hit_test(*point)["target_type"] == "start_menu", (surface, point)
                    ipc.move_cursor(*point)
                    ipc.wait_for_frame()
                    assert s.workspace(1)["view"] == view, f"{surface} hover scrolled the strip"
                    ipc.click_at(*point)

                if direction == "right":
                    wanted = [[a], [b, c]] if join else [[a], [c], [b]]
                else:
                    wanted = [[b, a], [c]] if join else [[b], [a], [c]]
                expected = [[order[wid] for wid in col] for col in wanted]
                wait_for(lambda: columns() == expected, f"{surface} did not use its off-screen neighbor")
                s.settle_all()
                assert s.shown(b), (surface, "result was not revealed")
                if surface == "grid":
                    assert ipc.get_input_state()["keyboard_focused_window_id"] == focused
                else:
                    assert ipc.get_shell_state()["start_menu"]["state"] == "open", "rim activated the card"
            except Exception:
                s.dump_log()
                raise
            finally:
                s.stop()
    print("PASS: Window Grid and Start/Launcher preview rims use off-screen neighbors", flush=True)


def border_resize_seam():
    """The reserved gutter trades space without stealing rim clicks or focus."""
    from scrolling_seam_curves import base_config, shown
    with tempfile.TemporaryDirectory(prefix="rediwm-border-resize-seam-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = base_config() + 'focus_follows_mouse = true\n' + MOTION_OFF
        config += '[theme]\nborder_glow_enabled = true\nborder_glow = "#00ff00ff"\n'
        s = Session(tmp, config, env_extra={"REDIWM_THEME": str(tmp / "rediwm-config.toml")})
        try:
            ipc = s.ipc
            fixture = {"REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": "ff2468ac"}
            a, b = [s.launch(f"resize-seam-{name}", **fixture) for name in "ab"]
            ipc.focus_window(a)

            def focus():
                assert ipc.get_input_state()["keyboard_focused_window_id"] == a

            def drag(horizontal, cancel=False, pause_client=False):
                s.settle_all()
                ax, ay, aw, ah = s.frame(a)
                bx, by, bw, bh = s.frame(b)
                if horizontal:
                    assert bx - ax - aw == 3, (s.frame(a), s.frame(b))
                    x, y = ax + aw, ay + ah // 2
                    amount = aw // 8
                    target = (x + amount, y)
                else:
                    assert by - ay - ah == 3, (s.frame(a), s.frame(b))
                    x, y = ax + aw // 2, ay + ah
                    amount = ah // 8
                    target = (x, y + amount)
                ipc.move_cursor(x, y)
                assert ipc.get_input_state()["cursor_name"] == "grab", ipc.get_input_state()
                focus()
                ipc.pointer_button(0x110, True)
                slow = s.clients["resize-seam-a"]
                paused = False
                axis = "width" if horizontal else "height"
                before = ipc.get_window_debug(a)["client_box"]
                pixel_points = []
                try:
                    assert ipc.get_input_state()["cursor_name"] == "grabbing", ipc.get_input_state()
                    focus()
                    if pause_client:
                        slow.send_signal(signal.SIGSTOP)
                        paused = True
                        os.waitid(os.P_PID, slow.pid, os.WSTOPPED)
                    ipc.move_cursor(*target)
                    if horizontal:
                        expected = ((ax, ay, aw + amount, ah), (bx + amount, by, bw - amount, bh))
                    else:
                        expected = ((ax, ay, aw, ah + amount), (bx, by + amount, bw, bh - amount))
                    wait_for(lambda: (s.frame(a), s.frame(b)) == expected, "seam did not resize both tiles")
                    focus()
                    if pause_client:
                        assert ipc.get_window_debug(a)["client_box"][axis] == before[axis]
                        # Sample inside the newly exposed body and away from
                        # the pointer. Width and height drags use the same test.
                        distances = (amount // 4, 3 * amount // 4)
                        if horizontal:
                            pixel_points = [(round(before["x"] + before["width"]) + delta, ay + 3 * ah // 4)
                                            for delta in distances]
                        else:
                            pixel_points = [(ax + 3 * aw // 4, round(before["y"] + before["height"]) + delta)
                                            for delta in distances]
                        shown(ipc)
                        first, last = sample_pair(pixel_points)
                        assert first != last, ("expected an unpainted-space gradient", horizontal, first, last)
                    if cancel:
                        ipc.key(1, True)
                        ipc.key(1, False)
                        wait_for(lambda: (s.frame(a), s.frame(b)) == ((ax, ay, aw, ah), (bx, by, bw, bh)),
                                 "Escape did not restore both tile sizes")
                finally:
                    try:
                        ipc.pointer_button(0x110, False)
                    finally:
                        if paused:
                            slow.send_signal(signal.SIGCONT)
                focus()
                if pause_client:
                    wait_for(lambda: ipc.get_window_debug(a)["client_box"][axis] == before[axis] + amount,
                             "released client did not commit its final tile size")
                    ipc.move_cursor(ax + aw // 4, ay + ah // 4)

                    def repainted():
                        shown(ipc)
                        first, last = sample_pair(pixel_points)
                        return first == last

                    wait_for(repainted, "client paint did not replace the scrolling resize gradient")

            def sample_pair(points):
                colors = []
                for point in points:
                    reply = ipc.sample_pixels(*point)
                    colors.append(reply.get("SamplePixels", reply)["pixels"][0])
                return colors

            s.settle_all()
            ax, ay, aw, ah = s.frame(a)
            sx, sy = ax + aw, ay + ah // 2

            def rim_glow(x):
                shown(ipc)
                sample = ipc.sample_pixels(x, sy - 4, 2, 8)
                colors = sample.get("SamplePixels", sample)["pixels"]
                return max(((p >> 8) & 255) - max((p >> 16) & 255, p & 255) for p in colors)

            left_rim = sx - 2
            right_rim = s.frame(b)[0]
            away = (ax + aw // 2, sy)
            ipc.move_cursor(*away)
            left_rest, right_rest = rim_glow(left_rim), rim_glow(right_rim)
            ipc.move_cursor(sx - 14, sy)
            assert ipc.get_input_state()["cursor_name"] != "grab", "proximity widened the seam hit area"
            wait_for(lambda: rim_glow(left_rim) > left_rest + 10 and rim_glow(right_rim) > right_rest + 10,
                     "the two facing rims did not glow before the pointer reached the seam")
            ipc.move_cursor(*away)
            wait_for(lambda: rim_glow(left_rim) <= left_rest + 5 and rim_glow(right_rim) <= right_rest + 5,
                     "the facing rims stayed lit")

            drag(horizontal=True, pause_client=True)
            drag(horizontal=True, cancel=True)
            ipc.action("tiling_action", {"action": "consume_left", "id": b})
            # Strip membership and frame positions update before both XDG
            # clients can commit their new sizes. Wait for the actual gutter.
            def stacked_frames():
                ax, ay, aw, ah = s.frame(a)
                bx, by, bw, _ = s.frame(b)
                return ax == bx and aw == bw and by - (ay + ah) == 3

            try:
                wait_for(stacked_frames, "clients did not commit the two stacked sizes")
            except AssertionError as error:
                raise AssertionError(str(error), s.frame(a), s.frame(b), s.workspace(1)["columns"]) from error
            drag(horizontal=False, pause_client=True)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: zero-gap Border seam resizes both tiles, preserves focus, cancels cleanly and fills stale horizontal and vertical tiles", flush=True)


def border_tiled_drag():
    """A tiled rim click still acts, but dragging it cannot move the tile."""
    with tempfile.TemporaryDirectory(prefix="rediwm-border-tiled-drag-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = Session(tmp, BASE.format(mode="scrolling") + 'window_controls = "border"\n' + MOTION_OFF)
        try:
            ipc = s.ipc
            a, b = [s.launch(f"border-drag-{name}") for name in "ab"]
            ipc.focus_window(a)
            s.settle_all()
            frames = {win: s.frame(win) for win in (a, b)}
            x, y, width, height = frames[a]
            thickness = ipc.get_window_debug(a)["frame_border"]
            assert thickness > 0
            rim = (x + width // 2, y + max(1, thickness // 2))
            hit = ipc.hit_test(*rim)
            assert hit["window_id"] == a and hit["target_type"] == "chrome", hit
            for button in (0x110, 0x111):
                ipc.move_cursor(*rim)
                ipc.pointer_button(button, True)
                try:
                    ipc.move_cursor(rim[0], y + height // 2)
                    grab = ipc.get_input_state()
                    assert grab["cursor_mode"] == "passthrough" and grab.get("grabbed_window_id") is None, grab
                    # A drag that returns to the same rim must not become a click.
                    ipc.move_cursor(*rim)
                finally:
                    ipc.pointer_button(button, False)
                s.settle_all()
                assert {win: s.frame(win) for win in (a, b)} == frames
                assert not s.window(a)["is_maximized"], "the canceled drag acted as a click"
            ipc.click_at(*rim)
            wait_for(lambda: s.window(a)["is_maximized"], "a plain top rim click no longer maximizes")
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: a tiled Border rim cancels drags and still accepts clicks", flush=True)


def floating_border_quarter():
    """An explicitly floating window uses a screen quarter, even with an empty strip."""
    with tempfile.TemporaryDirectory(prefix="rediwm-scroll-border-quarter-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = Session(tmp, BASE.format(mode="scrolling") + 'window_controls = "border"\n' + MOTION_OFF)
        try:
            window = s.launch("border-quarter")
            wait_for(lambda: s.window(window)["placement"] == "automatic", "window joined the strip")
            s.ipc.action("tiling_action", {"action": "toggle_floating", "id": window})
            wait_for(lambda: s.window(window)["placement"] == "floating", "window did not float")
            # Set a known floating size, distinct from both the strip and the quarter.
            s.ipc.action("set_window_size", {"id": window, "width": 360, "height": 230})

            def client_size():
                box = s.ipc.get_window_debug(window)["client_box"]
                return box["width"], box["height"]

            wait_for(lambda: client_size() == (360, 230), "client did not commit the known floating size")
            s.ipc.wait_for_frame()
            original = s.frame(window)
            assert not s.workspace(1)["columns"], "float left a strip column"

            def click_upper_left():
                x, y, width, _ = s.frame(window)
                s.ipc.click_at(x + width // 8, y + 2)

            click_upper_left()
            wait_for(lambda: s.window(window)["placement"] == "manual", "Border quarter did not snap outside the strip")
            out = s.ipc.get_outputs()[0]

            def in_upper_left():
                x, y, width, height = s.frame(window)
                return (x, y, width, height) != original and (
                    2 * x + width < 2 * out["x"] + out["logical_width"]
                    and 2 * y + height < 2 * out["y"] + out["logical_height"])

            wait_for(in_upper_left, "window did not reach the upper-left quarter")
            assert not s.workspace(1)["columns"], "the Border quarter joined the strip"

            click_upper_left()
            wait_for(lambda: s.window(window)["placement"] == "floating", "second Border click did not restore")
            # Placement changes before the client commits its restored size.
            wait_for(lambda: s.frame(window) == original, "second Border click did not restore the original frame")
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: Border quarter snaps an explicitly floating window outside the strip and restores it", flush=True)


def floating_snap():
    """Half snaps make columns, and quarter snaps add members to them."""
    with tempfile.TemporaryDirectory(prefix="rediwm-scroll-snap-") as directory:
        tmp = Path(directory)
        compile_fixture(tmp)
        config = BASE.format(mode="scrolling") + '''floating_apps = ["snap-floating"]
[keybinds.workspace]
"Super+Shift+Right" = "tile_right"
'''
        s = Session(tmp, config)
        try:
            tiled = [s.launch("snap-" + name) for name in "abcde"]
            floating = s.launch("snap-floating")
            a, b, c, d, e = [s.window(window)["workspace_order"] for window in tiled]
            f = s.window(floating)["workspace_order"]
            original = [[a], [b], [c], [d], [e]]

            def columns():
                return [[m["id"] for m in column["members"]] for column in s.workspace(1)["columns"]]

            def show_first_two():
                s.ipc.focus_window(tiled[0])
                s.settle_all()
                assert s.shown(tiled[0]) and s.shown(tiled[1]) and not s.shown(tiled[2])

            def drag_to(x, y):
                fx, fy, fw, _ = s.frame(floating)
                s.ipc.drag(fx + fw // 2, fy + 12, x, y)

            out = s.ipc.get_outputs()[0]
            left, top = out["x"], out["y"]
            right = left + out["logical_width"] - 1
            bottom = top + out["logical_height"] - 1
            middle = top + out["logical_height"] // 2
            show_first_two()
            assert columns() == original
            assert s.window(floating)["placement"] == "floating"

            for x, y, expected, label in (
                (left, middle, [[f], [a], [b], [c], [d], [e]], "left half inserts before A"),
                (right, middle, [[a], [f], [b], [c], [d], [e]], "right half inserts after A"),
                (left, top, [[f, a], [b], [c], [d], [e]], "upper-left quarter joins above A"),
                (right, bottom, [[a], [b, f], [c], [d], [e]], "lower-right quarter joins below B"),
            ):
                drag_to(x, y)
                wait_for(lambda: columns() == expected, label)
                assert s.window(floating)["placement"] == "automatic"
                s.ipc.action("tiling_action", {"action": "toggle_floating", "id": floating})
                wait_for(lambda: columns() == original, "float restores the original column order")
                show_first_two()

            s.ipc.focus_window(floating)
            s.chord("Right", shift=True)
            wait_for(lambda: columns() == [[a], [f], [b], [c], [d], [e]], "keyboard right half inserts after A")
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: floating snaps join and create scrolling columns", flush=True)


def keyboard_strip():
    """Columns, the view following focus, strip-order keys and culling."""
    with tempfile.TemporaryDirectory(prefix="rediwm-scrolling-") as directory:
        tmp = Path(directory)
        compile_fixture(tmp)
        s = Session(tmp, BASE.format(mode="scrolling"))
        try:
            ipc = s.ipc

            def strip():
                return s.workspace(1)

            def order(id):
                return s.window(id)["workspace_order"]

            def columns():
                return [[m["id"] for m in c["members"]] for c in strip()["columns"]]

            a = s.launch("strip-a")
            b = s.launch("strip-b")
            c = s.launch("strip-c")
            s.settle_all()
            # Each window opens as a column after the focused one; none resize.
            assert columns() == [[order(a)], [order(b)], [order(c)]], strip()
            assert strip()["layout"] == "scrolling" and strip()["direction"] == "horizontal"
            assert all(col["width"] == 0.5 for col in strip()["columns"])
            assert s.frame(a)[2] == s.frame(b)[2] == s.frame(c)[2]
            # The view followed the newest column; the first one left the screen
            # and is culled (its surface is on no output), yet keeps its place.
            assert strip()["view"] > 0 and s.shown(c) and not s.shown(a), (strip(), s.frame(a))
            wait_for(lambda: ipc.get_window_debug(a)["outputs"] == [], "culled column leaves the output")
            assert s.window(a)["workspace_id"] == 1

            # Super+Left walks the strip; the view scrolls only when it must.
            view = strip()["view"]
            s.chord("Left")
            assert ipc.get_focused_window()["id"] == b and strip()["view"] == view
            s.chord("Left")
            s.settle_all()
            assert ipc.get_focused_window()["id"] == a and strip()["view"] == 0 and s.shown(a)
            wait_for(lambda: ipc.get_window_debug(a)["outputs"] != [], "revealed column shows again")
            assert not s.shown(c)

            # Fix 1: scrolling moves windows without configuring them.
            d = s.launch("strip-d")
            s.settle_all()
            assert columns() == [[order(a)], [order(d)], [order(b)], [order(c)]], strip()
            ipc.focus_window(c)
            s.settle_all()
            assert strip()["view"] > 0
            serials = {id: ipc.get_window_debug(id)["configure_serial"] for id in (b, d)}
            positions = {id: s.frame(id)[0] for id in (b, d)}
            ipc.focus_window(a)
            s.settle_all()
            assert strip()["view"] == 0
            for id in (b, d):
                assert s.frame(id)[0] > positions[id]
                assert ipc.get_window_debug(id)["configure_serial"] == serials[id]

            # Width presets and manual steps act on the focused column.
            s.chord("w")
            wait_for(lambda: strip()["columns"][0]["width"] > 0.66, "Super+W widens")
            s.chord("Right", ctrl=True)
            wait_for(lambda: strip()["columns"][0]["width"] > 0.67, "Super+Ctrl+Right steps wider")
            s.settled(a)
            width = s.frame(a)[2]
            s.chord("z")
            wait_for(lambda: s.frame(a)[2] < width, "undo the manual width")

            # D was inserted immediately after A. Consume it into A, then
            # expel it to the right and swap its column with B.
            ipc.focus_window(d)
            s.chord("bracketleft")
            wait_for(lambda: columns()[0] == [order(a), order(d)], "d joins a's column")
            s.settle_all()
            assert s.frame(a)[0] == s.frame(d)[0] and s.frame(a)[1] < s.frame(d)[1]
            s.chord("Up")
            assert ipc.get_focused_window()["id"] == a
            s.chord("Down")
            assert ipc.get_focused_window()["id"] == d
            s.chord("bracketright")
            wait_for(lambda: columns()[:2] == [[order(a)], [order(d)]], "d leaves for a column of its own")
            s.chord("Right", shift=True)
            wait_for(lambda: columns() == [[order(a)], [order(b)], [order(d)], [order(c)]], "column moved right")

            # Fix 8: a floating window stays above the strip when a tile takes focus.
            s.settle_all()
            ipc.action("tiling_action", {"action": "toggle_floating", "id": d})
            wait_for(lambda: s.window(d)["placement"] == "floating", "d floats")
            ipc.action("move_window_to", {"id": d, "x": 100, "y": 100})
            s.settle_all()
            ipc.focus_window(a)
            s.settle_all()
            fx, fy, fw, fh = s.frame(d)
            ax, ay, aw, ah = s.frame(a)
            x, y = max(fx, ax) + 10, max(fy, ay) + 40
            assert x < min(fx + fw, ax + aw) and y < min(fy + fh, ay + ah), (s.frame(d), s.frame(a))
            assert ipc.hit_test(x, y).get("window_id") == d, ipc.hit_test(x, y)
            # It stays put while the strip scrolls.
            ipc.focus_window(c)
            s.settle_all()
            assert strip()["view"] > 0 and s.frame(d)[:2] == (fx, fy)

            # A newly mapped tile also starts underneath an existing float.
            e = s.launch("strip-e", stdin=subprocess.PIPE, REDIWM_TEST_COMMANDS="1")
            s.settle_all()
            ex, ey, _, _ = s.frame(e)
            ipc.action("move_window_to", {"id": d, "x": ex + 20, "y": ey + 40})
            s.settle_all()
            assert ipc.get_focused_window()["id"] == e
            assert ipc.hit_test(ex + 55, ey + 95).get("window_id") == d

            # Client maximize and fullscreen requests expand the tile in
            # place. They still move with the strip and fill the output
            # again when approached from either side.
            saved_columns = columns()
            out = ipc.get_outputs()[0]
            normal = s.frame(e)
            usable = (out["x"], normal[1] - 8, out["logical_width"], normal[3] + 16)
            full = tuple(out[k] for k in ("x", "y", "logical_width", "logical_height"))

            def request(command, flag, expected):
                stdin = s.clients["strip-e"].stdin
                stdin.write((command + "\n").encode())
                stdin.flush()
                wait_for(lambda: ipc.get_window_debug(e)[flag] == expected, command)
                s.settle_all()

            request("maximize", "maximized", True)
            for expected in (usable, full):
                if expected == full:
                    request("fullscreen", "fullscreen", True)
                assert columns() == saved_columns
                assert s.frame(e) == expected, (s.frame(e), expected)
                assert ipc.hit_test(ex + 55, ey + 95).get("window_id") == e
                check_expanded_scrolls(s, a, c, e, expected)

            request("unfullscreen", "fullscreen", False)
            assert s.window(e)["is_maximized"] and s.frame(e) == usable
            request("unmaximize", "maximized", False)
            ipc.focus_window(e)
            s.settle_all()
            assert columns() == saved_columns, (columns(), saved_columns)
            assert s.frame(e) == normal, (s.frame(e), normal)
            assert ipc.hit_test(ex + 55, ey + 95).get("window_id") == d

            # Mapping on a different workspace leaves this one's view alone.
            before_view = strip()["view"]
            ipc.action("switch_workspace", {"workspace": 2})
            s.launch("other-workspace")
            assert strip()["view"] == before_view
            ipc.action("switch_workspace", {"workspace": 1})
            s.settle_all()
            assert strip()["view"] == before_view

            check_dialog(s, a)
            assert s.process.poll() is None
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: strip columns, view, keys, culling, move-only scrolls and the floating layer", flush=True)


def check_expanded_scrolls(s, first, last, expanded, expected):
    """An expanded tile leaves view, then arrows can reveal it again."""
    s.ipc.focus_window(last)
    assert s.workspace(1)["view"] > 0
    s.chord("Left")
    s.chord("Left")
    s.settle_all()
    assert s.ipc.get_focused_window()["id"] == first and s.workspace(1)["view"] == 0
    x, y, width, height = s.frame(first)
    assert s.ipc.hit_test(x + width // 2, y + height // 2).get("window_id") == first
    assert not s.shown(expanded), s.frame(expanded)
    wait_for(lambda: s.ipc.get_window_debug(expanded)["outputs"] == [], "expanded tile is culled")

    s.ipc.focus_window(last)
    s.chord("Right")
    s.settle_all()
    assert s.ipc.get_focused_window()["id"] == expanded and s.frame(expanded) == expected

    # A held gesture moves the expanded window without a new configure.
    s.ipc.move_cursor(expected[2] // 2, expected[3] // 2)
    serial = s.ipc.get_window_debug(expanded)["configure_serial"]
    s.ipc.action("swipe", {"phase": "begin", "fingers": 3})
    s.ipc.action("swipe", {"phase": "update", "dx": 80, "dy": 0})
    s.ipc.wait_for_frame()
    x, y, w, h = expected
    assert s.frame(expanded) == (x + 160, y, w, h), s.frame(expanded)
    assert s.ipc.get_window_debug(expanded)["configure_serial"] == serial
    s.ipc.action("swipe", {"phase": "end", "cancelled": True})
    s.settle_all()
    assert s.ipc.get_focused_window()["id"] == expanded and s.frame(expanded) == expected

    s.chord("Left")
    s.settle_all()
    assert s.ipc.get_focused_window()["id"] == last and s.shown(last)
    assert s.frame(expanded)[0] > expected[0] and s.frame(expanded)[2:] == expected[2:]
    s.ipc.focus_window(expanded)
    s.settle_all()


def check_dialog(s, first):
    """Focusing a culled modal dialog reveals its owner and keeps their offset."""
    ipc = s.ipc
    dialog_client = subprocess.Popen([str(s.tmp / "fixture"), "xdg-dialog", "modal"],
        env=s.env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    s.clients["dialogs"] = dialog_client

    def by_app(app_id):
        return next((w["id"] for w in ipc.get_windows() if w["app_id"] == app_id), None)

    dialog = wait_for(lambda: by_app("rediwm.dialog"), "dialog maps")
    owner = by_app("rediwm.dialog-owner")
    wait_for(lambda: ipc.get_focused_window()["id"] == dialog, "dialog has focus")

    def offset():
        ox, oy, _, _ = s.frame(owner)
        dx, dy, _, _ = s.frame(dialog)
        return dx - ox, dy - oy

    s.settle_all()
    relative = offset()
    ipc.focus_window(first)
    s.settle_all()
    assert not s.shown(owner) and offset() == relative
    ipc.focus_window(dialog)
    s.settle_all()
    assert s.shown(owner) and s.shown(dialog) and offset() == relative

    # Canvas and back keeps the columns and their widths.
    before = s.workspace(1)["columns"]
    s.set_mode("canvas")
    s.set_mode("scrolling")
    s.settle_all()
    assert s.workspace(1)["columns"] == before, (before, s.workspace(1)["columns"])
    assert offset() == relative, (relative, offset())


def strip_restart():
    """Real window identities, column sizes, cross weights and view survive a restart."""
    with tempfile.TemporaryDirectory(prefix="rediwm-scrolling-restart-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        names = ("restart-a", "restart-b", "restart-c", "restart-d")
        expected = None
        for phase, mode in enumerate(("scrolling", "canvas", "scrolling")):
            run = tmp / f"run{phase}"
            run.mkdir()
            (run / "client").symlink_to(tmp / "client")
            s = Session(run, BASE.format(mode=mode) + MOTION_OFF, state=tmp / "state")
            try:
                ids = {name: s.launch(name) for name in (names if phase == 0 else reversed(names))}
                if phase == 0:
                    c, d = ids["restart-c"], ids["restart-d"]
                    s.ipc.focus_window(d)
                    s.chord("bracketleft")
                    wait_for(lambda: len(s.workspace(1)["columns"]) == 3, "two members in trailing column")
                    s.ipc.focus_window(c)
                    s.chord("w")
                    s.chord("Right", ctrl=True)
                    s.chord("Down", ctrl=True)
                elif mode == "canvas":
                    s.chord("w", shift=True)
                    wait_for(lambda: s.workspace(1).get("layout") == "scrolling", "restore last tiled mode after login")

                def snapshot():
                    ws = s.workspace(1)
                    return ws["columns"], ws["view"], {name: s.window(id)["workspace_order"] for name, id in ids.items()}

                for id in ids.values():
                    s.settled(id)
                if phase == 0:
                    expected = snapshot()
                    cols, view, _ = expected
                    assert view > 0 and cols[-1]["width"] > 0.67 and cols[-1]["members"][0]["weight"] != 1, expected
                else:
                    assert snapshot() == expected, (mode, expected, snapshot())
                    assert s.ipc.get_focused_window()["app_id"] == "restart-c", (mode, s.ipc.get_focused_window())
                if phase < 2:
                    s.set_mode("canvas")  # flush the workspace snapshot with the clients still mapped
            except Exception:
                s.dump_log()
                raise
            finally:
                s.stop()
    print("PASS: restart keeps scrolling mode, columns, widths, weights and view", flush=True)


def taskbar_reorder():
    with tempfile.TemporaryDirectory(prefix="rediwm-taskbar-reorder-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="scrolling") + 'floating_apps = ["reorder-float-a", "reorder-float-b", "reorder-float-c"]\n' + MOTION_OFF
        s = Session(tmp, config)
        try:
            float_a = s.launch("reorder-float-a")
            a, b, c = (s.launch(f"reorder-{name}") for name in "abc")
            float_b = s.launch("reorder-float-b")
            float_c = s.launch("reorder-float-c")
            floats = [float_a, float_b, float_c]
            assert all(s.window(wid)["placement"] == "floating" for wid in floats)
            s.ipc.focus_window(c)

            def chips():
                return s.ipc.get_shell_state()["taskbars"][0]["chips"]

            def chip_ids():
                return [chip["window_id"] for chip in chips()]

            def expect_order(order):
                wait_for(lambda: chip_ids() == order + float_order, f"chip order {order + float_order}")
                s.settle_all()
                strip_ids = [member["id"] for column in s.workspace(1)["columns"] for member in column["members"]]
                assert strip_ids == [s.window(wid)["workspace_order"] for wid in order], (order, strip_ids)
                left, middle, right = (s.frame(wid)[0] for wid in order)
                assert left < middle < right, (order, left, middle, right)
                assert s.ipc.get_focused_window()["id"] == c

            def drag(window, neighbor, quarter):
                boxes = {chip["window_id"]: chip["box"] for chip in chips()}
                source, target = boxes[window], boxes[neighbor]
                y = source["y"] + source["height"] // 2
                s.ipc.drag(source["x"] + source["width"] // 2, y,
                           target["x"] + quarter * target["width"] // 4, y)

            wait_for(lambda: chip_ids() == [a, b, c] + floats, "floats follow the strip")
            drag(float_c, float_a, 1)
            wait_for(lambda: chip_ids() == [a, b, c, float_c, float_a, float_b], "custom float order")
            float_order = chip_ids()[3:]

            expect_order([a, b, c])
            assert not s.shown(a), s.frame(a)
            drag(c, b, 1)
            expect_order([a, c, b])
            drag(a, b, 3)
            expect_order([c, b, a])
            s.chord("Right", shift=True)
            expect_order([b, c, a])
            s.chord("z")
            expect_order([c, b, a])

            # Undo keeps one operation, so verify another swap and undo separately.
            s.ipc.action("tiling_action", {"action": "swap_right", "id": b})
            expect_order([c, a, b])
            assert not s.shown(b), s.frame(b)
            s.chord("z")
            expect_order([c, b, a])
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: taskbar drags, strip swaps and undo keep chips and windows in sync", flush=True)


def taskbar_wheel_order():
    """Wheel navigation follows live taskbar order after drag reorder and undo."""
    with tempfile.TemporaryDirectory(prefix="rediwm-taskbar-wheel-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = Session(tmp, BASE.format(mode="scrolling") + MOTION_OFF)
        try:
            ipc = s.ipc
            ids = [s.launch(f"wheel-{name}") for name in "abcde"]
            s.settle_all()

            def chips():
                return ipc.get_shell_state()["taskbars"][0]["chips"]

            def chip_ids():
                return [chip["window_id"] for chip in chips()]

            def focused():
                return ipc.get_focused_window()["id"]

            def expect_focus(expected):
                wait_for(lambda: focused() == expected, f"wheel focuses window {expected}")

            def wheel(anchor, dy, expected):
                box = next(chip["box"] for chip in chips() if chip["window_id"] == anchor)
                ipc.move_cursor(
                    box["x"] + box["width"] // 2,
                    box["y"] + box["height"] // 2,
                )
                ipc.scroll(0, dy)
                expect_focus(expected)

            def drag_before(window, neighbor):
                boxes = {chip["window_id"]: chip["box"] for chip in chips()}
                source, target = boxes[window], boxes[neighbor]
                y = source["y"] + source["height"] // 2
                ipc.drag(
                    source["x"] + source["width"] // 2,
                    y,
                    target["x"] + target["width"] // 4,
                    y,
                )

            wait_for(lambda: chip_ids() == ids, "five taskbar chips in initial order")
            ipc.focus_window(ids[0])

            # Forward navigation follows A -> B -> C -> D -> E -> A.
            for expected in ids[1:] + ids[:1]:
                wheel(ids[0], 40, expected)

            # Reverse navigation wraps A -> E -> D -> C -> B -> A.
            for expected in list(reversed(ids[1:])) + ids[:1]:
                wheel(ids[0], -40, expected)

            # A single multi-notch event advances multiple chips in order.
            ipc.focus_window(ids[0])
            wheel(ids[0], 80, ids[2])
            wheel(ids[0], -80, ids[0])

            # Drag C before B, then E before B:
            # A B C D E -> A C B D E -> A C E B D.
            drag_before(ids[2], ids[1])
            wait_for(lambda: chip_ids() == [ids[0], ids[2], ids[1], ids[3], ids[4]],
                     "drag C before B")
            drag_before(ids[4], ids[1])
            reordered = [ids[0], ids[2], ids[4], ids[1], ids[3]]
            wait_for(lambda: chip_ids() == reordered, "custom taskbar order")

            ipc.focus_window(ids[0])
            for expected in reordered[1:] + reordered[:1]:
                wheel(ids[0], 40, expected)

            for expected in list(reversed(reordered[1:])) + reordered[:1]:
                wheel(ids[0], -40, expected)

            # A strip swap changes the live chip order; undo restores it.
            ipc.action("tiling_action", {"action": "swap_right", "id": ids[4]})
            swapped = [ids[0], ids[2], ids[1], ids[4], ids[3]]
            wait_for(lambda: chip_ids() == swapped, "strip swap updates taskbar order")

            s.chord("z")
            wait_for(lambda: chip_ids() == reordered, "undo restores taskbar order")

            # Wheel navigation after undo must use the restored order.
            ipc.focus_window(ids[0])
            for expected in reordered[1:] + reordered[:1]:
                wheel(ids[0], 40, expected)

            # Multiple wheel events must advance from the newly focused chip,
            # not reuse the original focused window's position.
            ipc.focus_window(ids[0])
            wheel(ids[0], 40, reordered[1])
            wheel(ids[0], 40, reordered[2])
            wheel(ids[0], 40, reordered[3])

            # A minimized chip retains its position and is restored when
            # reached by wheel navigation.
            minimized = reordered[4]
            predecessor = reordered[3]
            ipc.minimize(minimized)
            wait_for(lambda: s.window(minimized)["is_minimized"],
                     "target window minimizes")
            ipc.focus_window(predecessor)
            wheel(ids[0], 40, minimized)
            assert not s.window(minimized)["is_minimized"], "wheel restores minimized target"

            # Closing a middle window must remove it from the live sequence.
            removed = reordered[2]
            removed_name = f"wheel-{chr(ord('a') + ids.index(removed))}"
            s.close(removed_name)
            wait_for(lambda: removed not in chip_ids(), "closed window leaves taskbar")
            remaining = [wid for wid in reordered if wid != removed]

            # A newly mapped window joins the current strip and is immediately
            # reachable through its live taskbar position.
            replacement = s.launch("wheel-f")
            wait_for(lambda: replacement in chip_ids(), "new window joins taskbar")
            live_order = chip_ids()
            assert set(live_order) == set(remaining + [replacement]), live_order

            ipc.focus_window(live_order[0])
            for expected in live_order[1:] + live_order[:1]:
                wheel(live_order[0], 40, expected)

            assert s.process.poll() is None
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: taskbar wheel follows five-window order, drag reorder, strip swap and undo", flush=True)


def cover_flow_order():
    """The cover-flow switcher's row on a scrolling desktop is the taskbar's:
    Tab steps to the chip on the right of the focused window, not to the
    previously focused one, and follows a custom chip order."""
    with tempfile.TemporaryDirectory(prefix="rediwm-cover-flow-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        # Alt+Tab and Alt+Shift+Tab come from the workspace keybind defaults.
        config = BASE.format(mode="scrolling") + 'switcher_style = "cover_flow"\n' + MOTION_OFF
        s = Session(tmp, config)
        try:
            ipc = s.ipc
            ids = [s.launch(f"flow-{name}") for name in "abcde"]
            s.settle_all()

            def chips():
                return ipc.get_shell_state()["taskbars"][0]["chips"]

            def chip_ids():
                return [chip["window_id"] for chip in chips()]

            def focused():
                return ipc.get_focused_window()["id"]

            def switch(*keys, reverse=False):
                ipc.key(56, True)
                if reverse: ipc.key(42, True)
                for key in keys: ipc.key_down_up(key)
                if reverse: ipc.key(42, False)
                ipc.key(56, False)

            def drag_before(window, neighbor):
                boxes = {chip["window_id"]: chip["box"] for chip in chips()}
                source, target = boxes[window], boxes[neighbor]
                y = source["y"] + source["height"] // 2
                ipc.drag(source["x"] + source["width"] // 2, y, target["x"] + target["width"] // 4, y)

            wait_for(lambda: chip_ids() == ids, "five taskbar chips in initial order")
            drag_before(ids[2], ids[1])
            drag_before(ids[4], ids[1])
            order = [ids[0], ids[2], ids[4], ids[1], ids[3]]
            wait_for(lambda: chip_ids() == order, "custom taskbar order")

            # MRU would go back to D; the taskbar has C right of A.
            ipc.focus_window(order[4])
            ipc.focus_window(order[0])
            switch(15)
            wait_for(lambda: focused() == order[1], "Tab takes the chip to the right")
            switch(15, 15)
            wait_for(lambda: focused() == order[3], "two Tabs go two chips right")
            switch(15, reverse=True)
            wait_for(lambda: focused() == order[2], "Shift+Tab goes left")
            switch(15, 105)  # Tab then Left: back where it started
            wait_for(lambda: focused() == order[2], "Left undoes a step")
            ipc.focus_window(order[4])
            switch(15)
            wait_for(lambda: focused() == order[0], "the row wraps")
            switch(15, 1)  # Escape keeps focus
            assert focused() == order[0]
            assert s.process.poll() is None
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print("PASS: cover-flow switcher follows the taskbar order on a scrolling desktop", flush=True)


if __name__ == "__main__":
    only = sys.argv[1] if len(sys.argv) > 1 else None
    if only in (None, "memory"): mode_memory()
    if only in (None, "entry"): mode_entry()
    if only in (None, "entry-keys"): entry_keys()
    if only in (None, "workspace-entry"): workspace_entry()
    if only in (None, "keyboard"): keyboard_strip()
    if only in (None, "floating-snap"): floating_snap()
    if only in (None, "floating-border-quarter"): floating_border_quarter()
    if only in (None, "border-unstack-half"): border_unstack_half()
    if only in (None, "border-tiled-drag"): border_tiled_drag()
    if only in (None, "border-inactive"): border_inactive()
    if only in (None, "border-offscreen-neighbors"): border_offscreen_neighbors()
    if only in (None, "grid-card-offscreen-neighbors"): grid_and_card_offscreen_neighbors()
    if only in (None, "border-resize-seam"): border_resize_seam()
    if only in (None, "border-seam-lifecycle"):
        import scrolling_seam_lifecycle
        scrolling_seam_lifecycle.main([])
    if only in (None, "border-seam-curves"):
        from scrolling_seam_curves import seam_curves, seam_mixed_cover
        seam_mixed_cover()
        for scale in (1, 1.25, 1.5):
            for direction in ("horizontal", "vertical"): seam_curves(direction, scale)
    if only in (None, "lattice-swaps"): lattice_swaps()
    if only in (None, "taskbar-reorder"): taskbar_reorder()
    if only in (None, "taskbar-wheel"): taskbar_wheel_order()
    if only in (None, "cover-flow"): cover_flow_order()
    if only in (None, "restart"): strip_restart()
    if only in (None, "outputs"):
        from scrolling_outputs import multi_output_strip
        multi_output_strip()
    if only in (None, "direction"):
        from scrolling_direction import direction_strip
        direction_strip()
    if only in (None, "gestures"):
        from scrolling_gestures import gestures
        gestures()
    if only in (None, "polish"):
        from scrolling_polish import polish
        polish()
    if only in (None, "always-on-top"):
        from scrolling_always_on_top import always_on_top
        always_on_top()
    if only == "x11" or (only is None and os.getenv("REDIWM_TEST_XWAYLAND") == "1"):
        from scrolling_xwayland import x11_strip_clicks
        x11_strip_clicks()
