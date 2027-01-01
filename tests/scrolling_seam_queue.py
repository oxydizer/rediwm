#!/usr/bin/env python3
"""A held seam lays its windows out once for all motions that are in the queue.

A mouse reports its place up to a thousand times a second. While Clint laid out
and painted a seam for each of them, the queue grew faster than it was read, and
the whole desktop stood still. Clint only: Classic's events come from wlroots.
"""
import os
from pathlib import Path
import signal
import struct
import sys
import tempfile

sys.path.insert(1, str(Path(__file__).resolve().parent / "native_scene"))
os.environ["REDIWM_TEST_INPUT_QUEUE"] = "1"
from desktop_zoom import build_client, wait_for as wait
from scrolling_seam_curves import CLINT, base_config, session
from scrolling_seam_lifecycle import MOTION_OFF, Pair, fits, free

MOTIONS = 100
BUTTON, ESCAPE = 272, 1


def wait_for(ready, what):
    try:
        wait(ready, "")
    except AssertionError:
        raise AssertionError(what() if callable(what) else what) from None


def queued(s, events):
    """The compositor finds all of these at once, as after a long frame."""
    os.kill(s.process.pid, signal.SIGSTOP)
    try:
        for kind, first, second in events:
            s.process.input_events.sendall(struct.pack("=iii", ord(kind), first, second))
    finally:
        os.kill(s.process.pid, signal.SIGCONT)


def serials(pair):
    return [pair.ipc.get_window_debug(window)["configure_serial"] for window in pair.ids]


def arrived(pair, wanted, what):
    wait_for(lambda: pair.frames() == wanted, lambda: f"{what}: {wanted}, not {pair.frames()}")
    pair.s.settle_all()
    wait_for(lambda: all(fits(pair.ipc, window) for window in pair.ids), f"{what}: the clients have the sizes")


def main():
    if not CLINT:
        return print("SKIP: the queue is Clint's own")
    with tempfile.TemporaryDirectory(prefix="rediwm-seam-queue-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = session(tmp, base_config() + MOTION_OFF + '[input]\naccel_profile = "flat"\n', "horizontal", 1.25, None)
        try:
            pair = Pair(s)
            ipc = s.ipc
            before = pair.frames()
            (ax, ay, aw, ah), (bx, by, bw, bh) = before
            pair.move(bx - 2, by + bh // 2)
            assert pair.cursor() == "grab", pair.cursor()

            # A pixel to the right for every motion, so each has a layout of its own.
            queued(s, [("b", BUTTON, 1)])
            wait_for(lambda: pair.cursor() == "grabbing", "the seam is held")
            first = serials(pair)
            queued(s, [("m", 1, 0)] * MOTIONS)
            wanted = [(ax, ay, aw + MOTIONS, ah), (bx + MOTIONS, by, bw - MOTIONS, bh)]
            wait_for(lambda: pair.frames() == wanted, lambda: f"both follow: {wanted}, not {pair.frames()}")
            asked = [last - at for at, last in zip(first, serials(pair))]
            assert all(1 <= count < MOTIONS // 5 for count in asked), f"{MOTIONS} queued motions asked the clients for {asked} sizes"
            print(f"PASS: {MOTIONS} queued motions are {asked} sizes")

            # The way back and the release in one queue: the last place counts.
            back = MOTIONS - 30
            queued(s, [("m", -1, 0)] * back + [("b", BUTTON, 0)] + [("m", 5, 0)] * 4)
            wanted = [(ax, ay, aw + 30, ah), (bx + 30, by, bw - 30, bh)]
            arrived(pair, wanted, "released")
            free(s)
            ipc.action("undo", {})
            arrived(pair, before, "one undo")
            print("PASS: a release in the queue keeps the last place, with one undo")

            pair.move(bx - 2, by + bh // 2)
            queued(s, [("b", BUTTON, 1)] + [("m", 1, 0)] * 40 + [("k", ESCAPE, 1), ("k", ESCAPE, 0)] + [("m", 1, 0)] * 10)
            wait_for(lambda: pair.cursor() != "grabbing", "Escape ends it")
            queued(s, [("b", BUTTON, 0)])
            arrived(pair, before, "Escape")
            free(s)
            print("PASS: Escape in the queue takes it back")
        finally:
            s.stop()


if __name__ == "__main__":
    main()
