#!/usr/bin/env python3
"""How X11 windows get the keyboard, by what they say of themselves (ICCCM
4.1.7). Wine's take it on their own when told, and are not the active window for
Windows programs until then. Runs against Classic, or Clint with
REDIWM_TEST_BACKEND=clint. Needs Xwayland.
"""
from pathlib import Path
import tempfile

from xwayland_decorations import X11, config
from scrolling import Session
from xwayland_support import build_client as build_x11_client, wait_for


def goes_to(window):
    window.ipc.focus_window(window.id)
    wait_for(lambda: window.state()["is_focused"], f"{window.name} has the focus")


def has_x_focus(window):
    count = len(window.said("x-focus "))
    window.tell("x-focus")
    return wait_for(lambda: window.said("x-focus ")[count:], "it looks")[-1] == "x-focus 1"


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-focus-") as directory:
        tmp = Path(directory)
        build_x11_client(tmp)
        s = Session(tmp, config("buttons", "automatic", 1), scale="1")
        try:
            other = X11(s, "other")
            # Whether it lets itself be given the focus, wants to be told, and
            # takes it then; how often it is told, and whether it has it.
            for name, (model, told, has) in {
                "passive": ("1 0 0", 0, True),
                "local": ("1 1 1", 1, True),
                "global": ("0 1 1", 1, True),
                "global-refuses": ("0 1 0", 1, False),
            }.items():
                window = X11(s, name, f"input-model {model}")
                goes_to(other)
                wait_for(lambda: has_x_focus(other), "the other one is used")
                count = len(window.said("take-focus"))
                goes_to(window)
                wait_for(lambda: len(window.said("take-focus")) - count == told and has_x_focus(window) == has,
                         lambda: f"{name}: told {len(window.said('take-focus')) - count} times, focus {has_x_focus(window)}")
                print(f"PASS: {name}", flush=True)
        finally:
            s.stop()


if __name__ == "__main__":
    main()
