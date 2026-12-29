#!/usr/bin/env python3
"""Verify shared resize with a paused Wayland client in Classic and Tiling."""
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


MATTE = 0xff36a45c  # the theme's window color, which backs a gap


class Samples:
    """Named points of the screen, compared with exact colors."""

    def __init__(self, ipc, **points):
        self.ipc = ipc
        self.points = points

    def pixel(self, x, y):
        sample = self.ipc.sample_pixels(round(x), round(y), 1, 1)
        return sample.get("SamplePixels", sample)["pixels"][0]

    def read(self):
        return {name: self.pixel(*point) for name, point in self.points.items()}

    def check(self, stage, expected):
        """Every point is read before one is judged, so a failure shows all."""
        got = self.read()
        assert got == expected, (stage, {
            name: f"{self.points[name]} got {got[name]:08x}, expected {color:08x}" for name, color in expected.items()})

    def settle(self, stage, expected):
        try:
            wait_for(lambda: self.read() == expected, stage)
        except AssertionError:
            self.check(stage, expected)
            raise


def matte_session(tmp, extra="", forced=False):
    """A plain wallpaper, a plain matte and no shadow. `forced`: our border
    round every app, also one that draws its own titlebar."""
    from PIL import Image

    build_client(tmp)
    wallpaper = tmp / "matte-test.png"
    Image.new("RGB", (8, 8), (255, 0, 255)).save(wallpaper)
    return Session(tmp, BASE.format(mode="classic") + f'''wallpaper = "{wallpaper}"
window_controls = "{"border" if forced else "buttons"}"
other_app_chrome = "{"always" if forced else "automatic"}"
inactive_dim = false
focus_zoom = "keep"
[desktop]
enabled = false
[animations]
enabled = true
reduced_motion = "off"
[theme]
window_bg = "#{MATTE & 0xffffff:06x}"
shadow = "#00000000"
{extra}''', scale="1")


def ordinary_backing():
    """A delayed XDG resize shows an opaque matte only outside committed ink."""
    fill = 0xff2468ac
    with tempfile.TemporaryDirectory(prefix="rediwm-ordinary-backing-") as directory:
        session = matte_session(Path(directory))
        ipc = session.ipc
        paused = None
        try:
            wallpaper_color = Samples(ipc).pixel(32, 32)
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
            screen = Samples(ipc, outside=(32, 32), retained=(x, y), right=(right, y), bottom=(x, bottom), corner=(right, bottom))
            exposed = ("right", "bottom", "corner")
            assert wallpaper_color not in (fill, MATTE), f"{wallpaper_color:08x}"
            screen.check("before", {"outside": wallpaper_color, "retained": fill, **dict.fromkeys(exposed, wallpaper_color)})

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
            screen.check("paused", {"outside": wallpaper_color, "retained": fill, **dict.fromkeys(exposed, MATTE)})

            child.send_signal(signal.SIGCONT)
            paused = None
            session.settled(wid)
            ipc.wait_for_frame()
            screen.settle("client replaces temporary backing",
                          {"outside": wallpaper_color, "retained": fill, **dict.fromkeys(exposed, fill)})
            print("PASS: ordinary resize with paused client, only exposed strips backed")
        except Exception:
            session.dump_log()
            raise
        finally:
            if paused is not None:
                paused.send_signal(signal.SIGCONT)
            session.stop()


SNAP_KEYS = '''[keybinds]
"Super+F9" = "tile_up"
"Super+F10" = "tile_down"
"Super+F11" = "tile_left"
'''


def snapped_margin():
    """A client that is on time, with a shadow margin, inside our border: the
    frame that still grows must show it up to its edges."""
    fill = 0xff2468ac
    with tempfile.TemporaryDirectory(prefix="rediwm-snapped-margin-") as directory:
        session = matte_session(Path(directory), SNAP_KEYS, forced=True)
        session.env["REDIWM_TEST_DECORATION"] = "client"
        ipc = session.ipc
        try:
            wid = session.launch("snapped-margin", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_FILL=f"{fill:08x}",
                                 REDIWM_TEST_MARGIN="20")
            ipc.focus_window(wid)
            ipc.move_cursor(1270, 300)
            debug = lambda: ipc.get_window_debug(wid)
            session.chord("F11")
            wait_for(lambda: debug()["chrome_box"]["height"] > 600, "half tile")
            session.settled(wid)
            half = debug()
            session.chord("F9")
            wait_for(lambda: debug()["chrome_box"]["height"] < 400, "quarter tile")
            session.settled(wid)
            quarter = debug()
            assert quarter["decoration_mode"] == "server" and quarter["source_box"]["width"] == quarter["client_box"]["width"] + 40, quarter
            clock = time.monotonic_ns() // 1_000_000
            ipc.action("set_anim_time", {"ms": clock})
            session.chord("F10")
            wait_for(lambda: debug()["client_box"]["height"] == half["client_box"]["height"], "the client is at its new size")
            for step in (0, 60, 60):
                clock += step
                ipc.action("set_anim_time", {"ms": clock})
                ipc.wait_for_frame()
                box, frame = debug()["client_box"], debug()["chrome_box"]
                assert quarter["chrome_box"]["height"] <= frame["height"] < half["chrome_box"]["height"], frame
                right = box["x"] + box["width"] - 1
                bottom = box["y"] + frame["height"] - (half["chrome_box"]["height"] - half["client_box"]["height"]) - 1
                Samples(ipc, middle=(box["x"] + 40, box["y"] + 60), right=(right, box["y"] + 60), bottom=(box["x"] + 40, bottom),
                        corner=(right - 12, bottom - 12)).check(f"frame {frame['height']} high", dict.fromkeys(("middle", "right", "bottom", "corner"), fill))
            ipc.action("set_anim_time", {"ms": None})
            session.settled(wid)
            print("PASS: quarter to half shows a client with a shadow margin up to the edges of our border")
        except Exception:
            session.dump_log()
            raise
        finally:
            session.stop()


