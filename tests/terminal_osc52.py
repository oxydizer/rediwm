"""OSC 52 copies text on an opted-in PTY without exposing the clipboard."""
import base64
import shutil
import subprocess
import sys

from xwayland_support import wait_for


PROBE = r"""
import os
from pathlib import Path
import select
import sys
import time
import tty

tty.setraw(0)
os.write(1, b"\x1b]2;OSC 52 ready\x07")
for i in range(int(sys.argv[1])):
    cmd = Path(f"osc52-{i}.bin")
    while not cmd.exists():
        time.sleep(0.02)
    data = cmd.read_bytes()
    os.write(1, data[:8])
    time.sleep(0.03)
    sys.stdout.buffer.write(data[8:])
    sys.stdout.buffer.flush()
    os.write(1, f"\x1b]2;OSC 52 step {i}\x07".encode())
    reply = os.read(0, 4096) if select.select([0], [], [], 0.2)[0] else b""
    pending_reply = Path(f"osc52-reply-{i}.tmp")
    pending_reply.write_bytes(reply)
    pending_reply.rename(f"osc52-reply-{i}.bin")
while not Path("osc52-exit").exists():
    time.sleep(0.02)
"""


def check_osc52(ipc, work, launch, windows, title, chord, run, env):
    if not shutil.which("wl-copy") or not shutil.which("wl-paste"):
        return

    def clipboard():
        return subprocess.run(["wl-paste", "--no-newline"], env=env, capture_output=True, timeout=5).stdout

    def sequence(target, data, end=b"\x07"):
        return b"\x1b]52;" + target + b";" + data + end

    def run_probe(options, steps):
        seed = b"local clipboard before OSC 52"
        # RediTerm receives a fresh focus serial after the old selection is set.
        subprocess.run(["wl-copy"], input=seed, env=env, check=True, timeout=5)
        wait_for(lambda: clipboard() == seed, "could not seed the clipboard")
        app = launch(*options, "-e", sys.executable, "-c", PROBE, str(len(steps)))
        ipc.wait_for("window_mapped", app_id="rediwm-terminal")
        win = windows()[0]
        ipc.focus_window(win["id"])
        title("OSC 52 ready")
        for i, (message, expected, background) in enumerate(steps):
            if background:
                chord(29, 42, 20)  # Ctrl+Shift+T
                title("RediTerm")
            command = work / f"osc52-{i}.bin"
            pending = command.with_suffix(".tmp")
            pending.write_bytes(message)
            pending.rename(command)
            reply = work / f"osc52-reply-{i}.bin"
            wait_for(reply.exists, "the OSC 52 probe did not finish the step")
            assert reply.read_bytes() == b"", "OSC 52 emitted data back to the PTY"
            if not background:
                title(f"OSC 52 step {i}")
            wanted = seed if expected is None else expected
            assert clipboard() == wanted, f"unexpected clipboard after OSC 52 step {i}"
            if background:
                run("exit")
                title(f"OSC 52 step {i}")
            command.unlink()
            reply.unlink()
        exit_file = work / "osc52-exit"
        exit_file.touch()
        ipc.wait_for("window_closed", window_id=win["id"])
        assert app.wait(timeout=5) == 0
        exit_file.unlink()

    text = "paste from nvim\nUnicode ✓".encode()
    run_probe((), [(sequence(b"c", base64.b64encode(text)), None, False)])
    alternate = b"tmux copy"
    run_probe(("--osc52-copy",), [
        (sequence(b"c", base64.b64encode(text), b"\x1b\\"), text, False),
        (sequence(b"c", b"?"), text, False),
        (sequence(b"p", b"cHJpbWFyeQ=="), text, False),
        (sequence(b"c", b"Zm9v===="), text, False),
        (sequence(b"c", base64.b64encode(b"x" * (1024 * 1024 + 1))), text, False),
        (sequence(b"", base64.b64encode(alternate).rstrip(b"=")), alternate, False),
        (sequence(b"c", b"YmFja2dyb3VuZA=="), alternate, True),
    ])
    print("PASS: OSC 52 is opt-in, write-only and limited to the focused tab")
