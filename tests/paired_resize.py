#!/usr/bin/env python3
"""Verify that a paused Wayland client cannot lag the Classic split divider."""
import os
from pathlib import Path
import signal
import tempfile

from desktop_zoom import build_client, wait_for
from scrolling import BASE, MOTION_OFF, Session


def scenario(grow_left):
    with tempfile.TemporaryDirectory(prefix="rediwm-paired-resize-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        session = Session(tmp, BASE.format(mode="classic")
                          + 'window_controls = "buttons"\ninactive_dim = false\n' + MOTION_OFF + '''
[keybinds]
"Super+F11" = "tile_left"
"Super+F12" = "tile_right"
''', scale="1")
        ipc = session.ipc
        paused = None
        pressed = False
        try:
            fixture = {"REDIWM_TEST_NO_CHILD": "1", "REDIWM_TEST_FILL": "ff2468ac"}
            left = session.launch("resize-left", **fixture)
            right = session.launch("resize-right", **fixture)
            for window, key, placement in ((left, "F11", "left"), (right, "F12", "right")):
                ipc.focus_window(window)
                session.chord(key)
                wait_for(lambda: session.window(window)["placement"] == "manual",
                         f"{placement} half tile")
                session.settled(window)

            left_x, left_y, left_w, left_h = session.frame(left)
            right_x, right_y, right_w, _ = session.frame(right)
            gap = right_x - (left_x + left_w)
            assert gap >= 0, (session.frame(left), session.frame(right))
            slow_id, fast_id = (left, right) if grow_left else (right, left)
            slow_before = ipc.get_window_debug(slow_id)["client_box"]["width"]
            fast_before = ipc.get_window_debug(fast_id)["client_box"]["width"]
            native_client = session.clients["resize-left" if grow_left else "resize-right"]
            # Start both drags from the same shared divider (the right rim
            # of the left window). Pause the grab owner in one case and its
            # peer in the other so both configure paths are exercised.
            x = left_x + left_w - 1
            y = left_y + left_h // 2
            ipc.move_cursor(x, y)
            ipc.pointer_button(272, True)
            pressed = True
            assert ipc.get_input_state()["cursor_mode"] == "resize", ipc.get_input_state()

            native_client.send_signal(signal.SIGSTOP)
            paused = native_client
            os.waitid(os.P_PID, paused.pid, os.WSTOPPED)

            def frames_follow(delta):
                actual_left, actual_right = session.frame(left), session.frame(right)
                assert actual_left[0] == left_x and actual_right[0] + actual_right[2] == right_x + right_w, (
                    actual_left, actual_right)
                return (actual_left[0] + actual_left[2] == left_x + left_w + delta
                        and actual_right[0] == right_x + delta
                        and actual_right[0] - (actual_left[0] + actual_left[2]) == gap)

            for distance in (54, 92):
                delta = distance if grow_left else -distance
                ipc.move_cursor(x + delta, y)
                ipc.wait_for_frame()
                wait_for(lambda: frames_follow(delta), "both frame edges must follow one live divider")
                assert ipc.get_window_debug(slow_id)["client_box"]["width"] == slow_before
                wait_for(lambda: ipc.get_window_debug(fast_id)["client_box"]["width"] < fast_before,
                         "fast client commits while slow client is paused")

            client_x = round(ipc.get_window_debug(slow_id)["client_box"]["x"])
            fill_start = client_x + slow_before if grow_left else client_x
            inset = abs(delta) // 4

            # Read away from the pointer and its resize glow, inside the body.
            sample_y = y + left_h // 4

            def fill_pixels():
                sample = ipc.sample_pixels(fill_start + inset, sample_y, inset * 2 + 1)
                pixels = sample.get("SamplePixels", sample)["pixels"]
                return pixels[0], pixels[-1]

            near, far = fill_pixels()
            assert near != far, "the missing pixels should carry a gradient, not a flat strip"

            # Release before the slow client has processed any resize request.
            ipc.pointer_button(272, False)
            pressed = False
            assert frames_follow(delta), (session.frame(left), session.frame(right))
            paused.send_signal(signal.SIGCONT)
            paused = None
            session.settled(slow_id)
            session.settled(fast_id)
            assert frames_follow(delta), (session.frame(left), session.frame(right))
            assert ipc.get_window_debug(slow_id)["client_box"]["width"] == slow_before + abs(delta)
            # A client commit can settle geometry before the next output frame.
            # Move the pointer well inside the opposite app first, so this
            # samples the app rather than the cursor or resize hover feedback.
            away_x = right_x + right_w // 2 if grow_left else left_x + left_w // 2
            ipc.move_cursor(away_x, y)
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
                    f"sample origin={(fill_start + inset, sample_y)}, "
                    f"client={ipc.get_window_debug(slow_id)['client_box']}"
                ) from error
            print(f"PASS: {'left' if grow_left else 'right'} half grows in sync while its client is paused")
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


if __name__ == "__main__":
    scenario(grow_left=True)
    scenario(grow_left=False)
