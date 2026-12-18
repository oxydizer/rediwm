"""RediTerm windows, saved paste shortcut and live PTY moves between titlebar strips."""
import base64
from pathlib import Path
import shutil
import subprocess
import sys

from ipc_client import stop_process
from screenshot_tool import screenshot_shortcut
from terminal_menu import click_titlebar_option, open_titlebar_menu
from xwayland_support import wait_for


def check_new_windows(ipc, work, windows, chord, run, original):
    # Both New Window actions start an independent shell in the active tab's directory.
    directory = work / "new-window"
    directory.mkdir()
    run("cd new-window; window_value=original; touch ready")
    wait_for(lambda: (directory / "ready").exists(), "the shell did not change directories")
    for method in ("menu", "shortcut"):
        if method == "menu":
            ui = open_titlebar_menu(ipc, original)
            ui.client_click(original, {"menu": "new_window"})
        else:
            chord(29, 49)  # Ctrl+N.
        new = wait_for(lambda: next((w["id"] for w in windows() if w["id"] != original), None),
                       f"New Window via {method} did not open")
        assert len(windows()) == 2
        ipc.focus_window(new)
        ipc.wait_for("window_focused", window_id=new)
        result = f"new-window-{method}"
        run(f"pwd > ../{result}; printf %s ${{window_value-unset}} >> ../{result}; exit")
        ipc.wait_for("window_closed", window_id=new)
        assert (work / result).read_text() == f"{directory}\nunset"
        ipc.focus_window(original)
        ipc.wait_for("window_focused", window_id=original)
    run("cd ..")


def check_screenshot_paste(ipc, work, launch, windows, chord, env):
    """Image-aware programs need the key to read the PNG themselves."""
    if not shutil.which("wl-paste"):
        return
    probe = r"""
import os, subprocess, tty
from pathlib import Path
tty.setraw(0)
os.write(1, b"\x1b[?2004h\x1b]2;image paste ready\x07")
key = os.read(0, 1)
assert key == b"\x16", key
png = subprocess.check_output(["wl-paste", "--no-newline", "--type", "image/png"], timeout=5)
Path("pasted.png").write_bytes(png)
os.write(1, b"\x1b[>3u\x1b]2;kitty paste ready\x07")
with Path("image-keys.bin").open("wb", buffering=0) as keys:
    while data := os.read(0, 256):
        keys.write(data)
"""
    app = launch("-e", sys.executable, "-c", probe)
    try:
        wid = wait_for(lambda: next((w["id"] for w in windows() if w["title"] == "image paste ready"), None),
                       "image paste probe did not start")
        ipc.focus_window(wid)
        ipc.wait_for("window_geometry_settled", window_id=wid)
        screenshot_shortcut(ipc)
        ipc.wait_for_frame()
        ipc.drag(101, 201, 501, 401)
        wait_for(lambda: b"image/png" in subprocess.run(["wl-paste", "--list-types"], env=env,
                                                       capture_output=True, timeout=3).stdout,
                 "screenshot did not reach the clipboard")
        chord(29, 47)
        wait_for(lambda: any(w["title"] == "kitty paste ready" for w in windows()),
                 "the program did not receive Ctrl+V and read the screenshot")
        saved = next((Path(env["HOME"]) / "Pictures" / "Screenshots").glob("*.png"))
        assert (work / "pasted.png").read_bytes() == saved.read_bytes()
        chord(29, 42, 47)  # Explicit text paste stays in RediTerm.
        chord(29, 47)
        keys = work / "image-keys.bin"
        wait_for(lambda: keys.exists() and keys.read_bytes() == b"\x1b[118;5u\x1b[118;5:3u",
                 "missing or extra kitty Ctrl+V events")
    finally:
        stop_process(app)
    ipc.wait_for("window_closed", window_id=wid)


