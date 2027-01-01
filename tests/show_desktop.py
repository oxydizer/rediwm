#!/usr/bin/env python3
"""Show Desktop: the peek from the taskbar's lip, the click, the key and IPC.

A peek only draws the windows away: the clients hear nothing of it. The toggle
hides what is in view and later shows that again, in the same places, and
nothing that was minimized before or has closed since. Runs on both desktops,
with floating and tiled windows, at 100% and 125%.
"""

import os
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from PIL import Image

sys.path[:0] = [str(Path(__file__).resolve().parent), str(Path(__file__).resolve().parent / "native_scene")]
from desktop_zoom import build_client, wait_for  # noqa: E402
from scrolling import Session  # noqa: E402

CLINT = os.environ.get("REDIWM_TEST_BACKEND") == "clint"
WALLPAPER = (90, 20, 120)
COLORS = {"A": (30, 200, 60), "B": (40, 90, 230), "C": (230, 160, 30), "E": (20, 210, 210)}
SUPER, SHIFT, D = 125, 42, 32


def run(mode, scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-show-desktop-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        Image.new("RGB", (8, 8), WALLPAPER).save(tmp / "wallpaper.png")
        config = ("[ipc]\nautomation = true\n" if CLINT else "") + (
            f'[compositor]\nxwayland = false\ndesktop_mode = "{mode}"\ninactive_dim = false\nwallpaper = "{tmp / "wallpaper.png"}"\n'
            "[desktop]\nenabled = false\n[animations]\nenabled = false\n"
            f'[[outputs]]\nname = "{"NATIVE" if CLINT else "HEADLESS"}-1"\nscale = {scale}\n')
        session = Session(tmp, config, scale="1" if CLINT else str(scale))
        ipc = session.ipc
        ids, logs = {}, {}
        try:
            def open_window(name):
                before = {w["id"] for w in ipc.get_windows()}
                logs[name] = tmp / f"{name}.log"
                with open(logs[name], "wb") as log:
                    session.clients[name] = subprocess.Popen(
                        [str(tmp / "client"), "--app-id", f"show.{name}", "--title", name],
                        env={**session.env, "REDIWM_TEST_NO_CHILD": "1", "WAYLAND_DEBUG": "client",
                             "REDIWM_TEST_FILL": "ff%02x%02x%02x" % COLORS[name]},
                        stdout=subprocess.DEVNULL, stderr=log)
                ids[name] = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["id"] not in before), None),
                                     f"{name} did not open")
                session.settled(ids[name])

            def windows():
                return {w["id"]: w for w in ipc.get_windows()}

            def places():
                """What must be the same afterwards."""
                kept = ("x", "y", "width", "height", "is_minimized", "is_maximized", "workspace_id", "placement")
                return {i: tuple(w.get(key) for key in kept) for i, w in windows().items()}

            def focused():
                window = ipc.get_focused_window()
                return next((name for name, i in ids.items() if window and window["id"] == i), None)

            def in_sight():
                """Which windows have pixels on the display."""
                path = tmp / "shot.png"
                path.unlink(missing_ok=True)
                try:
                    ipc.screenshot(path=str(path))
                except RuntimeError as error:
                    if "CaptureUnavailable" in str(error):
                        return None
                    raise
                wait_for(path.exists, "no screenshot")
                with Image.open(path) as image:
                    found = {color for count, color in image.convert("RGB").getcolors(1 << 24) if count > 2000}
                return {name for name, color in COLORS.items() if any(max(abs(a - b) for a, b in zip(color, c)) <= 3 for c in found)}

            def expect(names, what):
                last = []

                def matches():
                    last[:] = [in_sight()]
                    return last[0] == set(names)
                try:
                    wait_for(matches, what)
                except AssertionError as error:
                    raise AssertionError(f"{mode} at {scale}: {what}: in sight {last[0]}, not {set(names)}") from error

            def traffic():
                """What the clients were told that a peek must not tell them."""
                kinds = (".configure(", ".leave(", ".enter(")
                return {name: sum(line.count(kind) for line in log.read_text(errors="replace").splitlines() if "->" not in line
                                  for kind in kinds) for name, log in logs.items()}

            def lip():
                bar = ipc.get_shell_state(ipc.get_outputs()[0]["name"])["taskbars"][0]["box"]
                return {"x": bar["x"] + bar["width"] - 20, "y": bar["y"], "width": 20, "height": bar["height"]}

            def on_lip():
                box = lip()
                ipc.move_cursor(round(box["x"] + box["width"] / 2), round(box["y"] + box["height"] / 2))

            def off_lip():
                box = lip()
                ipc.move_cursor(round(box["x"] - 30), round(box["y"] + box["height"] / 2))

            def center(name):
                box = windows()[ids[name]]
                return round(box["x"] + box["width"] / 2), round(box["y"] + box["height"] / 2)

            def key(code, pressed):
                # A test's own key over IPC is taken back when the desktop
                # changes under it, as it does here.
                if CLINT:
                    session.process.input_events.sendall(struct.pack("=iii", ord("k"), code, pressed))
                else:
                    ipc.key(code, pressed)

            open_window("C")
            ipc.minimize(ids["C"])
            wait_for(lambda: windows()[ids["C"]]["is_minimized"], "C is not minimized")
            open_window("A")
            open_window("B")
            if mode == "classic":
                ipc.action("move_window_to", {"id": ids["A"], "x": 60, "y": 60})
                ipc.action("move_window_to", {"id": ids["B"], "x": 500, "y": 200})
                session.settled(ids["A"])
                session.settled(ids["B"])
            ipc.focus_window(ids["A"])
            wait_for(lambda: focused() == "A", "A has no focus")
            off_lip()
            expect("AB", "the windows at first")
            before = places()

            # The lip is at the very end of the bar, and the screen's last
            # pixel belongs to it.
            output = ipc.get_outputs()[0]
            box = lip()
            assert box["x"] + box["width"] == output["logical_width"], (box, output)
            hit = ipc.hit_test(round(box["x"] + box["width"] - 1), round(box["y"] + box["height"] - 1))
            assert hit.get("widget") == "show_desktop", hit

            # A pointer that only passes shows nothing.
            quiet = traffic()
            on_lip()
            time.sleep(0.15)
            expect("AB", "the windows went at once")
            off_lip()
            time.sleep(0.5)
            expect("AB", "a passing pointer started a peek")

            on_lip()
            expect("", "the peek")
            assert focused() == "A" and places() == before, (mode, scale, focused(), places(), before)
            off_lip()
            expect("AB", "the windows after the peek")
            assert traffic() == quiet, (mode, scale, "the peek told the clients something", quiet, traffic())

            # A key ends it, and it does not come back under a resting pointer.
            on_lip()
            expect("", "the second peek")
            key(SHIFT, True)
            key(SHIFT, False)
            expect("AB", "the windows after a key")
            time.sleep(0.6)
            expect("AB", "the peek came back by itself")
            off_lip()

            # So does a menu, and one that is open lets none start.
            on_lip()
            expect("", "the third peek")
            ipc.open_start_menu()
            ipc.wait_for_panel_settled("start_menu")
            expect("AB", "the windows behind the menu")
            key(1, True)
            key(1, False)
            ipc.wait_for("menu_closed", timeout_ms=5000)
            off_lip()

            # The click.
            def click_lip():
                box = lip()
                ipc.click_at(round(box["x"] + box["width"] - 1), round(box["y"] + box["height"] / 2))

            click_lip()
            expect("", "the desktop after a click")
            assert places() == before and focused() is None, (mode, scale, focused(), places(), before)
            x, y = center("A")
            hit = ipc.hit_test(x, y)
            assert hit.get("window_id") not in ids.values(), (mode, scale, "a hidden window takes clicks", hit)
            ipc.click_at(x, y)
            time.sleep(0.2)
            assert focused() is None, (mode, scale, "clicked through to", focused())
            click_lip()
            expect("AB", "the windows after the second click")
            assert places() == before, (mode, scale, places(), before)
            wait_for(lambda: focused() == "A", "the focus did not come back")
            off_lip()

            # IPC, a window that opens and one that closes in between.
            ipc.action("show_desktop")
            expect("", "the desktop over IPC")
            open_window("E")
            expect("E", "a new window on the desktop")
            session.clients["A"].terminate()
            wait_for(lambda: ids["A"] not in windows(), "A did not close")
            expect("E", "a closed window brought others back")
            ipc.action("show_desktop")
            expect("", "the new window hidden too")
            ipc.action("show_desktop")
            expect("BE", "the windows without the closed one")
            assert windows()[ids["C"]]["is_minimized"], "a minimized window came back"

            # Using one hidden window shows that one.
            ipc.action("show_desktop")
            expect("", "the desktop again")
            ipc.focus_window(ids["B"])
            expect("B", "the window that was asked for")
            wait_for(lambda: focused() == "B", "it has no focus")

            # The key: first the rest goes, then all come back.
            def super_d():
                for code, pressed in ((SUPER, True), (D, True), (D, False), (SUPER, False)):
                    key(code, pressed)
            super_d()
            expect("", "the desktop with Super+D")
            if mode != "classic":
                # Another workspace knows nothing of it.
                ipc.action("switch_workspace", {"workspace": 2})
                ipc.action("switch_workspace", {"workspace": 1})
                expect("", "the desktop after a look at another workspace")
            super_d()
            expect("BE", "the windows with Super+D")
            wait_for(lambda: focused() == "B", "the focus did not come back with Super+D")
            assert windows()[ids["C"]]["is_minimized"]
        finally:
            session.stop()
    print(f"ok {mode} at {scale}")


if __name__ == "__main__":
    for mode in ("classic", "tiling"):
        for scale in (1, 1.25):
            run(mode, scale)
    print("ok show desktop")
