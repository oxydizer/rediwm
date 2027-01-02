#!/usr/bin/env python3
"""RediTerm in a private compositor: shell I/O, tabs, clipboard and color.

Commands and the PTY probe write files. Color swatches are checked by pixel
value, so no OCR or font-specific goldens are needed.
"""
import os
import re
import shlex
import shutil
import socket
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from PIL import Image

from dead_keys import Keyboard, compile_client
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from terminal_desktop import check_desktop_integration
from terminal_drop import check_file_drop
from terminal_font import check_font_zoom
from terminal_sync import check_sync_output
from terminal_tabs import check_new_windows, check_tab_transfer
from terminal_graphics import check_image_placement
from terminal_ime import check_ime
from terminal_osc52 import check_osc52
from terminal_prompts import check_prompt_jumps
from terminal_kitty_keys import check_kitty_keys
from terminal_shell_integration import check_rediterm_shells
from terminal_selection import check_link_hints, check_links_and_scrollbar, check_primary_selection
from xwayland_support import wait_for

CTRL, SHIFT, ENTER, KEY_C, KEY_V, SPACE = 29, 42, 28, 46, 47, 57
KEY_F, KEY_T, KEY_W, DOWN = 33, 20, 17, 108
ESCAPE, TAB, RIGHT, UP = 1, 15, 106, 103
ALT, PAGE_UP, PAGE_DOWN = 56, 104, 109
KEY_1, KEY_3, KEY_4, KEY_9 = 2, 4, 5, 10
CURSOR_RGB = (252, 203, 150)

KEY_PROBE = r"""
import os
from pathlib import Path
import tty

tty.setraw(0)
os.write(1, b"\x1b]2;key probe ready\x07")
for batch in range(3):
    data = b""
    while not data.endswith(b" "):
        chunk = os.read(0, 256)
        if not chunk:
            raise SystemExit("PTY closed before the end of the key batch")
        data += chunk
    Path(f"keys-{batch}.bin").write_bytes(data)
"""

SEARCH_PROBE = r"""
import os
import signal
import tty
from pathlib import Path

signal.signal(signal.SIGWINCH, signal.SIG_IGN)
tty.setraw(0)
os.write(1, b"NEEDLE\x1b[48;2;220;30;30m    \x1b[0m\r\n")
for _ in range(100):
    os.write(1, b"~\r\n")
os.write(1, b"\x1b]2;search ready\x07")
data = b""
while b" " not in data:
    chunk = os.read(0, 64)
    if not chunk:
        raise SystemExit("closed")
    data += chunk
Path("search-key.txt").write_bytes(data)
"""

RESIZE_PROBE = r"""
import os
from pathlib import Path
import tty

tty.setraw(0)
length = os.get_terminal_size().columns - 3
os.write(1, b"A" * length + b"\x1b]2;resize probe ready\x07")
Path("resize-length.txt").write_text(str(length))
for step in range(3):
    assert os.read(0, 1) == b" "
    cols = os.get_terminal_size().columns
    os.write(1, b"\x1b[6n")
    reply = b""
    while not reply.endswith(b"R"):
        data = os.read(0, 16)
        if not data:
            raise SystemExit("PTY closed before the cursor report")
        reply += data
    Path(f"resize-{step}.bin").write_bytes(str(cols).encode() + b" " + reply)
"""


COLOR_PROBE = r"""
import os
from pathlib import Path
import select
import tty

tty.setraw(0)
os.write(1, b"\x1b]10;?\x07\x1b]11;?\x1b\\\x1b]12;?\x07\x1b]4;1;?;17;?\x07")
reply = b""
while reply.count(b"\x1b\\") < 5:
    if not select.select([0], [], [], 2)[0]:
        raise SystemExit(f"Incomplete color reply: {reply!r}")
    reply += os.read(0, 4096)
Path("colors.txt").write_bytes(reply)
os.write(1, b"\x1b[?1049h\x1b[?25l\x1b[H"
            b"\x1b[41m            \x1b[48;5;17m            "
            b"\x1b[48;2;42;124;176m            \x1b[0m"
            b"\x1b]2;color swatches\x07")
for title, sequence in (
    (b"caret right", b"\x1b[3;8H\x1b[2 q\x1b[?25h"),
    (b"caret left", b"\x1b[3;2H"),
    (b"caret next row", b"\x1b[4;8H"),
    (b"caret hidden", b"\x1b[?25l"),
    (b"before newline", b"\x1b[?1049l\x1b[2J\x1b[3;12H\x1b[2 q\x1b[?25h"),
    (b"after newline", b"\r\n"),
):
    key = os.read(0, 1)
    if title == b"after newline":
        assert key == b"\r", key
    os.write(1, sequence + b"\x1b]2;" + title + b"\x07")
os.read(0, 1)
"""


