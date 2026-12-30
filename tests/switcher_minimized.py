#!/usr/bin/env python3
"""Minimized windows in every style of Alt-Tab, on tiling and scrolling
workspaces: where they stand, and that a switch brings back only its own.
Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint; a Clint without
GLES shows every style as the linear one.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parent / "native_scene")]
from desktop_zoom import build_client, wait_for  # noqa: E402
from ipc_client import IPCError  # noqa: E402
from scrolling import Session  # noqa: E402

CLINT = os.environ.get("REDIWM_TEST_BACKEND") == "clint"
CONFIG = ("[ipc]\nautomation = true\n" if CLINT else "") + """[compositor]
xwayland = false
desktop_mode = "{mode}"
switcher_style = "{style}"
[animations]
enabled = false
[input]
key_repeat_delay = 5000
"""
# Used in the order A B C D; then D is minimized, and after it B, and C is in
# use. From there Tab goes by last use, or along the strip as in the taskbar.
LAST_USE, STRIP = "ADBC", "DABC"


def run(tmp, style, mode):
    build_client(tmp)
    session = Session(tmp, CONFIG.format(style=style, mode=mode), scale="1")
    ipc, ids = session.ipc, {}
    flow = style == "cover_flow" and ipc.get_runtime()["renderer"] != "pixman"
    wanted = STRIP if flow and mode == "scrolling" else LAST_USE

    def focused():
        now = ipc.get_input_state()["keyboard_focused_window_id"]
        return next((name for name, w in ids.items() if w == now), None)

    def minimized():
        return {name for name, w in ids.items() for row in ipc.get_windows() if row["id"] == w and row["is_minimized"]}

    def key(code, pressed):
        try:
            ipc.key(code, pressed)
        except IPCError as error:  # Clint lets go of it when the focus moves.
            assert not pressed and str(error) == "KeyNotHeld", error

    def use(name):
        ipc.focus_window(ids[name])
        wait_for(lambda: focused() == name, f"{name} is in use")

    try:
        for name in "ABCD":
            session.clients[name] = subprocess.Popen(
                [str(tmp / "client"), "--app-id", "minimized." + name.lower(), "--title", name],
                env={**session.env, "REDIWM_TEST_NO_CHILD": "1"}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            ids[name] = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["title"] == name), None), f"{name} opens")
            session.settled(ids[name])
            wait_for(lambda: focused() == name, f"{name} has the focus")
        for steps in (1, 2, 3, 4):
            for name in "ABCD":
                use(name)
            ipc.action("minimize_window", {"id": ids["D"]})
            wait_for(lambda: focused() == "C", "the one before has the focus")
            ipc.action("minimize_window", {"id": ids["B"]})
            wait_for(lambda: minimized() == {"B", "D"}, "both are minimized")
            here = [w["is_focused"] for w in ipc.get_workspaces()]
            key(56, True)
            for _ in range(steps):
                key(15, True)
                key(15, False)
            assert focused() == "C" and minimized() == {"B", "D"}, "nothing changes before the choice"
            key(56, False)
            try:
                wait_for(lambda: focused() == wanted[steps - 1], "the switch")
            except AssertionError:
                raise AssertionError(f"{style}, {mode}: {steps} steps lead to {wanted[steps - 1]}, not {focused()}") from None
            assert minimized() == {"B", "D"} - {wanted[steps - 1]}, "the others stay as they are"
            assert [w["is_focused"] for w in ipc.get_workspaces()] == here, "the workspace stays"
        print(f"PASS: minimized windows, {style}, {mode}", flush=True)
    finally:
        session.stop()


if __name__ == "__main__":
    for style in ("linear", "circular", "cover_flow"):
        for mode in ("tiling", "scrolling"):
            with tempfile.TemporaryDirectory(prefix="rediwm-minimized-") as directory:
                run(Path(directory), style, mode)
