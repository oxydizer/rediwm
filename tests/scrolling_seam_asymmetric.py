#!/usr/bin/env python3
"""Asymmetric, intermittently delayed scrolling seam clients on either compositor."""
import argparse
import math
import os
from pathlib import Path
import signal
import tempfile

from PIL import Image
from desktop_zoom import build_client, wait_for
from scrolling import MOTION_OFF
from scrolling_seam_curves import CLIENT, WALLPAPER, base_config, session, shown, wallpaper


def run(direction, scale, slow_first, binary):
    flat = direction == "vertical"
    with tempfile.TemporaryDirectory(prefix="rediwm-asymmetric-seam-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        Image.new("RGB", (64, 64), WALLPAPER).save(tmp / "wall.png")
        config = base_config() + f'wallpaper = "{tmp / "wall.png"}"\n' + MOTION_OFF
        s = session(tmp, config, direction, scale, binary)
        paused = None
        pressed = False
        try:
            ipc = s.ipc
            # Firefox-like client-owned titlebar/margins and a RediWM-owned header.
            a = s.launch("seam-browser", REDIWM_TEST_FILL=CLIENT,
                         REDIWM_TEST_DECORATION="absent", REDIWM_TEST_MARGIN="20",
                         REDIWM_TEST_BUFFER_SCALE="2")
            b = s.launch("rediwm-seam-terminal", REDIWM_TEST_FILL="ff304050",
                         REDIWM_TEST_DECORATION="server", REDIWM_TEST_NO_CHILD="1")
            s.settle_all()
            shown(ipc)
            def turned(box):
                x, y, w, h = box
                return (x, y, w, h) if flat else (y, x, h, w)
            def point(along, across):
                return (along, across) if flat else (across, along)
            def dev(value):
                return math.floor(value * scale + .5)
            def frames():
                return [turned(s.frame(window)) for window in (a, b)]
            def client_extent(window):
                box = ipc.get_window_debug(window)["client_box"]
                return round(box["height" if flat else "width"])
            before = frames()
            assert before[1][1] - before[0][1] - before[0][3] == 3, before
            radius = math.ceil(max(ipc.get_window_debug(w)["frame_radius"] for w in (a,b)))
            along = before[0][0] + before[0][2] // 2
            across = before[0][1] + before[0][3] + 1
            slow, fast = (a, b) if slow_first else (b, a)
            child = s.clients["seam-browser" if slow_first else "rediwm-seam-terminal"]
            sign = 1 if slow_first else -1
            def pause():
                nonlocal paused
                child.send_signal(signal.SIGSTOP)
                paused = child
                os.waitid(os.P_PID, child.pid, os.WSTOPPED)
            def resume():
                nonlocal paused
                child.send_signal(signal.SIGCONT)
                paused = None
            def check(delta, label):
                wanted = [(before[0][0], before[0][1], before[0][2], before[0][3] + delta),
                          (before[1][0], before[1][1] + delta, before[1][2], before[1][3] - delta)]
                wait_for(lambda: frames() == wanted, f"{label}: frame geometry {wanted}")
                shown(ipc)
                shot_path = tmp / f"{label}.png"
                ipc.screenshot(path=str(shot_path))
                shot = Image.open(shot_path).convert("RGB")
                if os.getenv("REDIWM_TEST_KEEP"):
                    shot.save(f'{os.environ["REDIWM_TEST_KEEP"]}-{label}.png')
                for at in (before[0][0] + radius + 3, along,
                           before[0][0] + before[0][2] - radius - 4):
                    for pixel in range(dev(wanted[0][1]), dev(wanted[1][1] + wanted[1][3])):
                        rgb = shot.getpixel(point(dev(at), pixel))
                        assert not (wallpaper(rgb) and rgb[0] > 100), (label, at, pixel, rgb,
                            [ipc.get_window_debug(w)["client_box"] for w in (a, b)])
            ipc.move_cursor(*point(along, across))
            ipc.pointer_button(272, True)
            pressed = True
            slow_before, fast_before = client_extent(slow), client_extent(fast)
            pause()
            for distance in (48, 92):
                delta = sign * distance
                ipc.move_cursor(*point(along, across + delta))
                wait_for(lambda: client_extent(fast) < fast_before,
                         "responsive neighbor acquires a smaller buffer")
                assert client_extent(slow) == slow_before
                check(delta, f"held-{distance}")
            # A delayed client catches up in the middle of the same drag;
            # then it falls behind again. Do not restart the grab.
            resume()
            wait_for(lambda: client_extent(slow) > slow_before, "slow client intermediate reply")
            check(delta, "intermediate-reply")
            old = client_extent(slow)
            pause()
            delta = sign * 126
            ipc.move_cursor(*point(along, across + delta))
            assert client_extent(slow) == old
            check(delta, "held-again")
            ipc.pointer_button(272, False)
            pressed = False
            check(delta, "released-before-reply")
            resume()
            s.settle_all()
            check(delta, "final")
        except Exception:
            s.dump_log()
            raise
        finally:
            if paused is not None:
                resume()
            if pressed:
                ipc.pointer_button(272, False)
            s.stop()
    print(f"PASS: {direction} scale={scale} slow={'first' if slow_first else 'second'}", flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--binary", type=Path, required=True)
    p.add_argument("--direction", choices=("horizontal", "vertical"), default="horizontal")
    p.add_argument("--scale", type=float, default=1.25)
    p.add_argument("--slow", choices=("first", "second"), default="first")
    args = p.parse_args()
    run(args.direction, args.scale, args.slow == "first", args.binary)
