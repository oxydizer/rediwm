#!/usr/bin/env python3
"""Alt-Tab after a window has opened without asking for the focus: it comes
second, and the others keep their order, also on other workspaces.
Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parent / "native_scene")]
from desktop_zoom import build_client, wait_for  # noqa: E402
from scrolling import Session  # noqa: E402

CLINT = os.environ.get("REDIWM_TEST_BACKEND") == "clint"
CONFIG = ("[ipc]\nautomation = true\n" if CLINT else "") + """[compositor]
xwayland = false
desktop_mode = "tiling"
switcher_style = "linear"
[animations]
enabled = false
[[window_rules]]
title = "Quiet"
focus = false
"""


def run(tmp):
    build_client(tmp)
    session = Session(tmp, CONFIG, scale="1")
    ipc, ids = session.ipc, {}

    def focused():
        now = ipc.get_input_state()["keyboard_focused_window_id"]
        return next((name for name, w in ids.items() if w == now), None)

    def add(title, name=None):
        name = name or title
        before = {w["id"] for w in ipc.get_windows()}
        session.clients[name] = subprocess.Popen(
            [str(tmp / "client"), "--app-id", "unasked." + name.lower(), "--title", title],
            env={**session.env, "REDIWM_TEST_NO_CHILD": "1"}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ids[name] = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["id"] not in before), None), f"{name} opens")
        session.settled(ids[name])

    def opened(name):
        add(name)
        wait_for(lambda: focused() == name, f"{name} has the focus")

    def switch(steps, wanted):
        """Holds Alt, presses Tab `steps` times, and lets go."""
        ipc.key(56, True)
        for _ in range(steps):
            ipc.key_down_up(15)
        ipc.key(56, False)
        try:
            wait_for(lambda: focused() == wanted, "the switch")
        except AssertionError:
            raise AssertionError(f"{steps} steps lead to {wanted}, not {focused()}") from None

    def workspace(number, wanted):
        ipc.action("switch_workspace", {"workspace": number})
        wait_for(lambda: focused() == wanted, f"workspace {number} has {wanted}")

    try:
        for name in "ABC":
            opened(name)
        add("Quiet", "Q1")
        assert focused() == "C", "it leaves the focus"
        switch(1, "Q1")  # C Q1 B A
        switch(1, "C")   # Q1 C B A
        switch(2, "B")   # C Q1 B A
        switch(3, "A")   # B C Q1 A
        # Elsewhere: only the windows of that workspace, each in its order.
        workspace(2, None)
        opened("D")
        opened("E")
        add("Quiet", "Q2")
        assert focused() == "E", "it leaves the focus there too"
        workspace(1, "A")
        switch(1, "B")   # A B C Q1
        workspace(2, "E")
        switch(1, "Q2")  # E Q2 D
        switch(2, "D")   # Q2 E D
        # Nothing has the focus when it opens: still ahead of older windows.
        workspace(3, None)
        add("Quiet", "Q3")
        assert focused() is None, "not even alone"
        opened("F")
        switch(1, "Q3")
        # A minimized window goes to the end, and is still reached.
        workspace(1, "B")
        ipc.action("minimize_window", {"id": ids["B"]})
        wait_for(lambda: focused() == "A", "the next one has the focus")
        add("Quiet", "Q4")  # A Q4 C Q1 B
        switch(1, "Q4")
        switch(1, "A")
        ipc.action("minimize_window", {"id": ids["C"]})  # A Q4 Q1 B C
        switch(4, "C")   # C A Q4 Q1 B
        switch(4, "B")   # B C A Q4 Q1
        switch(4, "Q1")
        assert not next(w for w in ipc.get_windows() if w["id"] == ids["B"])["is_minimized"]
    finally:
        session.stop()
    print("PASS: a window that opens without the focus is second to Alt-Tab")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-unasked-") as directory:
        run(Path(directory))
