"""The kitty keyboard protocol end to end: flags a program pushes change what
real key events (presses, repeats, releases, modifier keys) send, per screen."""
import sys
import time

from xwayland_support import wait_for

ESCAPE, TAB, ENTER, SPACE, KEY_A = 1, 15, 28, 57, 30
CTRL, SHIFT, ALT = 29, 42, 56

# Each batch writes its setup, then a title so the test knows the terminal
# parsed it, and records what arrives up to the batch's last bytes.
PROBE = r"""
import os
from pathlib import Path
import tty

tty.setraw(0)
for i, (setup, end) in enumerate((
    (b"\x1b[>5u\x1b[?u", b" "),
    (b"\x1b[=11u", b"\x1b[9;1:3u"),
    (b"\x1b[?1049h\x1b[?u", b" "),
    (b"\x1b[?1049l\x1b[?u\x1b[<u\x1b[?u", b" "),
)):
    os.write(1, setup + f"\x1b]2;kitty keys {i}\x07".encode())
    data = b""
    while not data.endswith(end):
        chunk = os.read(0, 256)
        if not chunk:
            raise SystemExit("PTY closed before the end of the key batch")
        data += chunk
        Path(f"kitty-keys-{i}.part").write_bytes(data)
    Path(f"kitty-keys-{i}.bin").write_bytes(data)
"""


def check_kitty_keys(ipc, work, launch, windows, title, chord):
    app = launch("-e", sys.executable, "-c", PROBE)
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("kitty keys 0")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)

    def batch(i):
        path = work / f"kitty-keys-{i}.bin"
        part = work / f"kitty-keys-{i}.part"
        return wait_for(lambda: path.exists() and path.read_bytes(),
                        lambda: f"batch {i} did not finish: {part.read_bytes() if part.exists() else b''}")

    # Disambiguation with alternate keys: the query answers, Ctrl and Alt keys
    # become CSI u with the Shift key, text and plain Enter stay as they were.
    chord(CTRL, KEY_A)
    chord(ALT, SHIFT, KEY_A)
    ipc.key_down_up(ESCAPE)
    chord(SHIFT, ENTER)
    ipc.key_down_up(KEY_A)
    ipc.key_down_up(ENTER)
    ipc.key_down_up(SPACE)
    got = batch(0)
    assert got == b"\x1b[?5u\x1b[97;5u\x1b[97:65;4u\x1b[27u\x1b[13;2u" + b"a\r ", got

    # Every key with event types: modifier keys in the state after them, a
    # held key's repeats and every release. Space's release from the batch
    # before may land after the new flags, and is then reported too (as kitty
    # does), so this batch ends on a key of its own.
    title("kitty keys 1")
    chord(CTRL, KEY_A)
    ipc.key(KEY_A, True)
    time.sleep(1.0)
    ipc.key(KEY_A, False)
    ipc.key_down_up(TAB)
    got = batch(1).removeprefix(b"\x1b[32;1:3u")
    head = b"\x1b[57442;5u\x1b[97;5u\x1b[97;5:3u\x1b[57442;1:3u\x1b[97u"
    tail = b"\x1b[97;1:3u\x1b[9u\x1b[9;1:3u"
    assert got.startswith(head) and got.endswith(tail), got
    repeats = got[len(head):-len(tail)]
    assert repeats and repeats == b"\x1b[97;1:2u" * (len(repeats) // 9), got

    # The alternate screen starts from its own empty stack, and leaving it
    # brings back the main screen's flags for the program to pop.
    title("kitty keys 2")
    chord(CTRL, KEY_A)
    ipc.key_down_up(SPACE)
    got = batch(2)
    assert got == b"\x1b[?0u\x01 ", got
    title("kitty keys 3")
    chord(CTRL, KEY_A)
    ipc.key_down_up(SPACE)
    got = batch(3)
    assert got == b"\x1b[?11u\x1b[?0u\x01 ", got

    ipc.wait_for("window_closed", window_id=wid)
    assert app.wait(timeout=5) == 0
    print("PASS: the kitty keyboard protocol reports pushed flags, repeats, releases and modifier keys per screen")