def snapped_backing(decoration, forced=False):
    """A quarter tile back to its half, with a client that is late to grow."""
    with tempfile.TemporaryDirectory(prefix="rediwm-snapped-backing-") as directory:
        session = matte_session(Path(directory), SNAP_KEYS, forced)
        session.env["REDIWM_TEST_DECORATION"] = decoration
        ipc = session.ipc
        paused = None
        try:
            wallpaper_color = Samples(ipc).pixel(32, 32)
            # Half transparent, so what is behind the client shows through it.
            wid = session.launch("snapped-backing", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_FILL="80102040")
            ipc.focus_window(wid)
            ipc.move_cursor(1270, 300)
            child = session.clients["snapped-backing"]
            shown = lambda: ipc.get_window_debug(wid)["chrome_box"]

            def snap(key, height):
                session.chord(key)
                wait_for(lambda: height(shown()["height"]), f"frame after {key}")
                ipc.wait_for_frame()

            snap("F11", lambda h: h > 600)
            session.settled(wid)
            half = shown()
            for quarter, back in (("F9", "F10"), ("F10", "F9")):
                snap(quarter, lambda h: h < 400)
                session.settled(wid)
                debug = ipc.get_window_debug(wid)
                assert debug["decoration_mode"] == ("server" if forced else decoration), debug
                kept = debug["client_box"]["height"]
                small = debug["chrome_box"]["height"]
                top = half["y"] + debug["client_box"]["y"] - debug["chrome_box"]["y"]
                x, right = half["x"] + half["width"] // 2, half["x"] + half["width"]
                screen = Samples(ipc, retained=(x, top + kept - 40), first=(x, top + kept + 12),
                                 last=(x, half["y"] + half["height"] - 10), corner=(right - 10, half["y"] + half["height"] - 10),
                                 beside=(right + 20, top + kept + 40), below=(x, half["y"] + half["height"] + 3))
                gap, outside = ("first", "last", "corner"), dict.fromkeys(("beside", "below"), wallpaper_color)

                child.send_signal(signal.SIGSTOP)
                paused = child
                os.waitid(os.P_PID, child.pid, os.WSTOPPED)
                snap(back, lambda h: h == half["height"])
                seen = screen.read()["retained"]
                assert seen not in (wallpaper_color, MATTE), f"{seen:08x}"
                late = {"retained": seen, **dict.fromkeys(gap, MATTE), **outside}
                screen.check(f"{decoration} {quarter}: the frame is back, the client late", late)
                # Well after the animation, with no commit and nothing acknowledged.
                time.sleep(1)
                assert ipc.get_window_debug(wid)["client_box"]["height"] == kept
                screen.check(f"{decoration} {quarter}: still late", late)
                # A newer target takes the gap away while the client still waits.
                snap(quarter, lambda h: h == small)
                if quarter == "F9":
                    screen.check(f"{decoration} {quarter}: back to the quarter",
                                 {"retained": seen, **dict.fromkeys(gap, wallpaper_color), **outside})
                snap(back, lambda h: h == half["height"])
                screen.check(f"{decoration} {quarter}: the half again", late)

                child.send_signal(signal.SIGCONT)
                paused = None
                session.settled(wid)
                # The same blend over the wallpaper everywhere: no matte behind it.
                screen.settle(f"{decoration} {quarter}: the client fills its half",
                              {"retained": seen, **dict.fromkeys(gap, seen), **outside})
            print(f"PASS: quarter to half with a late client, {decoration} decorations{", our border" if forced else ""}, only the gap backed")
        except Exception:
            session.dump_log()
            raise
        finally:
            if paused is not None:
                paused.send_signal(signal.SIGCONT)
            session.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("all", "classic", "tiling", "ordinary", "snap"), default="all")
    args = parser.parse_args()
    if args.mode not in ("ordinary", "snap"):
        for mode in ("classic", "tiling") if args.mode == "all" else (args.mode,):
            for vertical in (False, True) if mode == "tiling" else (False,):
                for grow_first in (True, False):
                    scenario(mode, grow_first, vertical)
    if args.mode in ("all", "classic", "ordinary"):
        ordinary_backing()
    if args.mode in ("all", "classic", "snap"):
        for decoration in ("server", "client"):
            snapped_backing(decoration)
        snapped_backing("client", forced=True)
        snapped_margin()
