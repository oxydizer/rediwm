"""RediTerm clipboard, terminal mouse, and scrollback link checks."""
import os
import re
import shutil
import shlex
import subprocess
import sys
import time

from PIL import Image

from ipc_client import stop_process
from ui_driver import UIDriver
from xwayland_support import wait_for

CTRL, SHIFT, SPACE, ESCAPE = 29, 42, 57, 1


SELECTION_PROBE = r"""
import os
from pathlib import Path
import sys
import tty

tty.setraw(0)
for i in range(100):
    os.write(1, f"HISTORY_{i:03}\r\n".encode())
os.write(1, b"\x1b[2J\x1b[H\x1b[48;2;38;154;94mone\x1b[0m "
            b"\x1b[48;2;211;81;112mtwo\x1b[0m \x1b[48;2;93;130;201mt\x1b[0mhree"
            b"\x1b]2;selection probe ready\x07")
with Path(sys.argv[1] if len(sys.argv) > 1 else "selection-paste.bin").open("wb", buffering=0) as output:
    while data := os.read(0, 4096):
        if data == b"\t":
            os.write(1, b"\x1b[?1000h\x1b[?1006h\x1b]2;mouse reporting ready\x07")
        else:
            output.write(data)
"""


LINK_PROBE = r"""
import os
import tty

tty.setraw(0)
os.write(1, b"\x1b]8;;https://example.test/history\x07History site\x1b]8;;\x07\r\n")
for i in range(240):
    os.write(1, f"history {i}\r\n".encode())
os.write(1, b"\x1b[2J\x1b[Hhttps://example.test/printed\x1b]2;printed link ready\x07")
os.read(0, 1)
os.write(1, b"\x1b[2J\x1b[H\x1b]8;;https://example.test/osc\x07Labeled site"
            b"\x1b]8;;\x07\x1b]2;OSC link ready\x07")
os.read(0, 1)
"""


