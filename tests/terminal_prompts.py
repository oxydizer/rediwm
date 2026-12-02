"""Prompt jumps (Ctrl+Shift+Up/Down) over OSC 133 marks, checked by presented pixels."""
import sys

from xwayland_support import wait_for

CTRL, SHIFT, SPACE, UP, DOWN = 29, 42, 57, 103, 108

# Two marked prompts, each a coloured row, deep in history below plain lines,
# then a live marked prompt. The keys the probe receives show which jumps
# reached it: none on the normal screen, all on the alternate screen.
PROBE = r"""
import os
from pathlib import Path
import tty

tty.setraw(0)
def prompt(r, g, b):
    os.write(1, f"\x1b]133;A\x07\x1b[48;2;{r};{g};{b}m".encode() + b" " * 24 + b"\x1b[0m\r\n")

def keys(name):
    data = b""
    while not data.endswith(b" "):
        data += os.read(0, 64)
    Path(name).write_bytes(data)

os.write(1, b"\x1b[?25l")
prompt(190, 35, 57)
os.write(1, b"\r\n" * 80)
prompt(20, 70, 220)
os.write(1, b"\r\n" * 80 + b"\x1b]133;A\x07$ \x1b]2;prompt probe ready\x07")
keys("prompt-keys-0.bin")
os.write(1, b"\x1b[?1049h\x1b]2;prompt probe alternate\x07")
keys("prompt-keys-1.bin")
"""

RED, BLUE, BACKGROUND = 0xbe2339, 0x1446dc, 0x28192a


def check_prompt_jumps(ipc, work, launch, windows, title, chord):
    app = launch("-e", sys.executable, "-c", PROBE)
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("prompt probe ready")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)
    box = ipc.get_window_debug(wid)["client_box"]
    out = ipc.get_outputs()[0]
    x, y = box["x"] + 20, box["y"] + 13  # Inside the top row's swatch.

    def top_row(expected, why):
        def pixel():
            return ipc.sample_pixels(round((x - out["x"]) * out["scale"]),
                                     round((y - out["y"]) * out["scale"]))["pixels"][0] & 0xffffff
        wait_for(lambda: pixel() == expected, f"{why}: top row is {pixel():06x}, expected {expected:06x}")

    top_row(BACKGROUND, "the live screen did not present")
    for key, expected, why in (
        (UP, BLUE, "the first jump did not reach the newest prompt above the screen"),
        (UP, RED, "the second jump did not reach the oldest prompt"),
        (UP, RED, "a jump past the oldest prompt moved the view"),
        (DOWN, BLUE, "a jump down did not return to the newer prompt"),
        (DOWN, BACKGROUND, "a jump down past the last prompt did not return to the live screen"),
    ):
        chord(CTRL, SHIFT, key)
        ipc.wait_for_frame()
        top_row(expected, why)

    ipc.key_down_up(SPACE)
    got = wait_for(lambda: (work / "prompt-keys-0.bin").exists() and (work / "prompt-keys-0.bin").read_bytes(),
                   "a key after the jumps did not reach the probe")
    assert got == b" ", got
    # A full-screen program gets the keys, as when no prompt was ever marked.
    title("prompt probe alternate")
    chord(CTRL, SHIFT, UP)
    chord(CTRL, SHIFT, DOWN)
    ipc.key_down_up(SPACE)
    got = wait_for(lambda: (work / "prompt-keys-1.bin").exists() and (work / "prompt-keys-1.bin").read_bytes(),
                   "alternate-screen keys did not reach the probe")
    assert got == b"\x1b[1;6A\x1b[1;6B ", got
    ipc.wait_for("window_closed", window_id=wid)
    assert app.wait(timeout=5) == 0
    print("PASS: Ctrl+Shift+Up/Down jump between marked prompts and pass through on the alternate screen")
