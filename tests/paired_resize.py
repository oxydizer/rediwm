#!/usr/bin/env python3
"""Verify paired resize, delayed clients and Classic magnetic docking."""
import argparse
import os
from pathlib import Path
import signal
import tempfile
import time

from desktop_zoom import build_client, wait_for
from scrolling import BASE, MOTION_OFF, Session


def scenario(mode, grow_first, vertical=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-paired-resize-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        session = Session(tmp, BASE.format(mode=mode)
                          + 'window_controls = "buttons"\ninactive_dim = false\nfocus_zoom = "keep"\n' + MOTION_OFF + '''
[keybinds]
"Super+F11" = "tile_left"
"Super+F12" = "tile_right"
''', scale="1")
        ipc = session.ipc
        paused = None
        pressed = False
        try:
            fixture = {"REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": "ff2468ac"}
            first = session.launch("resize-first", **fixture)
            second = session.launch("resize-second", **fixture)
            if mode == "tiling":
                wait_for(lambda: all(session.window(w)["placement"] == "automatic"
                                     for w in (first, second)), "two automatic tiles")
                if vertical:
                    ipc.action("tiling_action", {"action": "toggle_split", "id": first})
            else:
                for window, key in ((first, "F11"), (second, "F12")):
                    ipc.focus_window(window)
                    session.chord(key)
                    wait_for(lambda: session.window(window)["placement"] == "manual", "manual half tile")
                    session.settled(window)
            session.settle_all()

            # Use the exact window geometry to locate the inward-facing rim.
            start, cross = (1, 0) if vertical else (0, 1)
            size, cross_size = start + 2, cross + 2
            size_key = "height" if vertical else "width"
            start_key = "y" if vertical else "x"

            def initial_frames():
                a, b = session.frame(first), session.frame(second)
                return (a, b) if a[start] + a[size] <= b[start] and a[cross] == b[cross] else None

            a, b = wait_for(initial_frames, f"{mode} {'vertical' if vertical else 'horizontal'} divider")
            gap = b[start] - a[start] - a[size]
            slow_id, fast_id = (first, second) if grow_first else (second, first)

            def client_size(w):
                return ipc.get_window_debug(w)["client_box"][size_key]

            slow_before, fast_before = client_size(slow_id), client_size(fast_id)
            native_client = session.clients["resize-first" if grow_first else "resize-second"]
            seam = a[start] + a[size] - 1
            middle = a[cross] + a[cross_size] // 2
            x, y = (middle, seam) if vertical else (seam, middle)
            ipc.move_cursor(x, y)
            ipc.pointer_button(272, True)
            pressed = True
            assert ipc.get_input_state()["cursor_mode"] == "resize", ipc.get_input_state()

            native_client.send_signal(signal.SIGSTOP)
            paused = native_client
            os.waitid(os.P_PID, paused.pid, os.WSTOPPED)

            def frames_follow(delta):
                first_frame, second_frame = session.frame(first), session.frame(second)
                assert first_frame[start] == a[start] and second_frame[start] + second_frame[size] == b[start] + b[size], (
                    first_frame, second_frame)
                return (first_frame[start] + first_frame[size] == a[start] + a[size] + delta
                        and second_frame[start] == b[start] + delta
                        and second_frame[start] - (first_frame[start] + first_frame[size]) == gap)

            for distance in (54, 92):
                delta = distance if grow_first else -distance
                ipc.move_cursor(x if vertical else x + delta, y + delta if vertical else y)
                ipc.wait_for_frame()
                wait_for(lambda: frames_follow(delta), "both frame edges must follow one live divider")
                assert client_size(slow_id) == slow_before
                wait_for(lambda: client_size(fast_id) < fast_before, "fast client commits while slow client is paused")

            client_start = round(ipc.get_window_debug(slow_id)["client_box"][start_key])
            fill_start = client_start + slow_before if grow_first else client_start
            inset = abs(delta) // 4
            # Sample the body away from the pointer and its resize glow.
            sample_cross = middle + a[cross_size] // 4
            sample_start = fill_start + inset
            sample_x, sample_y = (sample_cross, sample_start) if vertical else (sample_start, sample_cross)

            def fill_pixels():
                length = inset * 2 + 1
                sample = ipc.sample_pixels(sample_x, sample_y, 1 if vertical else length, length if vertical else 1)
                pixels = sample.get("SamplePixels", sample)["pixels"]
                return pixels[0], pixels[-1]

            near, far = fill_pixels()
            assert near != far, "the missing pixels should carry a gradient, not a flat strip"

            # Release before the slow client has processed any resize request.
            ipc.pointer_button(272, False)
            pressed = False
            assert frames_follow(delta), (session.frame(first), session.frame(second))
            paused.send_signal(signal.SIGCONT)
            paused = None
            session.settled(slow_id)
            session.settled(fast_id)
            assert frames_follow(delta), (session.frame(first), session.frame(second))
            wait_for(lambda: client_size(slow_id) == slow_before + abs(delta), "final slow client size")
            # A client commit can settle geometry before the next output frame.
            # Move the pointer well inside the opposite app first, so this
            # samples the app rather than the cursor or resize hover feedback.
            away = b[start] + b[size] // 2 if grow_first else a[start] + a[size] // 2
            ipc.move_cursor(x if vertical else away, away if vertical else y)
            ipc.wait_for_frame()

            def client_pixels_replace_fill():
                nonlocal after
                after = fill_pixels()
                return after[0] == after[1]

            after = ()
            try:
                wait_for(client_pixels_replace_fill, "repaint of the former gradient", timeout=3)
            except AssertionError as error:
                before = (f"{near:08x}", f"{far:08x}")
                current = tuple(f"{pixel:08x}" for pixel in after)
                raise AssertionError(
                    f"gradient pixels {before} did not settle to a solid fill: {current}; "
                    f"sample origin={(sample_x, sample_y)}, "
                    f"client={ipc.get_window_debug(slow_id)['client_box']}"
                ) from error
            print(f"PASS: {mode} {'vertical' if vertical else 'horizontal'} divider, "
                  f"{'first' if grow_first else 'second'} client paused")
        except Exception:
            session.dump_log()
            raise
        finally:
            if paused is not None:
                paused.send_signal(signal.SIGCONT)
            try:
                if pressed:
                    ipc.pointer_button(272, False)
            finally:
                session.stop()


def ordinary_backing():
    """A delayed XDG resize shows an opaque matte only outside committed ink."""
    from PIL import Image

    # Three colors that share no channel, so each sample names its source.
    fill, backing = 0xff2468ac, 0xff36a45c
    with tempfile.TemporaryDirectory(prefix="rediwm-ordinary-backing-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        wallpaper = tmp / "matte-test.png"
        Image.new("RGB", (8, 8), (255, 0, 255)).save(wallpaper)
        session = Session(tmp, BASE.format(mode="classic") + f'''wallpaper = "{wallpaper}"
window_controls = "buttons"
inactive_dim = false
focus_zoom = "keep"
[desktop]
enabled = false
[animations]
enabled = true
reduced_motion = "off"
[theme]
window_bg = "#{backing & 0xffffff:06x}"
shadow = "#00000000"
''', scale="1")
        ipc = session.ipc
        paused = None

        def pixel(x, y):
            sample = ipc.sample_pixels(round(x), round(y), 1, 1)
            return sample.get("SamplePixels", sample)["pixels"][0]

        def sample():
            return {name: pixel(*point) for name, point in points.items()}

        def check(stage, expected):
            got = sample()
            assert got == expected, (stage, {
                name: f"{points[name]} got {got[name]:08x}, expected {color:08x}" for name, color in expected.items()})

        try:
            wallpaper_color = pixel(32, 32)
            wid = session.launch("ordinary-backing", REDIWM_TEST_NO_CHILD="1",
                                 REDIWM_TEST_FILL=f"{fill:08x}")
            ipc.focus_window(wid)
            ipc.action("move_window_to", {"id": wid, "x": 100, "y": 100})
            ipc.move_cursor(8, 300)
            session.settled(wid)
            start = ipc.get_window_debug(wid)
            assert start["decoration_mode"] == "server", start
            client = start["client_box"]
            frame = start["chrome_box"]
            x = client["x"] + client["width"] // 2
            y = client["y"] + client["height"] // 2
            right, bottom = client["x"] + client["width"] + 32, client["y"] + client["height"] + 40
            points = {"outside": (32, 32), "retained": (x, y), "right": (right, y), "bottom": (x, bottom), "corner": (right, bottom)}
            exposed = ("right", "bottom", "corner")
            assert wallpaper_color not in (fill, backing), f"{wallpaper_color:08x}"
            check("before", {"outside": wallpaper_color, "retained": fill, **dict.fromkeys(exposed, wallpaper_color)})

            child = session.clients["ordinary-backing"]
            child.send_signal(signal.SIGSTOP)
            paused = child
            os.waitid(os.P_PID, child.pid, os.WSTOPPED)
            ipc.action("set_window_size", {"id": wid, "width": client["width"] + 80,
                                           "height": client["height"] + 64})

            def grows():
                current = ipc.get_window_debug(wid)
                shown = current["chrome_box"]
                return shown["width"] >= frame["width"] + 65 and shown["height"] >= frame["height"] + 52

            wait_for(grows, "frame grows while the client is paused")
            ipc.wait_for_frame()
            assert ipc.get_window_debug(wid)["client_box"] == client
            check("paused", {"outside": wallpaper_color, "retained": fill, **dict.fromkeys(exposed, backing)})

            child.send_signal(signal.SIGCONT)
            paused = None
            session.settled(wid)
            ipc.wait_for_frame()
            settled = {"outside": wallpaper_color, "retained": fill, **dict.fromkeys(exposed, fill)}
            try:
                wait_for(lambda: sample() == settled, "client replaces temporary backing")
            except AssertionError:
                check("settled", settled)
                raise
            print("PASS: ordinary resize with paused client, only exposed strips backed")
        except Exception:
            session.dump_log()
            raise
        finally:
            if paused is not None:
                paused.send_signal(signal.SIGCONT)
            session.stop()


def magnetic(right, case):
    """Hold a lone manual half, then drag the new seam without a second press."""
    with tempfile.TemporaryDirectory(prefix="rediwm-magnetic-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        config = BASE.format(mode="classic") + 'window_controls = "buttons"\n' + MOTION_OFF + '''
[keybinds]
"Super+F11" = "tile_left"
"Super+F12" = "tile_right"
'''
        session = Session(tmp, config, scale="1.25")
        ipc = session.ipc
        try:
            limits = tmp / "limits"
            if case == "constraints":
                limits.write_text("0 0 450 0")
            # A cell-based client rounds the odd client height down while
            # the inner edge still lines up with the manual half.
            hints = {"REDIWM_TEST_SIZE_STEP": "2"} if case == "rounded" else {}
            anchor = session.launch("anchor", REDIWM_TEST_NO_CHILD="1", **hints)
            near = session.launch("near", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_CONSTRAINTS=str(limits))
            far = session.launch("far", REDIWM_TEST_NO_CHILD="1")
            ipc.focus_window(anchor)
            session.chord("F12" if right else "F11")
            session.settle_all()
            initial = session.frame(anchor)
            x, y, width, height = initial
            edge = x if right else x + width - 1
            middle = y + height // 2
            for window, distance in [(near, 40), (far, 40 if case == "tie" else 145)]:
                origin = edge - distance - session.frame(window)[2] if right else edge + distance
                ipc.action("move_window_to", {"id": window, "x": origin, "y": y + 50})
            ipc.focus_window(far)
            ipc.focus_window(anchor)
            session.settle_all()

            def layout(window):
                info = session.window(window)
                return session.frame(window), info["placement"], info["floating_override"]

            before = {window: layout(window) for window in (anchor, near, far)}
            chosen = far if case in ("constraints", "tie") else near
            other = near if chosen == far else far
            ipc.move_cursor(edge, middle)
            ipc.pointer_button(272, True)
            assert ipc.get_input_state()["cursor_mode"] == "resize"
            ipc.move_cursor(edge + 1, middle)
            time.sleep(1.75)
            assert all(layout(window) == saved for window, saved in before.items())
            if case == "early":
                ipc.pointer_button(272, False)
            elif case == "loss":
                session.close("near")
            elif case == "freeze":
                origin = edge - 20 - session.frame(far)[2] if right else edge + 20
                ipc.action("move_window_to", {"id": far, "x": origin, "y": y + 50})
            if case in ("early", "loss"):
                time.sleep(.6)
                if case == "loss":
                    ipc.pointer_button(272, False)
                session.settle_all()
                assert layout(anchor) == before[anchor] and layout(far) == before[far]
                if case == "early":
                    assert layout(near) == before[near]
            else:
                wait_for(lambda: session.window(chosen)["placement"] == "manual", case, timeout=3)
                assert session.window(other)["placement"] == "floating"
                # The held resize stays active until release. Read its presented frames.
                pair = session.frame(chosen)
                assert pair[1] == y and pair[3] == session.frame(anchor)[3]
                assert pair[3] == height + (1 if case == "rounded" else 0)
                assert (x - pair[0] - pair[2] if right else pair[0] - x - width) == 8
                if case != "undo-still":
                    delta = 40
                    ipc.move_cursor(edge + delta, middle)
                    growth = -delta if right else delta
                    wait_for(lambda: session.frame(anchor)[2] == width + growth and
                             session.frame(chosen)[2] == pair[2] - growth, "continuous divider")
                if case in ("escape", "rounded"):
                    ipc.key(1, True)
                    ipc.key(1, False)
                ipc.pointer_button(272, False)
                session.settle_all()
                if case in ("undo", "undo-still"):
                    ipc.action("undo")
                if case in ("escape", "rounded", "undo", "undo-still"):
                    # A late client commit can precede the restore configure.
                    for window, saved in before.items():
                        wait_for(lambda: layout(window) == saved,
                                 f"{case} restores window {window} to {saved}", timeout=3)
                    session.settle_all()
                    assert all(layout(window) == saved for window, saved in before.items())
                else:
                    assert all(session.window(w)["placement"] == "manual" for w in (anchor, chosen))
            print("PASS: magnetic", "right" if right else "left", case, flush=True)
        finally:
            session.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("all", "classic", "tiling", "ordinary", "magnetic"), default="all")
    args = parser.parse_args()
    if args.mode in ("magnetic", "all"):
        for case in ("escape", "rounded", "undo", "undo-still", "tie", "freeze", "early", "loss", "constraints"):
            magnetic(case in ("escape", "rounded", "undo-still", "freeze", "loss"), case)
    if args.mode not in ("ordinary", "magnetic"):
        for mode in ("classic", "tiling") if args.mode == "all" else (args.mode,):
            for vertical in (False, True) if mode == "tiling" else (False,):
                for grow_first in (True, False):
                    scenario(mode, grow_first, vertical)
    if args.mode in ("all", "classic", "ordinary"):
        ordinary_backing()
