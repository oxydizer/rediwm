#!/usr/bin/env python3
"""A desynchronized content surface can lag its XDG parent's committed geometry."""
import argparse
import math
import os
from pathlib import Path
import subprocess
import tempfile

from PIL import Image

from desktop_zoom import build_client, wait_for
from scrolling import MOTION_OFF
from scrolling_seam_curves import CLIENT, WALLPAPER, base_config, session, shown, wallpaper


def run(scale, binary, opaque_short=False, opacity_transition=False, transparent_advance=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-split-seam-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        Image.new("RGB", (64, 64), WALLPAPER).save(tmp / "wall.png")
        config = base_config() + f'wallpaper = "{tmp / "wall.png"}"\n' + MOTION_OFF
        s = session(tmp, config, "horizontal", scale, binary)
        pressed = False
        with (tmp / "browser.log").open("w") as log:
            try:
                ipc = s.ipc
                a = s.launch("seam-browser", REDIWM_TEST_FILL=CLIENT,
                             REDIWM_TEST_DECORATION="absent", REDIWM_TEST_MARGIN="20",
                             REDIWM_TEST_BUFFER_SCALE="2", REDIWM_TEST_SPLIT_CONTENT="1",
                             **({"REDIWM_TEST_SPLIT_OPAQUE_SHORT": "1"} if opaque_short else {}),
                             **({"REDIWM_TEST_SPLIT_TRANSPARENT_ADVANCE": "1"} if transparent_advance else {}),
                             REDIWM_TEST_COMMANDS="1", stdout=log, stdin=subprocess.PIPE)
                b = s.launch("rediwm-seam-terminal", REDIWM_TEST_FILL="ff304050",
                             REDIWM_TEST_DECORATION="server", REDIWM_TEST_NO_CHILD="1")
                browser = s.clients["seam-browser"]

                def client(w):
                    return ipc.get_window_debug(w)["client_box"]

                def command(text):
                    browser.stdin.write((text + "\n").encode())
                    browser.stdin.flush()

                def content_width():
                    lines = (tmp / "browser.log").read_text().splitlines()
                    widths = [int(line.split()[1]) for line in lines if line.startswith("content ") and len(line.split()) == 3]
                    return widths[-1] if widths else 0

                def screenshot(label):
                    shown(ipc)
                    path = tmp / f"{label}.png"
                    ipc.screenshot(path=str(path))
                    shot = Image.open(path).convert("RGB")
                    if os.getenv("REDIWM_TEST_KEEP"):
                        shot.save(f'{os.environ["REDIWM_TEST_KEEP"]}-{label}.png')
                    return shot

                def dev(value):
                    return math.floor(value * scale + .5)

                s.settle_all()
                wait_for(lambda: content_width() == client(a)["width"], "initial content matches parent")
                fa, fb = s.frame(a), s.frame(b)
                assert fb[0] - fa[0] - fa[2] == 3, (fa, fb)
                ac = client(a)
                initial = content_width()
                y = fa[1] + fa[3] // 2
                start = screenshot("initial")
                assert not wallpaper(start.getpixel((dev(ac["x"] + initial - 15), dev(y)))), "initial content is missing"
                command("hold-content")
                wait_for(lambda: "content held" in (tmp / "browser.log").read_text(), "content hold acknowledged")
                seam = fa[0] + fa[2] + 1
                ipc.move_cursor(seam, y)
                ipc.pointer_button(272, True)
                pressed = True
                delta = 96
                ipc.move_cursor(seam + delta, y)
                wait_for(lambda: s.frame(a)[2] == fa[2] + delta, "frame follows seam")
                wait_for(lambda: client(a)["width"] >= initial + 48, "parent commits widened geometry")
                assert content_width() == initial, ("content unexpectedly advanced", content_width(), initial)
                # A real desynchronized child is still the previous size, while
                # the root XDG geometry has advanced. Inspect the exposed interior,
                # not the new seam, margins or intentional rounded corners.
                widened = client(a)
                x0 = widened["x"] + initial + 8
                x1 = widened["x"] + widened["width"] - 8
                assert x1 > x0, (initial, widened)
                shot = screenshot("child-delayed")
                bad = [(x, shot.getpixel((x, dev(y)))) for x in range(dev(x0), dev(x1))
                       if wallpaper(shot.getpixel((x, dev(y))))]
                print(f"parent={widened['width']} child={initial} wallpaper_pixels={len(bad)}", flush=True)
                # Always keep the diagnostic capture; the red run proves the gap.
                assert not bad, ("wallpaper between retained content and gradient", bad[:8])
                if opacity_transition:
                    # Grow the actual child first, as Firefox does, while leaving
                    # its old opaque region in place for an entire presented frame.
                    command("advance-content-stale")
                    wait_for(lambda: content_width() == client(a)["width"], "advanced buffer with stale opacity")
                    stale = screenshot("stale-opacity")
                    if transparent_advance:
                        exposed = [(x, stale.getpixel((x, dev(y)))) for x in range(dev(x0), dev(x1))
                                   if wallpaper(stale.getpixel((x, dev(y))))]
                        print(f"advanced viewport with delayed real content wallpaper_pixels={len(exposed)}", flush=True)
                        assert not exposed, ("wallpaper inside advanced child viewport", exposed[:8])
                    command("refresh-content-opaque")
                    wait_for(lambda: "opaque region refreshed" in (tmp / "browser.log").read_text(), "opaque update")
                    screenshot("refreshed-opacity")
                    initial = content_width()
                    ipc.move_cursor(seam + 2 * delta, y)
                    wait_for(lambda: s.frame(a)[2] == fa[2] + 2 * delta, "second seam growth")
                    wait_for(lambda: client(a)["width"] >= initial + 48, "parent grows beyond refreshed child")
                    assert content_width() == initial, "child remains delayed"
                    widened = client(a)
                    x0 = widened["x"] + initial + 8
                    x1 = widened["x"] + widened["width"] - 8
                    assert x1 > x0
                    shot = screenshot("second-child-delay")
                    bad = [(x, shot.getpixel((x, dev(y)))) for x in range(dev(x0), dev(x1))
                           if wallpaper(shot.getpixel((x, dev(y))))]
                    print(f"after opacity update parent={widened['width']} child={initial} wallpaper_pixels={len(bad)}", flush=True)
                    assert not bad, ("wallpaper after temporary opacity mismatch", bad[:8])
                ipc.pointer_button(272, False)
                pressed = False
                s.settle_all()
                assert content_width() == initial, "child must still be delayed after release"
                released = screenshot("released-child-delayed")
                exposed = [(x, released.getpixel((x, dev(y)))) for x in range(dev(x0), dev(x1))
                           if wallpaper(released.getpixel((x, dev(y))))]
                print(f"released wallpaper_pixels={len(exposed)}", flush=True)
                assert not exposed, ("wallpaper after parent final ACK before child catch-up", exposed[:8])
                command("release-content")
                wait_for(lambda: content_width() == client(a)["width"], "content catches up")
                s.settle_all()
                final = screenshot("caught-up")
                rgb = final.getpixel((dev((x0 + x1) / 2), dev(y)))
                assert not wallpaper(rgb), ("content after catch-up", rgb)
            except Exception:
                s.dump_log()
                raise
            finally:
                if pressed:
                    ipc.pointer_button(272, False)
                s.stop()
    print(f"PASS: desynchronized child seam scale={scale}", flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--binary", type=Path, required=True)
    p.add_argument("--scale", type=float, default=1.25)
    p.add_argument("--opaque-short", action="store_true")
    p.add_argument("--opacity-transition", action="store_true")
    p.add_argument("--transparent-advance", action="store_true")
    args = p.parse_args()
    if args.transparent_advance and not args.opacity_transition:
        p.error("--transparent-advance requires --opacity-transition")
    run(args.scale, args.binary, args.opaque_short, args.opacity_transition, args.transparent_advance)