def caret_bounds(ipc, window_id, path):
    path.unlink(missing_ok=True)
    ipc.screenshot(path=str(path), window_id=window_id)
    with Image.open(path) as image:
        # The probe uses only the first few rows and columns.
        strip = image.convert("RGB").crop((0, 0, 200, 240))
        pixels = strip.load()
        points = [(x, y) for y in range(strip.height) for x in range(strip.width) if pixels[x, y] == CURSOR_RGB]
    if not points:
        return None
    x, y = zip(*points)
    return min(x), min(y), max(x) + 1, max(y) + 1


def check_caret(ipc, window_id, caret_shot, windows):
    def step(title, key=SPACE):
        ipc.key_down_up(key)
        wait_for(lambda: windows()[0]["title"] == title, f"cursor probe did not reach {title}")

    def capture():
        return caret_bounds(ipc, window_id, caret_shot)

    ipc.focus_window(window_id)
    step("caret right")
    ipc.wait_for_frame()
    right = capture()
    step("caret left")
    time.sleep(0.07)
    middle = capture()
    time.sleep(0.5)
    left = capture()
    assert right and middle and left, (right, middle, left)
    assert left[0] < middle[0] < right[0] and right[1] == middle[1] == left[1], (right, middle, left)
    assert abs((middle[2] - middle[0]) - (right[2] - right[0])) <= 1, (right, middle)
    step("caret next row")
    ipc.wait_for_frame()
    next_row = capture()
    assert next_row and next_row[0] == right[0] and next_row[1] > right[1], (right, next_row)
    step("caret hidden")
    ipc.wait_for_frame()
    assert capture() is None

    step("before newline")
    ipc.wait_for_frame()
    start = capture()
    step("after newline", ENTER)
    time.sleep(0.1)
    middle = capture()
    time.sleep(0.75)
    end = capture()
    assert start and middle and end, (start, middle, end)
    assert end[0] < middle[0] < start[0] and start[1] < middle[1] < end[1], (start, middle, end)


def check_tab_directories(ipc, work, launch, windows, title, chord, run):
    shell_dir = work / "shell directory"
    reported_dir = work / "reported # directory"
    job_dir = work / "foreground job"
    for path in (shell_dir, reported_dir, job_dir):
        path.mkdir()

    app = launch()
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    win = windows()[0]
    ipc.focus_window(win["id"])

    def open_and_check(expected, old_title):
        chord(CTRL, SHIFT, KEY_T)
        title("RediTerm")
        marker = work / "new-tab-cwd.txt"
        marker.unlink(missing_ok=True)
        run(f"pwd -P > {shlex.quote(str(marker))}")
        got = wait_for(lambda: marker.exists() and marker.read_text(), "the new tab did not print its directory")
        assert got.rstrip("\n") == str(expected), (got, expected)
        run("exit")
        title(old_title)

    run(f"cd {shlex.quote(str(shell_dir))} && printf '\\033]2;shell cwd ready\\007'")
    title("shell cwd ready")
    open_and_check(shell_dir, "shell cwd ready")

    def report(uri, label):
        run(f"printf '\\033]7;%s\\007\\033]2;%s\\007' {shlex.quote(uri)} {shlex.quote(label)}")
        title(label)

    local_uri = reported_dir.as_uri().replace("file://", f"file://{socket.gethostname()}", 1)
    report(local_uri, "OSC cwd ready")
    open_and_check(reported_dir, "OSC cwd ready")

    report("file://localhost/invalid%00path", "invalid OSC cwd")
    open_and_check(shell_dir, "invalid OSC cwd")

    report(reported_dir.as_uri().replace("file://", "file://remote.invalid", 1), "remote OSC cwd")
    open_and_check(shell_dir, "remote OSC cwd")

    command = (f"import os,termios,tty; os.chdir({str(job_dir)!r}); old = termios.tcgetattr(0); "
               "tty.setraw(0); os.write(1, b'\\x1b]2;foreground cwd ready\\x07'); os.read(0, 1); "
               "termios.tcsetattr(0, termios.TCSANOW, old)")
    run(f"{shlex.quote(sys.executable)} -c {shlex.quote(command)}; printf '\\033]2;foreground cwd done\\007'")
    title("foreground cwd ready")
    open_and_check(job_dir, "foreground cwd ready")

    ipc.key_down_up(SPACE)
    title("foreground cwd done")
    run("exit")
    ipc.wait_for("window_closed", window_id=win["id"])
    assert app.wait(timeout=5) == 0


