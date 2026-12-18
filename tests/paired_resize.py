#!/usr/bin/env python3
"""Verify shared resize with a paused Wayland client in three desktop modes."""
import argparse
import os
from pathlib import Path
import signal
import tempfile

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
        alt = False
        button = 272
        try:
            fixture = {"REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": "ff2468ac"}
            first = session.launch("resize-first", **fixture)
            second = session.launch("resize-second", **fixture)
            canvas = mode == "canvas"
            if canvas:
                # Their on-screen halves still touch despite a different
                # client-to-screen scale and a zoomed desktop camera.
                ipc.set_zoom(second, 85)
                session.settled(second)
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
            if canvas:
                # Zoom after snapping, so the projected gap is no longer
                # the configured gap in screen pixels.
                ipc.action("set_zoom", {"percent": 70})
                wait_for(lambda: ipc.query("get_camera")["zoom_percent"] == 70, "Canvas camera zoom")
                ipc.wait_for_frame()

            # Use the exact window geometry to locate the inward-facing rim.
            start, cross = (1, 0) if vertical else (0, 1)
            size, cross_size = start + 2, cross + 2
            size_key = "height" if vertical else "width"
            start_key = "y" if vertical else "x"

            camera = ipc.query("get_camera") if canvas else {"x": 0, "y": 0, "zoom_percent": 100}
            camera_zoom = camera["zoom_percent"] / 100
            tolerance = 2 if canvas else 0
            scales = {w: ipc.get_window_debug(w)["effective_zoom"] if canvas else 1
                      for w in (first, second)}

            def frame(w):
                fx, fy, fw, fh = session.frame(w)
                return (round((fx - camera["x"]) * camera_zoom),
                        round((fy - camera["y"]) * camera_zoom),
                        round(fw * scales[w]),
                        round(fh * scales[w]))

            def close(pixel, expected):
                return abs(pixel - expected) <= tolerance

            def initial_frames():
                a, b = frame(first), frame(second)
                return (a, b) if a[start] + a[size] <= b[start] and close(a[cross], b[cross]) else None

            a, b = wait_for(initial_frames, f"{mode} {'vertical' if vertical else 'horizontal'} divider")
            gap = b[start] - a[start] - a[size]
            slow_id, fast_id = (first, second) if grow_first else (second, first)

            def client_size(w):
                return ipc.get_window_debug(w)["client_box"][size_key]

            slow_before, fast_before = client_size(slow_id), client_size(fast_id)
            native_client = session.clients["resize-first" if grow_first else "resize-second"]
            boundary = a[start] + a[size]
            seam = boundary - 1
            middle = a[cross] + a[cross_size] // 2
            if canvas and grow_first:
                # At fractional zoom the projected frame border can be
                # narrower than one screen pixel. Use the compositor's
                # actual resize cursor in the live geometry-derived gutter.
                picks = {}
                for probe in range(boundary - 2, b[start] + 3):
                    ipc.move_cursor(probe, middle)
                    name = ipc.get_input_state()["cursor_name"]
                    picks[probe] = name
                    if name in ("e-resize", "w-resize", "ew-resize"):
                        seam = probe
                        break
                else:
                    raise AssertionError(
                        f"no Canvas resize grip along projected gutter: {picks}; "
                        f"frames={(a, b)}, camera={camera}, zooms={scales}"
                    )
            x, y = (middle, seam) if vertical else (seam, middle)
            if canvas and not grow_first:
                # Canvas also supports interior Alt+right drag. Its quadrant
                # selects two edges, but touching halves only share one.
                x -= 40
                ipc.key(56, True)
                alt = True
                button = 273
            ipc.move_cursor(x, y)
            ipc.pointer_button(button, True)
            pressed = True
            assert ipc.get_input_state()["cursor_mode"] == "resize", ipc.get_input_state()

            native_client.send_signal(signal.SIGSTOP)
            paused = native_client
            os.waitid(os.P_PID, paused.pid, os.WSTOPPED)

            def frames_follow(delta):
                first_frame, second_frame = frame(first), frame(second)
                assert close(first_frame[start], a[start]) and close(second_frame[start] + second_frame[size],
                                                                    b[start] + b[size]), (first_frame, second_frame)
                return (close(first_frame[start] + first_frame[size], a[start] + a[size] + delta)
                        and close(second_frame[start], b[start] + delta)
                        and close(second_frame[start] - (first_frame[start] + first_frame[size]), gap))

            for distance in (54, 92):
                delta = distance if grow_first else -distance
                ipc.move_cursor(x if vertical else x + delta, y + delta if vertical else y)
                ipc.wait_for_frame()
                wait_for(lambda: frames_follow(delta), "both frame edges must follow one live divider")
                assert client_size(slow_id) == slow_before
                wait_for(lambda: client_size(fast_id) < fast_before, "fast client commits while slow client is paused")

            debug = ipc.get_window_debug(slow_id)
            client_inset = debug["client_box"][start_key] - debug["chrome_box"][start_key]
            client_start = round(frame(slow_id)[start] + client_inset * scales[slow_id])
            fill_start = client_start + round(slow_before * scales[slow_id]) if grow_first else client_start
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
            ipc.pointer_button(button, False)
            pressed = False
            if alt:
                ipc.key(56, False)
                alt = False
            assert frames_follow(delta), (session.frame(first), session.frame(second))
            paused.send_signal(signal.SIGCONT)
            paused = None
            session.settled(slow_id)
            session.settled(fast_id)
            assert frames_follow(delta), (session.frame(first), session.frame(second))
            gain = round(abs(delta) / scales[slow_id])
            wait_for(lambda: abs(client_size(slow_id) - slow_before - gain) <= tolerance, "final slow client size")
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
                    ipc.pointer_button(button, False)
                if alt:
                    ipc.key(56, False)
            finally:
                session.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("all", "classic", "canvas", "tiling"), default="all")
    args = parser.parse_args()
    for mode in ("classic", "canvas", "tiling") if args.mode == "all" else (args.mode,):
        for vertical in (False, True) if mode == "tiling" else (False,):
            for grow_first in (True, False):
                scenario(mode, grow_first, vertical)
