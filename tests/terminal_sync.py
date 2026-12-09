"""Verify mode 2026 against the compositor's presented pixels."""
import sys

from xwayland_support import wait_for


PROBE = r"""
import os
from pathlib import Path
import time
import tty

tty.setraw(0)
def wait(name):
    while not Path(name).exists():
        time.sleep(0.002)

def draw(rgb):
    r, g, b = rgb
    os.write(1, f"\x1b[H\x1b[48;2;{r};{g};{b}m".encode() + b" " * 24 + b"\x1b[0m")

os.write(1, b"\x1b[?25l")
draw((190, 35, 57))
os.write(1, b"\x1b]2;sync output ready\x07")
wait("sync-begin")
os.write(1, b"\x1b[?2026h")
draw((20, 70, 220))
os.write(1, b"\x1b[?2026$p")
reply = b""
while not reply.endswith(b"$y"):
    reply += os.read(0, 64)
Path("sync-ack.tmp").write_bytes(reply)
Path("sync-ack.tmp").rename("sync-ack")
wait("sync-finish")
draw((21, 190, 58))
os.write(1, b"\x1b[?2026l")

wait("sync-stall")
os.write(1, b"\x1b[?2026h")
draw((214, 126, 52))
wait("sync-quit")
"""


def check_sync_output(ipc, work, launch, windows, title):
    app = launch("-e", sys.executable, "-c", PROBE)
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("sync output ready")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)
    box = ipc.get_window_debug(wid)["client_box"]
    out = ipc.get_outputs()[0]
    x, y = box["x"] + 20, box["y"] + 13
    scale = out["scale"]

    def pixel():
        return ipc.sample_pixels(round((x - out["x"]) * scale), round((y - out["y"]) * scale))["pixels"][0] & 0xffffff

    wait_for(lambda: pixel() == 0xbe2339, "the original terminal frame did not present")
    (work / "sync-begin").touch()
    ack = work / "sync-ack"
    assert wait_for(lambda: ack.exists() and ack.read_bytes(), "query did not reach the PTY") == b"\x1b[?2026;1$y"
    # A selection press dirties the window independently of terminal output.
    ipc.click_at(x, y)
    ipc.wait_for_frame()
    assert pixel() == 0xbe2339, "the intermediate terminal frame was presented"
    (work / "sync-finish").touch()
    wait_for(lambda: pixel() == 0x15be3a, "ending the batch did not present the final frame")

    (work / "sync-stall").touch()
    wait_for(lambda: pixel() == 0xd67e34, "an unfinished batch froze the window")
    (work / "sync-quit").touch()
    ipc.wait_for("window_closed", window_id=wid)
    assert app.wait(timeout=5) == 0
    print("PASS: mode 2026 batches terminal frames, answers queries and releases on timeout")