def check_tab_transfer(ipc, work, launch, windows, chord, run, env):
    def box(wid, name):
        widgets = ipc.get_widget_tree(f"window/{wid}")["widgets"]
        return next((widget["global_box"] for widget in widgets if widget["name"] == name), None)

    def wait_title(wid, title):
        wait_for(lambda: any(w["id"] == wid and w["title"] == title for w in windows()), f"missing title {title}")

    def tab_point(wid, name):
        b = wait_for(lambda: box(wid, name), f"missing {name} in {wid}")
        return b["x"] + min(18, b["width"] // 2), b["y"] + b["height"] // 2

    def toggle_paste(wid, pointer=False):
        if pointer:
            click_titlebar_option(ipc, wid, "ctrl_v_paste")
            return
        open_titlebar_menu(ipc, wid)
        for _ in range(4):
            ipc.key_down_up(108)  # Down to Options.
        ipc.key_down_up(106)  # Right opens the submenu.
        ipc.key_down_up(108)
        ipc.key_down_up(108)  # Down to Paste with Ctrl+V.
        ipc.key_down_up(28)

    def expect_file(name, expected):
        path = work / name
        wait_for(lambda: path.exists() and path.read_text() == expected, f"unexpected {name}")

    def check_paste(name):
        text = f"printf pasted > {name}"
        encoded = base64.b64encode(text.encode()).decode()
        run(f"printf '\\033]52;c;{encoded}\\007'; printf ready > {name}.ready")
        expect_file(f"{name}.ready", "ready")
        ipc.wait_for_frame()
        chord(29, 47)  # Ctrl+V.
        ipc.key_down_up(28)
        expect_file(name, "pasted")

    app = launch("--osc52-copy")
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    original = windows()[0]["id"]
    ipc.focus_window(original)
    ipc.action("move_window_to", {"id": original, "x": 36, "y": 40})
    output = ipc.get_outputs()[0]
    ipc.action("set_window_size", {"id": original, "width": 520, "height": 180})
    ipc.wait_for("window_geometry_settled", window_id=original)
    toggle_paste(original)
    preference = Path(env["XDG_STATE_HOME"]) / "rediwm/terminal-ctrl-v-paste"
    wait_for(lambda: preference.exists() and preference.read_text().strip() == "true", "Ctrl+V was not enabled")

    run("tab_value=original; printf '\\033]2;original tab\\007'")
    wait_title(original, "original tab")
    chord(29, 42, 20)  # Ctrl+Shift+T.
    (work / "tab-transfer-cwd").mkdir()
    run("cd tab-transfer-cwd; tab_value=moved; printf '%s' \"$$\" > ../tab-pid; printf '\\033]2;live tab\\007'")
    wait_title(original, "live tab")
    pid = (work / "tab-pid").read_text()
    start = tab_point(original, "tab/2")
    ipc.drag(*start, output["logical_width"] - 80, output["logical_height"] - 100)
    detached = wait_for(lambda: next((w["id"] for w in windows() if w["id"] != original and w["title"] == "live tab"), None),
                        "the live tab did not tear off")
    assert len(windows()) == 2
    wait_title(original, "original tab")
    wait_for(lambda: box(original, "tab/2") is None, "the torn-off tab stayed in the original strip")
    ipc.focus_window(detached)
    ipc.wait_for("window_focused", window_id=detached)
    run("printf '%s %s %s' \"$$\" \"$tab_value\" \"$PWD\" > ../detached-tab")
    expect_file("detached-tab", f"{pid} moved {work / 'tab-transfer-cwd'}")
    # An OSC 52 write and paste must use the new owner, not the original App.
    run("cd ..")
    check_paste("detached-paste")

    # Give the strips different heights so the pointer is outside the source
    # strip when it reaches the target tab. Its only tab moves the entire\n    # window into the compositor group, without transferring the PTY.
    ipc.action("move_window_to", {"id": detached, "x": 70, "y": output["logical_height"] // 2})
    ipc.wait_for("window_geometry_settled", window_id=detached)
    ipc.action("reset_camera")
    ipc.wait_for_frame()
    source = tab_point(detached, "tab/1")
    target = tab_point(original, "tab/1")
    # Establish the strip drag before leaving it vertically. A single
    # diagonal jump can cross the source strip before the grab engages.
    ipc.move_cursor(*source)
    ipc.wait_for_frame()
    ipc.pointer_button(272, True)
    try:
        ipc.move_cursor(source[0] + 14, source[1])
        ipc.wait_for_frame()
        ipc.move_cursor(*target)
        ipc.wait_for_frame()
    finally:
        ipc.pointer_button(272, False)
    def joined():
        by_id = {w["id"]: w for w in windows()}
        back = by_id.get(original, {})
        front = by_id.get(detached, {})
        return (len(by_id) == 2 and front.get("tab_group_front") == detached
                and front.get("title") == "live tab" and not front.get("is_minimized")
                and back.get("tab_group_front") == detached and back.get("is_minimized"))

    try:
        wait_for(joined, "the detached Terminal did not join the original titlebar group")
    except (AssertionError, TimeoutError) as error:
        raise AssertionError(("terminal tab did not rejoin", source, target,
                              ipc.hit_test(*target), windows())) from error
    ipc.wait_for("window_focused", window_id=detached)
    (work / "detached-paste").unlink()
    chord(29, 47)
    ipc.key_down_up(28)
    expect_file("detached-paste", "pasted")
    run("printf '%s %s' \"$$\" \"$tab_value\" > rejoined-tab; exit")
    expect_file("rejoined-tab", f"{pid} moved")
    ipc.wait_for("window_closed", window_id=detached)
    wait_title(original, "original tab")
    ipc.wait_for("window_focused", window_id=original)
    run("printf '%s' \"$tab_value\" > remaining-tab; exit")
    expect_file("remaining-tab", "original")
    assert app.wait(timeout=5) == 0

    check_screenshot_paste(ipc, work, launch, windows, chord, env)

    app = launch("--osc52-copy")
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)
    ipc.wait_for("window_geometry_settled", window_id=wid)
    check_paste("reopened-paste")
    toggle_paste(wid, pointer=True)
    wait_for(lambda: preference.read_text().strip() == "false", "Ctrl+V was not disabled")
    run("exit")
    assert app.wait(timeout=5) == 0
