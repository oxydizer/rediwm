#!/usr/bin/env python3
"""Windows that ask for attention, by Wayland tokens that grant no focus and by
X11's three ways: they are marked, and nothing else happens until the user goes
there. Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint. Needs
Xwayland. Events and the rest of Classic's rules are in window_urgency.py.
"""
from pathlib import Path
import subprocess
import tempfile

from xwayland_decorations import X11, config
from input_protocols import compile_client
from scrolling import Session
from scrolling_seam_curves import shown
from xwayland_support import build_client as build_x11_client, wait_for


class Wayland:
    """A client that asks by xdg-activation."""

    def __init__(self, s, name):
        self.s, self.ipc, self.name = s, s.ipc, name
        self.log = s.tmp / f"{name}.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen([str(s.tmp / "protocol-client"), name], env=s.env,
                                            stdin=subprocess.PIPE, stdout=log, stderr=log, text=True)
        s.clients[name] = self.process
        self.id = wait_for(lambda: next((w["id"] for w in self.ipc.get_windows() if w["app_id"] == name), None), f"map {name}")
        s.settled(self.id)

    def command(self, line):
        """What it said until it was done with that."""
        before = len(self.log.read_text().splitlines())
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        return wait_for(lambda: (said := self.log.read_text().splitlines()[before:]) and f"ack {line}" in said and said, line)

    def ask(self):
        token = next(line.split()[1] for line in self.command("token-empty") if line.startswith("token "))
        self.command("activate " + token)


def state(window):
    return window.s.window(window.id)


def goes_to(window):
    window.ipc.focus_window(window.id)
    wait_for(lambda: state(window)["is_focused"], f"{window.name} has the focus")


def chip(window):
    bars = window.ipc.get_shell_state()["taskbars"]
    return next((c for bar in bars for c in bar["chips"] if c["window_id"] == window.id), None)


def edge(window):
    """The upper edge of its button in the taskbar."""
    shown(window.ipc)
    box = chip(window)["box"]
    return window.ipc.sample_pixels(box["x"] + box["width"] // 2 - 10, box["y"], 20, 8)["pixels"]


def asks(window, other, what, wanted=True):
    """It is marked, or not, and the user stays with the other one."""
    wait_for(lambda: state(window)["is_urgent"] == wanted, lambda: f"{what}: {state(window)}")
    assert state(other)["is_focused"] and not state(other)["is_urgent"], (what, state(other))


def by_wayland(window, other):
    ipc = window.ipc
    goes_to(other)
    ipc.move_cursor(600, 300)
    quiet = edge(window)
    window.command("activate unknown")
    asks(window, other, "a token nobody gave out", False)
    window.ask()
    asks(window, other, "a token without the focus")
    wait_for(lambda: chip(window)["is_urgent"], "its button is told")
    wait_for(lambda: edge(window) != quiet, "its button says so")
    goes_to(window)
    assert not state(window)["is_urgent"], "the user is there"
    window.ask()
    assert not state(window)["is_urgent"], "and still is"
    goes_to(other)
    wait_for(lambda: edge(window) == quiet, "its button is as before")
    ipc.action("minimize_window", {"id": window.id})
    window.ask()
    asks(window, other, "minimized")
    assert state(window)["is_minimized"], "it stays minimized"
    goes_to(window)
    assert not state(window)["is_urgent"] and not state(window)["is_minimized"]
    # On another workspace, which the user is not taken to.
    ipc.action("move_to_workspace", {"id": window.id, "workspace": 2})
    ipc.action("switch_workspace", {"workspace": 1})
    goes_to(other)
    window.ask()
    asks(window, other, "on another workspace")
    ipc.action("switch_workspace", {"workspace": 2})
    wait_for(lambda: state(window)["is_focused"] and not state(window)["is_urgent"], "the user went there")
    ipc.action("switch_workspace", {"workspace": 1})


def by_x11(window, other):
    ipc = window.ipc

    def told(command):
        count = len(window.said(command))
        window.tell(command)
        return wait_for(lambda: window.said(command)[count:], f"{command} answered")[-1].endswith(" 1")

    def read(line):
        window.titles = getattr(window, "titles", 0) + 1
        title = f"{window.name} {window.titles}"
        window.tell(line, f"title {title}")
        wait_for(lambda: state(window)["title"] == title, "it was read")

    def says(line, wanted, what):
        read(line)
        asks(window, other, what, wanted)
        wait_for(lambda: told("demands-state") == wanted, f"{what}: the client is told")

    goes_to(other)
    says("urgent 1", True, "the urgency hint")
    says("urgent 0", False, "no more")
    says("demands 1", True, "the state")
    says("demands 0", False, "no more")
    says("activate", True, "it wants to be the active one")
    assert not told("active-window")
    ipc.action("minimize_window", {"id": window.id})
    assert state(window)["is_urgent"], "minimizing answers nothing"
    says("activate", True, "minimized")
    assert state(window)["is_minimized"]
    goes_to(window)
    assert not state(window)["is_urgent"] and not told("demands-state") and told("active-window")
    read("urgent 1")
    assert not state(window)["is_urgent"], "nothing to ask for here"
    goes_to(other)
    says("urgent-input", False, "an old hint among new ones")
    says("urgent 0", False, "the hint goes")
    says("urgent 1", True, "and comes again")
    window.tell("unmap")
    wait_for(lambda: window.id not in {w["id"] for w in ipc.get_windows()}, "withdrawn")
    window.tell("map")
    window.id = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["title"].startswith(window.name)), None), "mapped again")
    assert not state(window)["is_urgent"] and not told("demands-state"), "it starts anew"


def main():
    rule = '[[window_rules]]\napp_id = "quiet"\nfocus = false\n'
    with tempfile.TemporaryDirectory(prefix="rediwm-attention-") as directory:
        tmp = Path(directory)
        compile_client(tmp)
        build_x11_client(tmp)
        text = config("buttons", "automatic", 1).replace('desktop_mode = "canvas"', 'desktop_mode = "tiling"')
        s = Session(tmp, text + rule, scale="1")
        try:
            first, other = Wayland(s, "attention.first"), Wayland(s, "attention.second")
            by_wayland(first, other)
            print("PASS: Wayland: marked, and not shown, focused or followed", flush=True)
            by_x11(X11(s, "asker"), other)
            print("PASS: X11: hint, state and activation, and what the client is told", flush=True)
            goes_to(other)
            asks(Wayland(s, "quiet"), other, "it opened without the focus")
            print("PASS: a window that opens without the focus is marked", flush=True)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()


if __name__ == "__main__":
    main()
