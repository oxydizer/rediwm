"""Check RediTerm zoom keys and the font preference across window restarts."""
import re
import sys

from xwayland_support import wait_for

CTRL, SHIFT, SPACE = 29, 42, 57


FONT_ZOOM_PROBE = r"""
import os
import signal
import sys
import tty
from pathlib import Path

signal.signal(signal.SIGWINCH, signal.SIG_IGN)
tty.setraw(0)
os.write(1, b"\x1b]2;font zoom ready\x07")

def read_until(marker):
    data = b""
    while marker not in data:
        chunk = os.read(0, 256)
        if not chunk:
            raise SystemExit("PTY closed")
        data += chunk
    return data

def query(index):
    os.write(1, b"\x1b[16t")
    Path(f"cell-{index}.txt").write_bytes(read_until(b"t"))

# The harness starts sampling only after the window draws at output density.
read_until(b" ")
if len(sys.argv) > 1:
    for index in range(int(sys.argv[1]), int(sys.argv[2])):
        query(index)
        read_until(b" ")
    raise SystemExit(0)

for index in range(5):
    query(index)
    if index < 4:
        got = read_until(b" ")
        if got != b" ":
            Path(f"leak-{index}.txt").write_bytes(got)
Path("undo.txt").write_bytes(read_until(b" "))
read_until(b" ")
query(5)
"""


def check_font_zoom(ipc, work, launch, windows, title, chord):
    # Cell size comes from CSI 16 t. Zoom keys must not reach the PTY; Ctrl+Shift+- still does.
    key_equal, key_minus, key_0 = 13, 12, 11
    key_kpplus, key_kpminus = 78, 74
    def open_probe(*indexes):
        app = launch("-e", sys.executable, "-c", FONT_ZOOM_PROBE, *(str(index) for index in indexes))
        ipc.wait_for("window_mapped", app_id="rediwm-terminal")
        title("font zoom ready")
        window_id = windows()[0]["id"]
        ipc.focus_window(window_id)
        ipc.wait_for("window_focused", window_id=window_id)
        scale = ipc.get_outputs()[0]["scale"]

        def output_density_ready():
            debug = ipc.get_window_debug(window_id)
            box = debug["client_box"]
            return (box["width"] > 0 and box["height"] > 0
                    and abs(debug["buffer_width"] - box["width"] * scale) <= 2
                    and abs(debug["buffer_height"] - box["height"] * scale) <= 2)

        # The child can set its title and send CSI before the first
        # fractional-scale buffer. Never compare that 1x cell to 1.5x zoom.
        wait_for(output_density_ready, lambda: ("Terminal density did not settle",
                                                scale, ipc.get_window_debug(window_id)))
        ipc.key_down_up(SPACE)
        return app

    app = open_probe()

    def cell_size(index):
        path = work / f"cell-{index}.txt"
        data = wait_for(lambda: path.read_bytes() if path.exists() and path.stat().st_size else None,
                        f"no cell-size reply {index}")
        match = re.fullmatch(rb"\x1b\[6;(\d+);(\d+)t", data)
        assert match, data
        return int(match.group(1)), int(match.group(2))

    def leaked(index):
        path = work / f"leak-{index}.txt"
        assert not path.exists(), path.read_bytes()

    def step(*chords):
        for keys in chords:
            chord(*keys)
        ipc.key_down_up(SPACE)

    base = cell_size(0)
    step((CTRL, key_equal), (CTRL, SHIFT, key_equal), (CTRL, key_kpplus), (CTRL, key_equal))
    leaked(0)
    larger = cell_size(1)
    assert larger[0] > base[0] and larger[1] > base[1], (base, larger)

    step((CTRL, key_minus), (CTRL, key_kpminus), (CTRL, key_minus), (CTRL, key_minus))
    leaked(1)
    restored = cell_size(2)
    assert restored == base, (base, restored)

    step((CTRL, key_minus),)
    leaked(2)
    smaller = cell_size(3)
    assert smaller[0] < base[0] and smaller[1] < base[1], (base, smaller)

    step((CTRL, key_0),)
    leaked(3)
    reset = cell_size(4)
    assert reset == base, (base, reset)

    chord(CTRL, SHIFT, key_minus)
    ipc.key_down_up(SPACE)
    undo = work / "undo.txt"
    got = wait_for(lambda: undo.read_bytes() if undo.exists() and undo.stat().st_size else None,
                   "Ctrl+Shift+- did not reach the shell")
    assert got == b"\x1f ", got
    step(*[(CTRL, key_equal)] * 4)
    assert cell_size(5) == larger
    assert app.wait(timeout=5) == 0

    app = open_probe(6, 8)
    assert cell_size(6) == larger, "the font zoom was lost after reopening RediTerm"
    step((CTRL, key_0),)
    assert cell_size(7) == base
    ipc.key_down_up(SPACE)
    assert app.wait(timeout=5) == 0

    app = open_probe(8, 9)
    assert cell_size(8) == base, "Ctrl+0 did not save the reset for the next window"
    ipc.key_down_up(SPACE)
    assert app.wait(timeout=5) == 0
