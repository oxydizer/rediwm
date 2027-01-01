#!/usr/bin/env python3
"""An X11 client gets an answer to every size it asks for (ICCCM 4.1.5), and
never an old one: Wine waits for it, and leaves fullscreen when it reads as a
refusal. Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint. Needs
Xwayland.
"""
from pathlib import Path
import tempfile

from xwayland_decorations import CLINT, X11, config
from scrolling import Session
from xwayland_support import build_client as build_x11_client, wait_for


def answers(window, count):
    """What it was told since, as x, y, width and height."""
    return [tuple(int(word) for word in line.split()[1:]) for line in window.said("configure ")[count:]]


def ask(window, *lines):
    count = len(window.said("configure "))
    window.tell(*lines)
    wait_for(lambda: answers(window, count), lambda: f"no answer to {lines}")
    return count


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-configure-") as directory:
        tmp = Path(directory)
        build_x11_client(tmp)
        s = Session(tmp, config("buttons", "automatic", 1.25), scale="1" if CLINT else "1.25")
        try:
            window = X11(s, "asks")
            here = window.boxes()[1]
            for _ in range(2):
                count = ask(window, "configure {} {} {} {}".format(*here))
                assert set(answers(window, count)) == {here}, (here, answers(window, count))
            print("PASS: a size it already has is answered", flush=True)
            # As Wine does it: the state, and at once the size that goes with it.
            output = s.ipc.get_outputs()[0]
            full = 0, 0, output["logical_width"], output["logical_height"]
            count = ask(window, "mode-change 1 1", "configure {} {} {} {}".format(*full))
            wait_for(lambda: window.boxes()[1] == full, lambda: f"fullscreen: {window.boxes()}")
            s.settled(window.id)
            assert answers(window, count)[-1] == full, f"the last word is {full}: {answers(window, count)}"
            count = ask(window, "configure 30 40 500 400")
            s.settled(window.id)
            assert answers(window, count)[-1] == window.boxes()[1] == full, "a cover keeps its place, and says so"
            print("PASS: fullscreen with its size is not answered with the old one", flush=True)
        finally:
            s.stop()


if __name__ == "__main__":
    main()