def check_primary_selection(ipc, tmp, work, launch, windows, title, env):
    if not (shutil.which("wl-copy") and shutil.which("wl-paste")):
        return
    app = launch("-e", sys.executable, "-c", SELECTION_PROBE)
    sources = []
    try:
        ipc.wait_for("window_mapped", app_id="rediwm-terminal")
        title("selection probe ready")
        wid = windows()[0]["id"]
        ipc.focus_window(wid)
        ipc.wait_for("window_geometry_settled", window_id=wid)
        ipc.wait_for_frame()
        shot = tmp / "selection.png"
        ipc.screenshot(path=str(shot))
        swatches = [(38, 154, 94), (211, 81, 112), (93, 130, 201)]
        client = ipc.get_window_debug(wid)["client_box"]
        with Image.open(shot) as image:
            pixels = image.convert("RGB").load()
            scale = image.width / ipc.get_outputs()[0]["logical_width"]
            left, top = round(client["x"] * scale), round(client["y"] * scale)
            right = round((client["x"] + client["width"]) * scale)
            # Use the color swatches to hit glyphs without depending on the font.
            bounds = {color: [right, image.height, -1, -1] for color in swatches}
            for y in range(top, min(top + round(90 * scale), image.height)):
                for x in range(left, right):
                    if (pixel := pixels[x, y]) in bounds:
                        box = bounds[pixel]
                        box[:] = [min(x, box[0]), min(y, box[1]), max(x, box[2]), max(y, box[3])]
        assert all(box[2] >= 0 for box in bounds.values()), bounds
        one, two, three = [(round((x1 + x2) / (2 * scale)), round((y1 + y2) / (2 * scale)))
                           for x1, y1, x2, y2 in bounds.values()]

        def read_selection(primary):
            args = ["wl-paste", "--no-newline"] + (["--primary"] if primary else [])
            return subprocess.run(args, env=env, capture_output=True, timeout=3).stdout

        def own_selection(text, primary=False):
            args = ["wl-copy", "--foreground"] + (["--primary"] if primary else []) + [text]
            sources.append(subprocess.Popen(args, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
            wait_for(lambda: read_selection(primary) == text.encode(), "wl-copy did not take selection ownership")

        own_selection("ordinary clipboard")
        ipc.click_at(*two)
        ipc.pointer_button(0x110, True)
        assert read_selection(False) == b"ordinary clipboard", "selection copied before release"
        ipc.pointer_button(0x110, False)
        wait_for(lambda: read_selection(True) == b"two", "double click did not publish the word")
        wait_for(lambda: read_selection(False) == b"two", "new windows should copy selections on release")
        log = work / "selection-paste.bin"

        def pasted():
            return log.read_bytes() if log.exists() else b""

        ipc.click_at(*two, button=0x112)
        wait_for(lambda: pasted() == b"two", "middle click did not paste the selected word")

        for _ in range(3):
            ipc.click_at(*two)
        wait_for(lambda: read_selection(True) == b"one two three", "triple click did not select the line")

        for _ in range(2):
            ipc.click_at(*one)
        ipc.key(SHIFT, True)
        ipc.click_at(*three)
        ipc.key(SHIFT, False)
        wait_for(lambda: read_selection(True) == b"one two", "Shift+click did not extend the selection")

        ipc.move_cursor(*two)
        ipc.pointer_button(0x110, True)
        ipc.move_cursor(two[0], client["y"] - 20)
        time.sleep(0.25)
        ipc.pointer_button(0x110, False)
        wait_for(lambda: b"HISTORY_" in read_selection(True), "selection drag did not scroll past the grid edge")

        own_selection("other client", primary=True)
        ipc.click_at(*two, button=0x112)
        wait_for(lambda: pasted() == b"twoother client", "middle click did not paste another client's selection")

        debug = ipc.get_window_debug(wid)
        chrome = debug["chrome_box"]
        ipc.click_at(chrome["x"] + 18, chrome["y"] + debug["titlebar_height"] // 2)
        ipc.wait_for_frame()
        ipc.move_cursor(client["x"] + 55, client["y"] + 124)  # Options.
        ipc.wait_for_frame()
        ipc.click_at(client["x"] + 265, client["y"] + 124)  # Auto copy selection.

        state = tmp / "state/rediwm/terminal-auto-copy-selection"
        wait_for(lambda: state.exists() and state.read_text() == "false\n",
                 "auto-copy preference was not saved")

        own_selection("kept clipboard")
        ipc.click_at(*three)
        ipc.click_at(*three)
        wait_for(lambda: read_selection(True) == b"three", "turning auto copy off changed primary selection")
        assert read_selection(False) == b"kept clipboard", "auto copy stayed enabled"

        # Open the context menu on the selected terminal cell.
        ui = UIDriver(ipc)
        ipc.click_at(*three, button=0x111)
        ipc.wait_for_frame()
        ui.client_click(wid, {"menu": "copy"})
        wait_for(lambda: read_selection(False) == b"three", "context menu did not copy the selection")

        before = pasted()
        ipc.click_at(*three, button=0x111)
        ipc.wait_for_frame()
        ui.client_click(wid, {"menu": "paste"})
        wait_for(lambda: pasted() == before + b"three", "context menu did not paste into the PTY")

        own_selection("other client", primary=True)
        ipc.key_down_up(15)  # Tab enables xterm mouse reporting in the probe.
        title("mouse reporting ready")
        ipc.click_at(*two, button=0x112)
        wait_for(lambda: b"\x1b[<1;" in pasted(), "middle click did not reach the mouse-aware program")
        ipc.key(SHIFT, True)
        ipc.click_at(*two, button=0x112)
        ipc.key(SHIFT, False)
        wait_for(lambda: pasted().endswith(b"other client"), "Shift+middle click did not override mouse reporting")

        ipc.click_at(*two, button=0x111)
        wait_for(lambda: re.search(rb"\x1b\[<2;\d+;\d+m$", pasted()), "right-click release did not reach the mouse-aware program")
        before = pasted()
        ipc.key(SHIFT, True)
        ipc.click_at(x, y, button=0x111)
        ipc.key(SHIFT, False)
        ipc.key_down_up(ESCAPE)
        ipc.key_down_up(SPACE)
        wait_for(lambda: pasted().endswith(b" "), "Escape did not close the context menu")
        assert pasted() == before + b" ", (before, pasted())
    finally:
        for source in sources:
            if source.poll() is None:
                stop_process(source)
        stop_process(app)

    # Run persistence checks after the original clipboard/mouse fixture exits.
    wait_for(lambda: not windows(), "original selection probe did not close")
    sources = []
    app = None

    def ready(exclude=None):
        return wait_for(
            lambda: next((w["id"] for w in windows()
                          if w["id"] != exclude and w["title"] == "selection probe ready"), None),
            "selection probe did not become ready",
        )

    def focus(wid):
        ipc.focus_window(wid)
        ipc.wait_for("window_geometry_settled", window_id=wid)
        ipc.wait_for_frame()

    def select_word(wid, expected, enabled):
        focus(wid)
        client = ipc.get_window_debug(wid)["client_box"]
        shot = tmp / "selection-persistence.png"
        color = {"one": (38, 154, 94), "two": (211, 81, 112)}[expected]
        def locate():
            shot.unlink(missing_ok=True)
            ipc.screenshot(path=str(shot))
            with Image.open(shot) as image:
                pixels = image.convert("RGB").load()
                scale = image.width / ipc.get_outputs()[0]["logical_width"]
                left, top = round(client["x"] * scale), round(client["y"] * scale)
                right = min(image.width, round((client["x"] + client["width"]) * scale))
                hits = [(x, y) for y in range(top, min(top + round(90 * scale), image.height))
                        for x in range(left, right) if pixels[x, y] == color]
                if hits:
                    return (round((min(x for x, _ in hits) + max(x for x, _ in hits)) / (2 * scale)),
                            round((min(y for _, y in hits) + max(y for _, y in hits)) / (2 * scale)))
        point = wait_for(locate, "selection swatch not rendered")
        own_selection("primary sentinel", primary=True)
        own_selection("command block survives")
        ipc.click_at(*point)
        ipc.click_at(*point)
        wait_for(lambda: read_selection(True) == expected.encode(), "word was not selected")
        if enabled:
            wait_for(lambda: read_selection(False) == expected.encode(), "auto-copy was not enabled")
        else:
            assert read_selection(False) == b"command block survives", "disabled auto-copy replaced clipboard"

    def toggle(wid, enabled):
        focus(wid)
        debug = ipc.get_window_debug(wid)
        chrome, client = debug["chrome_box"], debug["client_box"]
        ipc.click_at(chrome["x"] + 18, chrome["y"] + debug["titlebar_height"] // 2)
        ipc.wait_for_frame()
        ipc.move_cursor(client["x"] + 55, client["y"] + 124)
        ipc.wait_for_frame()
        ipc.click_at(client["x"] + 265, client["y"] + 124)
        wait_for(lambda: state.read_text().strip() == str(enabled).lower(), "toggle was not saved")

    try:
        app = launch("-e", sys.executable, "-c", SELECTION_PROBE, "selection-reopened.bin")
        first = ready()
        select_word(first, "one", False)
        # Ctrl+N creates another window on the same connection, with a shell.
        ipc.key(CTRL, True)
        ipc.key_down_up(49)
        ipc.key(CTRL, False)
        second = wait_for(lambda: next((w["id"] for w in windows() if w["id"] != first), None),
                          "same-process window did not open")
        focus(second)
        probe_file = work / "selection-persistence-probe.py"
        probe_file.write_text(SELECTION_PROBE)
        ipc.type_text(shlex.join([sys.executable, str(probe_file), "selection-second.bin"]))
        ipc.key_down_up(28)
        assert ready(exclude=first) == second
        select_word(second, "two", False)
        toggle(second, True)
        select_word(first, "two", True)
        toggle(first, False)
        select_word(second, "one", False)
        toggle(second, True)
        stop_process(app)
        app = None
        wait_for(lambda: not windows(), "shared preference windows did not close")
        app = launch("-e", sys.executable, "-c", SELECTION_PROBE, "selection-enabled.bin")
        select_word(ready(), "one", True)
    finally:
        for source in sources:
            if source.poll() is None:
                stop_process(source)
        if app is not None:
            stop_process(app)
        # Avoid masking an earlier IPC timeout with a second request on the dead socket.
        # The enclosing compositor fixture owns remaining window cleanup.



def check_links_and_scrollbar(ipc, work, launch, windows, title, env):
    opener = work / "xdg-open"
    opener.write_text("#!/bin/sh\nprintf '%s\\n' \"$1\" >> opened-links.txt\n")
    opener.chmod(0o700)
    app = launch("-e", sys.executable, "-c", LINK_PROBE,
                 extra_env={"PATH": str(work) + os.pathsep + os.environ.get("PATH", os.defpath)})
    try:
        ipc.wait_for("window_mapped", app_id="rediwm-terminal")
        title("printed link ready")
        wid = windows()[0]["id"]
        ipc.focus_window(wid)
        ipc.wait_for("window_geometry_settled", window_id=wid)
        box = ipc.get_window_debug(wid)["client_box"]
        point = box["x"] + 22, box["y"] + 15
        # Attach the IPC keyboard before using Escape to dismiss the menu.
        ipc.key_down_up(CTRL)
        ipc.wait_for_frame()
        log = work / "opened-links.txt"

        def opened():
            return log.read_text().splitlines() if log.exists() else []

        def open_link(*expected):
            ipc.key(CTRL, True)
            ipc.click_at(*point)
            ipc.key(CTRL, False)
            wait_for(lambda: opened() == list(expected),
                     lambda: f"expected links {expected!r}, opened {opened()!r}")

        def copy_link(uri):
            if not shutil.which("wl-paste"):
                return
            ipc.click_at(*point, button=0x111)
            ipc.wait_for_frame()
            ipc.key_down_up(ESCAPE)
            ipc.wait_for_frame()
            ipc.click(button=0x111)  # Reopen without moving off the link.
            ipc.wait_for_frame()
            UIDriver(ipc).client_click(wid, {"menu": "copy_link"})

            def clipboard():
                return subprocess.run(["wl-paste", "--no-newline"], env=env, capture_output=True, timeout=3).stdout

            wait_for(lambda: clipboard() == uri.encode(), "context menu did not copy the clicked link")

        ipc.click_at(*point)
        assert not opened(), opened()
        first = "https://example.test/printed"
        copy_link(first)
        open_link(first)
        ipc.key_down_up(SPACE)
        title("OSC link ready")
        second = "https://example.test/osc"
        copy_link(second)
        open_link(first, second)

        # The thumb starts at the live end. Drag it to the oldest history row.
        gutter = box["x"] + box["width"] - 12
        ipc.drag(gutter, box["y"] + box["height"] - 28, gutter, box["y"] - 24)
        open_link(first, second, "https://example.test/history")
        ipc.key_down_up(SPACE)
        assert app.wait(timeout=5) == 0
    finally:
        if app.poll() is None:
            stop_process(app)


HINT_PROBE = r"""
import os
from pathlib import Path
import tty

tty.setraw(0)
os.write(1, b"\x1b[?25lhttps://example.test/top and (https://example.test/paren)\r\n")
os.write(1, b"\x1b]8;;https://example.test/osc\x1b\\click here\x1b]8;;\x1b\\ and http-ish text\r\n")
os.write(1, b"nothttps://example.test/glued\r\n\x1b]2;hint probe ready\x07")
data = b""
while not data.endswith(b" "):
    data += os.read(0, 64)
Path("hint-keys.bin").write_bytes(data)
"""


def check_link_hints(ipc, work, launch, windows, title, chord, env):
    """Ctrl+Shift+O labels the links on screen, newest first; a label opens
    its link, Shift copies it, and nothing typed in the mode reaches the PTY."""
    opener = work / "xdg-open"
    opener.write_text("#!/bin/sh\nprintf '%s\\n' \"$1\" >> hinted-links.txt\n")
    opener.chmod(0o700)
    app = launch("-e", sys.executable, "-c", HINT_PROBE,
                 extra_env={"PATH": str(work) + os.pathsep + os.environ.get("PATH", os.defpath)})
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("hint probe ready")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)
    box = ipc.get_window_debug(wid)["client_box"]
    out = ipc.get_outputs()[0]
    O, A, S, D, X = 24, 30, 31, 32, 45
    log = work / "hinted-links.txt"

    def pixel():  # The first cell of the top row, where its link's label goes.
        return ipc.sample_pixels(round((box["x"] + 9 - out["x"]) * out["scale"]),
                                 round((box["y"] + 13 - out["y"]) * out["scale"]))["pixels"][0] & 0xffffff

    def opened(*expected):
        wait_for(lambda: (log.read_text().splitlines() if log.exists() else []) == list(expected),
                 lambda: f"expected {expected!r}, opened {log.read_text() if log.exists() else ''!r}")

    ipc.wait_for_frame()
    plain = pixel()
    # Bottom up: the OSC 8 link is a, then the row above left to right; the
    # glued URL and http-ish are not links.
    chord(CTRL, SHIFT, O)
    wait_for(lambda: pixel() != plain, "no label appeared over the top link")
    ipc.key_down_up(S)
    opened("https://example.test/top")
    wait_for(lambda: pixel() == plain, "the labels stayed after a link opened")
    chord(CTRL, SHIFT, O)
    ipc.key_down_up(A)
    opened("https://example.test/top", "https://example.test/osc")
    if shutil.which("wl-paste"):
        chord(CTRL, SHIFT, O)
        chord(SHIFT, D)

        def clipboard():
            return subprocess.run(["wl-paste", "--no-newline"], env=env, capture_output=True, timeout=3).stdout

        wait_for(lambda: clipboard() == b"https://example.test/paren", "Shift and a label did not copy its link")
        opened("https://example.test/top", "https://example.test/osc")
    # A letter no label has is ignored, Escape leaves, then keys reach the program.
    chord(CTRL, SHIFT, O)
    ipc.key_down_up(X)
    ipc.key_down_up(ESCAPE)
    ipc.key_down_up(A)
    ipc.key_down_up(SPACE)
    keys = work / "hint-keys.bin"
    got = wait_for(lambda: keys.exists() and keys.read_bytes(), "keys after the hints did not reach the probe")
    assert got == b"a ", got
    ipc.wait_for("window_closed", window_id=wid)
    assert app.wait(timeout=5) == 0
    print("PASS: Ctrl+Shift+O labels links, opens or copies the typed one and keeps its keys from the program")