def check_scrollback_search(ipc, tmp, work, launch, windows, title, chord, activation):
    # The red cells sit on the matched line, past the match, so they stay a
    # solid fill once search scrolls that line into view.
    marker = (220, 30, 30)
    received_keys = work / "search-key.txt"
    received_keys.unlink(missing_ok=True)
    app = launch("-e", sys.executable, "-c", SEARCH_PROBE)
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("search ready")
    win = windows()[0]
    ipc.focus_window(win["id"])

    def color_count(name, rgb):
        path = tmp / name
        path.unlink(missing_ok=True)
        ipc.screenshot(path=str(path), window_id=win["id"])
        with Image.open(path) as image:
            found = image.convert("RGB").getcolors(image.width * image.height) or []
        return {pixel: count for count, pixel in found}.get(rgb, 0)

    background = (40, 25, 42)
    wait_for(lambda: color_count("search-before.png", background) > 100, "the terminal did not paint")
    assert color_count("search-before.png", marker) == 0, "the marker was already on screen"
    if activation == "shortcut":
        chord(CTRL, SHIFT, KEY_F)
    elif activation == "context":
        ipc.wait_for("window_geometry_settled", window_id=win["id"])
        debug = ipc.get_window_debug(win["id"])
        client = debug["client_box"]
        x, y = client["x"] + 80, client["y"] + 80
        ipc.click_at(x, y, button=0x111)
        ipc.wait_for_frame()
        ipc.click_at(x + 40, y + 118)
    else:
        ipc.wait_for("window_geometry_settled", window_id=win["id"])
        debug = ipc.get_window_debug(win["id"])
        chrome = debug["chrome_box"]
        client = debug["client_box"]
        ipc.click_at(chrome["x"] + 18, chrome["y"] + debug["titlebar_height"] // 2)
        ipc.wait_for_frame()
        if activation == "mouse":
            ipc.click_at(client["x"] + 55, client["y"] + 92)  # Find, below New tab.
        else:
            ipc.key_down_up(DOWN)  # New Window.
            ipc.key_down_up(DOWN)  # New tab.
            ipc.key_down_up(DOWN)  # Find.
            ipc.key_down_up(ENTER)
    for key in (49, 18, 18, 32, 38, 18):  # n e e d l e
        ipc.key_down_up(key)
    assert app.poll() is None, "search keys reached the probe"
    shown = wait_for(lambda: count if (count := color_count("search-after.png", marker)) > 100 else None,
                     "search did not reveal the marked line")
    assert shown > 100, shown
    ipc.key_down_up(ESCAPE)
    ipc.key_down_up(44)  # Z
    ipc.key_down_up(SPACE)
    got = wait_for(lambda: received_keys.read_bytes() if received_keys.exists() else None,
                   "a key after closing search did not reach the probe")
    assert got == b"z ", got
    assert app.wait(timeout=5) == 0


def check_key_encoding(ipc, tmp, work, launch, windows, title, chord):
    # Read the exact bytes delivered by Wayland keys to a raw PTY.
    app = launch("-e", sys.executable, "-c", KEY_PROBE)
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("key probe ready")
    ipc.focus_window(windows()[0]["id"])

    def expect_keys(batch, expected):
        path = work / f"keys-{batch}.bin"
        received = wait_for(lambda: path.exists() and path.read_bytes(),
                            f"key probe received no input for batch {batch}")
        assert received == expected + b" ", (received, expected)

    for key in (23, 50, 36, 26, 53, 14, KEY_V):  # I, M, J, [, /, Backspace, V
        chord(CTRL, key)
    for key in (72, 80, 75, 77, 71, 79, 83):  # keypad 8, 2, 4, 6, 7, 1, .
        ipc.key_down_up(key)
    ipc.key_down_up(69)  # NumLock
    ipc.key_down_up(72)
    ipc.key_down_up(69)
    # With a single tab, the tab keys belong to the program.
    chord(ALT, KEY_1)
    chord(CTRL, PAGE_UP)
    chord(CTRL, PAGE_DOWN)
    chord(CTRL, SHIFT, PAGE_UP)
    ipc.key_down_up(SPACE)
    expect_keys(0, b"\t\r\n\x1b\x1f\x1b\x7f\x16\x1b[A\x1b[B\x1b[D\x1b[C\x1b[H\x1b[F\x1b[3~8"
                   b"\x1b1\x1b[5;5~\x1b[6;5~\x1b[5;6~")

    compile_client(tmp)
    # IPC injection uses a fixed US keymap. Use the virtual-keyboard protocol
    # to send a Russian group alongside Dvorak, then with no Latin group.
    for batch, layout, variant, ctrl_keys, expected in (
        (1, "ru,us", ",dvorak", (23,), b"\x03"),  # Dvorak C is on the US I key.
        (2, "ru", "", (KEY_C, 26), b"\x03\x1b"),
    ):
        keyboard = Keyboard(tmp, layout, variant)
        try:
            keyboard.press(KEY_C)
            keyboard.send("mods 4 0 0 0")  # XKB's Control modifier
            for key in ctrl_keys:
                keyboard.press(key)
            keyboard.send("mods 0 0 0 0")
            keyboard.press(SPACE)
            expect_keys(batch, "с".encode() + expected)
        finally:
            keyboard.close()
    assert app.wait(timeout=5) == 0


def check_reflow(ipc, work, launch, windows, title):
    app = launch("-e", sys.executable, "-c", RESIZE_PROBE)
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    title("resize probe ready")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)
    start = ipc.get_window_debug(wid)["client_box"]

    def resize(width):
        ipc.action("set_window_size", {"id": wid, "width": width, "height": start["height"]})
        wait_for(lambda: ipc.get_window_debug(wid)["client_box"]["width"] == width, "terminal did not resize")
        ipc.wait_for("window_geometry_settled", window_id=wid)

    length_path = work / "resize-length.txt"
    length = int(wait_for(lambda: length_path.exists() and length_path.read_text(), "no resize probe length"))
    widths = []
    for step, width in enumerate((start["width"], start["width"] // 2, start["width"])):
        if step:
            resize(width)
        ipc.key_down_up(SPACE)
        path = work / f"resize-{step}.bin"
        data = wait_for(lambda: path.exists() and path.read_bytes(), "no resize probe cursor report")
        size, reply = data.split(b" ", 1)
        cols = int(size)
        widths.append(cols)
        row, col = divmod(length, cols)
        if col == 0:
            row, col = row - 1, cols
        else:
            col += 1
        assert reply == f"\x1b[{row + 1};{col}R".encode(), (length, cols, reply)
    assert widths[1] < length < widths[0] == widths[2], widths
    assert app.wait(timeout=5) == 0


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-terminal-") as directory:
        tmp = Path(directory)
        work = tmp / "work"
        work.mkdir()
        binary = os.environ.get("REDIWM_TEST_TERMINAL", str(ROOT / "zig-out/bin/rediwm-terminal"))
        applications = tmp / "data/applications"
        applications.mkdir(parents=True)
        (applications / "terminal-command-fixture.desktop").write_text(
            '[Desktop Entry]\nType=Application\nName=Terminal command fixture\nTerminal=true\n'
            f'Path={work}\nExec=/bin/sh -c "test -t 0 && echo $TERM > desktop-command.txt"\n')
        env = dict(HOME=directory, TERMINAL="", SHELL="/bin/sh",
                   XDG_CONFIG_HOME=str(tmp / "config"), XDG_DATA_HOME=str(tmp / "data"), XDG_CACHE_HOME=str(tmp / "cache"),
                   XDG_STATE_HOME=str(tmp / "state"), DBUS_SESSION_BUS_ADDRESS="",
                   DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus",
                   WLR_RENDERER_ALLOW_SOFTWARE="1", LANG="C", LC_ALL="C")
        wallpaper = tmp / "wallpaper.png"
        Image.new("RGB", (32, 32), (104, 144, 188)).save(wallpaper)
        compositor, log = spawn_compositor(
            tmp, scale=os.environ.get("REDIWM_TEST_SCALE", "1"), env_extra=env,
            config_content=f'[compositor]\nxwayland = false\nfocus_zoom = "keep"\nwallpaper = "{wallpaper}"\n'
                           '[animations]\nenabled = false\n[theme]\nshadow = "#00000000"\nterminal_fg = "#eeddbc"\nterminal_bg = "#28192a"\n'
                           'terminal_cursor = "#fccb96"\nterminal_red = "#d57d6f"\n',
            binary=os.environ.get("REDIWM_TEST_BINARY"))
        app_config = tmp / "terminal.toml"
        # Grow the client glide so a screenshot can sample it while the compositor stays at rest.
        app_config.write_text((tmp / "rediwm-config.toml").read_text().replace("enabled = false", "enabled = true") +
                              '[input]\ncaret_motion_ms = 500\n')
        apps = []
        try:
            with IPCClient(tmp, timeout=20) as ipc:
                ipc.wait_for("wallpaper_presented")
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                app_env = dict(os.environ, **env, XDG_RUNTIME_DIR=directory, WAYLAND_DISPLAY=display,
                               REDIWM_CONFIG=str(app_config),
                               PS1="$ ", ENV="")
                app_env.pop("REDIWM_THEME", None)

                def launch(*args, extra_env=None):
                    app_log = (tmp / f"terminal-{len(apps)}.log").open("w")
                    app = subprocess.Popen([binary, *args], env=dict(app_env, **(extra_env or {})), cwd=work,
                                           stdout=app_log, stderr=app_log)
                    apps.append(app)
                    return app

                def windows():
                    return [w for w in ipc.get_windows() if w["app_id"] == "rediwm-terminal"]

                def run(command):
                    ipc.type_text(command)
                    ipc.key_down_up(ENTER)

                def chord(*keys):
                    for key in keys:
                        ipc.key(key, True)
                    for key in reversed(keys):
                        ipc.key(key, False)

                def read(name):
                    path = work / name
                    return path.read_text() if path.exists() else None

                def title(expected):
                    wait_for(lambda: len(windows()) == 1 and windows()[0]["title"] == expected,
                             f"expected one terminal window titled {expected!r}")

                def tab_widget(name):
                    widgets = ipc.get_widget_tree(f"window/{win['id']}")["widgets"]
                    return next((widget for widget in widgets if widget["name"] == name), None)

                def click_tab_widget(name):
                    box = wait_for(lambda: tab_widget(name), f"titlebar tab control {name} missing")["global_box"]
                    ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)

                def open_titlebar_menu(fullscreen=False):
                    debug = ipc.get_window_debug(win["id"])
                    client = debug["client_box"]
                    if fullscreen:
                        ipc.click_at(client["x"] + 20, client["y"] + 19)
                    else:
                        chrome = debug["chrome_box"]
                        ipc.click_at(chrome["x"] + 18, chrome["y"] + debug["titlebar_height"] // 2)
                    ipc.wait_for_frame()
                    return client

                def menu_new_tab(fullscreen=False):
                    client = open_titlebar_menu(fullscreen)
                    ipc.click_at(client["x"] + 55, client["y"] + (98 if fullscreen else 60))

                check_desktop_integration(ipc, tmp, work, launch, windows, chord, app_config)

                app = launch()
                ipc.wait_for("window_mapped", app_id="rediwm-terminal")
                win = windows()[0]
                assert win["title"] == "RediTerm", win
                ipc.focus_window(win["id"])
                ipc.wait_for("window_geometry_settled", window_id=win["id"])

                # The shell starts in the launch directory and reaches the PTY.
                run("pwd > cwd.txt; printf '%s %s %s\\n' \"$TERM\" \"$COLORTERM\" \"$KITTY_WINDOW_ID\" > term.txt")
                wait_for(lambda: read("term.txt") == "xterm-256color truecolor 0\n",
                         "the shell did not report the expected terminal capabilities")
                assert read("cwd.txt") == f"{work}\n", read("cwd.txt")

                # OSC 2 becomes the window title.
                run("printf '\\033]2;build: done\\007'")
                wait_for(lambda: windows()[0]["title"] == "build: done", "the title was not applied")

                check_new_windows(ipc, work, windows, chord, run, open_titlebar_menu, win["id"])

                # Select a whole row of output, copy it, paste it into a command.
                run("clear; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo COPYME; done")
                ipc.wait_for_frame()
                box = ipc.get_window_debug(win["id"])["client_box"]
                y = box["y"] + 90  # A row of output at any plausible cell height.
                ipc.drag(box["x"] + 2, y, box["x"] + box["width"] - 4, y)
                chord(CTRL, SHIFT, KEY_C)
                ipc.type_text("printf %s \"")
                chord(CTRL, SHIFT, KEY_V)
                run("\" > pasted.txt")
                wait_for(lambda: read("pasted.txt") == "COPYME", f"paste wrote {read('pasted.txt')!r}")
                if shutil.which("wl-copy") and shutil.which("wl-paste"):
                    # Other clients read the selection and paste into the shell.
                    copied = subprocess.run(["wl-paste", "--no-newline"], env=app_env, stdout=subprocess.PIPE,
                                            timeout=5, check=True).stdout
                    assert copied == b"COPYME", copied
                    source = subprocess.Popen(["wl-copy", "--foreground", "--paste-once"],
                                              stdin=subprocess.PIPE, env=app_env)
                    apps.append(source)
                    source.stdin.write(b"printf external > external.txt")
                    source.stdin.close()
                    # RediTerm offers only text/plain types; wl-copy adds X11 names.
                    wait_for(lambda: b"STRING" in subprocess.run(["wl-paste", "--list-types"], env=app_env,
                                                                 capture_output=True, timeout=3).stdout,
                             "wl-copy did not take the selection")
                    chord(CTRL, SHIFT, KEY_V)
                    source.wait(timeout=5)  # Served; RediTerm reads it on its next wakeup.
                    time.sleep(0.2)
                    ipc.key_down_up(ENTER)
                    wait_for(lambda: read("external.txt") == "external", "an external paste did not arrive")

                # The menu makes a new shell in the same window. A hidden tab
                # still drains its PTY, including output larger than the tty buffer.
                run("tab_value=original; (while [ ! -e drain ]; do sleep .05; done; "
                    "yes background | head -n 5000; printf '\\033]2;first tab drained\\007'; touch drained; "
                    "for step in 1\\;25 1\\;75 0; do "
                    "while [ ! -e \"progress-$step\" ]; do sleep .05; done; "
                    "printf '\\033]9;4;%s\\033\\\\' \"$step\"; done) &")
                wait_for(lambda: tab_widget("tab_new"), "the titlebar strip did not appear")
                menu_new_tab()
                title("RediTerm")
                run("printf '%s' \"${tab_value-unset}\" > tab-value.txt; touch drain; printf '\\033]2;second tab\\007'")
                title("second tab")
                assert read("tab-value.txt") == "unset", read("tab-value.txt")
                wait_for(lambda: (work / "drained").exists(), "the hidden PTY stopped draining")

                # The inactive shell reports progress while the second tab stays selected.
                # Compare only the tab label area, with the pointer outside the strip.
                debug = ipc.get_window_debug(win["id"])
                client = debug["client_box"]
                ipc.move_cursor(client["x"] + 45, client["y"] + 45)
                ipc.wait_for_frame()
                wait_for(lambda: tab_widget("tab/1")["label"] == "first tab drained",
                         "the background tab title did not settle")
                progress_boxes = [tab_widget(f"tab/{i}")["global_box"] for i in (1, 2)]
                logical_width = ipc.get_outputs()[0]["logical_width"]
                progress_shot = tmp / "terminal-progress.png"

                def tab_labels():
                    progress_shot.unlink(missing_ok=True)
                    ipc.screenshot(path=str(progress_shot))
                    labels = []
                    with Image.open(progress_shot) as image:
                        scale = image.width / logical_width
                        for box in progress_boxes:
                            bounds = (box["x"] + 8, box["y"] + 4, box["x"] + 48, box["y"] + box["height"] - 4)
                            labels.append(image.crop(tuple(round(coord * scale) for coord in bounds)).tobytes())
                    return labels

                idle_label, second_label = tab_labels()

                def changed_label(previous):
                    first, second = tab_labels()
                    assert second == second_label, "background progress changed the selected tab"
                    return first if first != previous else None

                (work / "progress-1;25").touch()
                quarter = wait_for(lambda: changed_label(idle_label), "background tab did not show progress")
                (work / "progress-1;75").touch()
                wait_for(lambda: changed_label(quarter), "background tab progress did not fill")
                (work / "progress-0").touch()
                wait_for(lambda: tab_labels()[0] == idle_label, "background tab progress did not clear")
                title("second tab")

                click_tab_widget("tab_new")
                title("RediTerm")
                run("printf '\\033]2;third tab\\007'")
                title("third tab")

                ipc.fullscreen(win["id"])
                wait_for(lambda: ipc.get_window_debug(win["id"])["fullscreen"], "terminal did not enter fullscreen")
                ipc.wait_for("window_geometry_settled", window_id=win["id"])
                menu_new_tab(fullscreen=True)
                title("RediTerm")
                run("printf '\\033]2;fourth tab\\007'")
                title("fourth tab")
                # Ctrl+Tab reaches the client even with its own tab strip.
                chord(CTRL, TAB)
                title("first tab drained")
                chord(CTRL, SHIFT, TAB)
                title("fourth tab")
                ipc.fullscreen(win["id"])
                wait_for(lambda: not ipc.get_window_debug(win["id"])["fullscreen"], "terminal did not leave fullscreen")
                ipc.wait_for("window_geometry_settled", window_id=win["id"])

                # Cycle in both directions, jump by position, and move the active tab.
                chord(CTRL, PAGE_DOWN)
                title("first tab drained")
                chord(CTRL, PAGE_UP)
                title("fourth tab")
                chord(CTRL, SHIFT, PAGE_DOWN)  # Already at the right edge.
                chord(ALT, KEY_1)
                title("first tab drained")
                chord(ALT, KEY_9)  # No ninth tab.
                chord(CTRL, SHIFT, PAGE_UP)  # Already at the left edge.
                chord(ALT, KEY_4)
                title("fourth tab")
                chord(CTRL, SHIFT, PAGE_UP)
                title("fourth tab")
                chord(ALT, KEY_4)
                title("third tab")
                chord(ALT, KEY_3)
                title("fourth tab")
                chord(CTRL, SHIFT, PAGE_DOWN)
                chord(ALT, KEY_3)
                title("third tab")
                chord(ALT, KEY_4)
                title("fourth tab")

                click_tab_widget("tab/1")
                title("first tab drained")
                run("printf '%s' \"$tab_value\" > original-value.txt")
                wait_for(lambda: read("original-value.txt") == "original", "the first shell lost its state")
                click_tab_widget("tab/4/close")
                wait_for(lambda: tab_widget("tab/4") is None, "the background tab did not close")
                title("first tab drained")
                run("exit")
                title("second tab")
                chord(CTRL, SHIFT, KEY_W)
                title("third tab")
                # The final shell's exit closes the window.
                run("exit")
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0

                # -e runs a command on the PTY instead of the shell.
                app = launch("-e", "sh", "-c", "tty > tty.txt; printf '%s' \"$KITTY_WINDOW_ID\" > e.txt",
                             extra_env={"KITTY_WINDOW_ID": "12345"})
                wait_for(lambda: read("e.txt") == "0", "-e did not advertise Kitty graphics")
                assert read("tty.txt").startswith("/dev/pts/"), read("tty.txt")
                assert app.wait(timeout=5) == 0

                app = launch("--hold", "-e", "sh", "-c", "exit 0")
                ipc.wait_for("window_mapped", app_id="rediwm-terminal")
                title("Exited (0) · RediTerm")
                held = windows()[0]["id"]
                ipc.focus_window(held)
                chord(CTRL, SHIFT, KEY_W)
                ipc.wait_for("window_closed", window_id=held)
                assert app.wait(timeout=5) == 0

                # Full-screen programs probe the theme and paint with both indexed and RGB colors.
                app = launch("-e", sys.executable, "-c", COLOR_PROBE)
                ipc.wait_for("window_mapped", app_id="rediwm-terminal")
                win = windows()[0]
                wait_for(lambda: read("colors.txt"), "no color replies came back through the PTY")
                assert (work / "colors.txt").read_bytes() == (
                    b"\x1b]10;rgb:eeee/dddd/bcbc\x1b\\\x1b]11;rgb:2828/1919/2a2a\x1b\\"
                    b"\x1b]12;rgb:fcfc/cbcb/9696\x1b\\\x1b]4;1;rgb:d5d5/7d7d/6f6f\x1b\\"
                    b"\x1b]4;17;rgb:0000/0000/5f5f\x1b\\"
                )
                wait_for(lambda: windows()[0]["title"] == "color swatches", "swatches were not drawn")
                ipc.wait_for_frame()
                shot = tmp / "colors.png"
                ipc.screenshot(path=str(shot), window_id=win["id"])
                with Image.open(shot) as image:
                    colors = {rgb: count for count, rgb in image.convert("RGB").getcolors(image.width * image.height)}
                for rgb in [(213, 125, 111), (0, 0, 95), (42, 124, 176), (40, 25, 42)]:
                    assert colors.get(rgb, 0) > 100, (rgb, colors.get(rgb, 0))

                # Use the titlebar menu's keyboard navigation. No click
                # coordinates for the submenu or its color choices.
                color_state = tmp / "state/rediwm/terminal-color-scheme"
                for mode, down_keys, rgb in (
                    ("light", 2, (248, 248, 248)),
                    ("dark", 3, (24, 24, 24)),
                    ("system", 1, (40, 25, 42)),
                ):
                    open_titlebar_menu()
                    ipc.key_down_up(UP)  # Color Scheme is the last main row.
                    ipc.key_down_up(RIGHT)
                    for _ in range(down_keys):
                        ipc.key_down_up(DOWN)
                    ipc.key_down_up(ENTER)
                    wait_for(lambda: color_state.exists() and color_state.read_text() == mode + "\n",
                             f"Terminal did not save the {mode} color scheme")

                    def shows_scheme():
                        shot.unlink(missing_ok=True)
                        ipc.screenshot(path=str(shot), window_id=win["id"])
                        with Image.open(shot) as image:
                            return dict((sample, count) for count, sample in
                                        image.convert("RGB").getcolors(image.width * image.height)).get(rgb, 0) > 100

                    wait_for(shows_scheme, f"Terminal did not repaint with {mode} colors")

                check_caret(ipc, win["id"], tmp / "caret.png", windows)
                # A lone -e command is active even without a process below it.
                ipc.close_window(win["id"])
                ipc.wait_for_frame()
                ipc.key_down_up(ESCAPE)
                title("after newline")
                assert app.poll() is None
                ipc.close_window(win["id"])
                ipc.wait_for_frame()
                ipc.key_down_up(TAB)
                ipc.key_down_up(ENTER)
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0

                app = launch()
                ipc.wait_for("window_mapped", app_id="rediwm-terminal")
                win = windows()[0]
                ipc.focus_window(win["id"])
                run("exec sh -c 'trap \"echo hup > hup.txt; exit 0\" HUP; echo ready > ready.txt; "
                    "while :; do sleep 1; done'")
                wait_for(lambda: read("ready.txt") == "ready\n", "the shell did not start")
                chord(CTRL, SHIFT, KEY_T)
                wait_for(lambda: tab_widget("tab/2"), "the new tab shortcut did not open a shell")

                # A busy background tab asks before closing. Cancel leaves the
                # current tab usable and the target's job running.
                click_tab_widget("tab/1/close")
                ipc.wait_for_frame()
                ipc.key_down_up(ESCAPE)
                run("printf yes > tab-canceled.txt")
                wait_for(lambda: read("tab-canceled.txt") == "yes", "tab close did not cancel")
                assert tab_widget("tab/1") and read("hup.txt") is None

                # The active tab is idle, so only the background job can
                # account for the window confirmation. Repeated requests must
                # leave both tabs open, and Enter defaults to Cancel.
                ipc.close_window(win["id"])
                ipc.close_window(win["id"])
                ipc.wait_for_frame()
                ipc.key_down_up(ENTER)
                run("printf yes > window-canceled.txt")
                wait_for(lambda: read("window-canceled.txt") == "yes", "window close did not cancel")
                assert tab_widget("tab/1") and read("hup.txt") is None

                run("exec sh -c 'trap \"echo hup > hup2.txt; exit 0\" HUP; echo ready > ready2.txt; "
                    "while :; do sleep 1; done'")
                wait_for(lambda: read("ready2.txt") == "ready\n", "the second shell did not start")
                chord(CTRL, SHIFT, KEY_W)
                ipc.wait_for_frame()
                assert read("hup2.txt") is None, "the close shortcut hung up the busy tab without confirmation"
                ipc.key_down_up(TAB)
                ipc.key_down_up(ENTER)
                wait_for(lambda: tab_widget("tab/2") is None, "confirmed tab did not close")
                assert read("hup2.txt") == "hup\n"
                assert read("hup.txt") is None, "closing one tab hung up another tab"

                ipc.close_window(win["id"])
                ipc.wait_for_frame()
                # Move focus from Cancel to Close window and activate it.
                ipc.key_down_up(RIGHT)
                ipc.key_down_up(SPACE)
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0
                assert read("hup.txt") == "hup\n", "the window confirmation did not hang up the shell"

                app = launch()
                ipc.wait_for("window_mapped", app_id="rediwm-terminal")
                win = windows()[0]
                ipc.focus_window(win["id"])
                run("printf ready > idle-shell.txt")
                wait_for(lambda: read("idle-shell.txt") == "ready", "the idle shell did not start")
                ipc.close_window(win["id"])
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0

                app = launch()
                ipc.wait_for("window_mapped", app_id="rediwm-terminal")
                win = windows()[0]
                ipc.focus_window(win["id"])
                run("printf '%s' \"$$\" > exec-pid.txt; exec sleep 60")

                def replacement_pid():
                    pid = read("exec-pid.txt")
                    if pid:
                        exe = Path(f"/proc/{pid}/exe")
                        try:
                            if Path(os.readlink(exe)).name == "sleep":
                                return exe
                        except FileNotFoundError:
                            pass

                exe = wait_for(replacement_pid, "sleep did not replace the original shell")
                ipc.close_window(win["id"])
                ipc.wait_for_frame()
                ipc.key_down_up(ESCAPE)
                assert exe.exists(), "closing sent SIGHUP to the exec replacement without confirmation"
                ipc.close_window(win["id"])
                ipc.wait_for_frame()
                ipc.key_down_up(TAB)
                ipc.key_down_up(ENTER)
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0
                assert not exe.exists(), "confirmed close did not end the exec replacement"

                check_tab_transfer(ipc, work, launch, windows, chord, run, app_env)
                check_primary_selection(ipc, tmp, work, launch, windows, title, app_env)
                check_reflow(ipc, work, launch, windows, title)
                check_image_placement(ipc, tmp, launch, windows, title)
                check_font_zoom(ipc, work, launch, windows, title, chord)
                check_tab_directories(ipc, work, launch, windows, title, chord, run)
                check_file_drop(ipc, tmp, work, launch, windows, title, chord, run, app_env)
                check_sync_output(ipc, work, launch, windows, title)
                check_prompt_jumps(ipc, work, launch, windows, title, chord)
                check_rediterm_shells(ipc, work, launch, windows, run)
                check_osc52(ipc, work, launch, windows, title, chord, run, app_env)
                for activation in ("shortcut", "mouse", "keyboard", "context"):
                    check_scrollback_search(ipc, tmp, work, launch, windows, title, chord, activation)
                # These two precede the virtual-keyboard check: IPC keys miss windows opened after it.
                check_kitty_keys(ipc, work, launch, windows, title, chord)
                check_link_hints(ipc, work, launch, windows, title, chord, app_env)
                check_key_encoding(ipc, tmp, work, launch, windows, title, chord)
                check_links_and_scrollbar(ipc, work, launch, windows, title, app_env)
                check_ime(ipc, tmp, work, launch, windows, app_env)
                print("RediTerm: new windows, desktop integration, tab tear-off and rejoining, optional Ctrl+V, tabs, current directory, progress, shell, title, clipboard, -e, colors, caret glide, resize reflow, image placement, selection, links, scrollbar, close, font zoom, prompt jumps, shell integration, scrollback search, key encoding, kitty keys, link hints and input methods passed")
        finally:
            for app in apps:
                if app.poll() is None:
                    stop_process(app)
            stop_process(compositor)
            log.close()
            for path in [tmp / "compositor.log", *tmp.glob("terminal-*.log")]:
                if path.exists():
                    errors = path.read_text()
                    assert "panic" not in errors and "error(gpa)" not in errors, errors[-6000:]


if __name__ == "__main__":
    os.umask(0o077)
    main()
