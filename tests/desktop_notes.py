#!/usr/bin/env python3
"""Desktop note editing, damage and persistence across headless sessions."""
from contextlib import closing, contextmanager
import json
import math
import os
from pathlib import Path
import stat
import tempfile

from PIL import Image, ImageChops

import dead_keys
from desktop_zoom import wait_for
from scrolling import Session
from ui_driver import UIDriver

PRIMARY = "HEADLESS-1"
SECONDARY = "HEADLESS-2"
LEFT, RIGHT = 272, 273
CTRL = 29


@contextmanager
def desktop(tmp, count, fixed=True):
    config = f"""[compositor]
xwayland = false
mini_map_enabled = false
desktop_icons_fixed = {str(fixed).lower()}
wallpaper = "{tmp}/wallpaper.png"
[desktop]
enabled = true
[animations]
enabled = false
[[outputs]]
name = "{PRIMARY}"
primary = true
scale = 1
[[outputs]]
name = "{SECONDARY}"
scale = 1.5
"""
    session = Session(tmp, config, outputs=count, scale="auto", binary=os.getenv("REDIWM_TEST_BINARY"),
                      env_extra={"REDIWM_DESKTOP_DIR": str(tmp / "Desktop"),
                                 "PULSE_SERVER": "unix:" + str(tmp / "no-audio")})
    try:
        ipc = session.ipc
        ipc.wait_for("catalog_published", timeout_ms=10000)
        wait_for(lambda: ipc.hit_test(100, 100, PRIMARY)["target_type"] == "desktop", "desktop input")
        yield ipc
    finally:
        session.stop()
    assert session.process.returncode == 0, "desktop did not shut down cleanly"


def frame(tmp, ipc, output):
    """The same logical area on either display, clear of the taskbar."""
    path = tmp / "frame.png"
    path.unlink(missing_ok=True)
    ipc.wait_for_frame(output=output)
    ipc.screenshot(path=str(path), output=output)
    scale = next(item["scale"] for item in ipc.get_outputs() if item["name"] == output)
    with Image.open(path) as image:
        return image.convert("RGB").crop(tuple(round(v * scale) for v in (65, 65, 720, 430)))


def changed(before, after):
    # Fractional GLES2 pixels may round differently by a level.
    return ImageChops.difference(before, after).point(lambda value: value if value > 1 else 0).getbbox()


def notes(path):
    if not path.exists():
        return None
    document = json.loads(path.read_text())
    assert document["version"] == 1
    return document["notes"]


def saved(path, **expected):
    def matches():
        current = notes(path)
        if current and len(current) == 1 and all(current[0][key] == value for key, value in expected.items()):
            return current[0]
    return wait_for(matches, f"expected one saved note with {expected}")


def note_key(note_id, part=None):
    root = f"note_{note_id}"
    return f"{root}/{part}" if part else root


def note_box(ipc, note_id, part=None):
    identity = note_key(note_id, part)
    ui = UIDriver(ipc)
    wait_for(lambda: any(w.get("semantic_id") == identity for w in ui.widgets("desktop_notes")),
             f"{identity} published")
    return ui.panel_target("desktop_notes", identity)["global_box"]


def click_note(ipc, note_id, part, button=LEFT):
    note_box(ipc, note_id, part)
    UIDriver(ipc).panel_click("desktop_notes", note_key(note_id, part), button=button)


def output_box(ipc, output):
    return next(candidate for candidate in ipc.get_outputs() if candidate["name"] == output)


def title_point(ipc, note_id, output):
    box = note_box(ipc, note_id, "title")
    screen = output_box(ipc, output)
    return (math.floor(box["x"] + box["width"] / 2 + .5) - screen["x"],
            math.floor(box["y"] + box["height"] / 2 + .5) - screen["y"])


def resize_corner(ipc, note_id, output):
    # This is an actual resize-edge test; take the corner from the current
    # note bounds and use the mouse path, not a direct resize command.
    box = note_box(ipc, note_id)
    screen = output_box(ipc, output)
    return box["x"] + box["width"] - screen["x"] - 2, box["y"] + box["height"] - screen["y"] - 2


def new_note(ipc, output, x, y):
    ipc.click_at(x, y, RIGHT, output)
    ipc.key_press("Down")
    ipc.key_press("Down")
    ipc.key_press("Return")


def edit_and_move(tmp, path):
    with desktop(tmp, 2) as ipc:
        clean = frame(tmp, ipc, PRIMARY)
        new_note(ipc, PRIMARY, 101, 103)
        ipc.type_text("First")
        ipc.key_press("Return")
        # IPC's synthetic US keyboard cannot directly type Unicode.
        with closing(dead_keys.Keyboard(tmp, "latam")) as keyboard:
            keyboard.press(dead_keys.ACUTE)
            keyboard.press(dead_keys.A)
        body = "First\ná"
        original = saved(path, body=body, output=PRIMARY, x=101, y=103, w=360, h=180, opacity=80)
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
        assert not ipc.get_windows()
        assert changed(clean, frame(tmp, ipc, PRIMARY)), "note did not appear"

        ipc.key(CTRL, True)
        ipc.key_press("a")
        ipc.key_press("x")
        saved(path, body="")
        ipc.key_press("v")
        ipc.key(CTRL, False)
        saved(path, body=body)
        for _ in range(2):
            click_note(ipc, original["id"], "title")
        ipc.type_text("Today")
        ipc.key_press("Return")
        ipc.key_press("Escape")
        saved(path, title="Today", body=body)

        # Cancel a live move before changing the color and opacity.
        before = frame(tmp, ipc, PRIMARY)
        x, y = title_point(ipc, original["id"], PRIMARY)
        ipc.move_cursor(x, y, PRIMARY)
        ipc.pointer_button(LEFT, True)
        ipc.move_cursor(x + 170, y + 73, PRIMARY)
        assert changed(before, frame(tmp, ipc, PRIMARY)), "drag did not move note"
        ipc.key_press("Escape")
        ipc.pointer_button(LEFT, False)
        assert not changed(before, frame(tmp, ipc, PRIMARY)), "cancel left stale pixels"
        click_note(ipc, original["id"], "accent")  # Keep keyboard submenu coverage.
        ipc.key_press("Right")
        ipc.key_press("Down")
        ipc.key_press("Return")
        click_note(ipc, original["id"], "body", RIGHT)
        ipc.key_press("Down")
        ipc.key_press("Return")
        ipc.key_press("Return")
        saved(path, accent="red", opacity=40)
        assert changed(before, frame(tmp, ipc, PRIMARY)), "style changes invisible"

        x, y = title_point(ipc, original["id"], PRIMARY)
        ipc.move_cursor(x, y, PRIMARY)
        ipc.pointer_button(LEFT, True)
        # Preserve the pointer's offset in the dragged title.
        ipc.move_cursor(x - original["x"] + 200, y - original["y"] + 150, SECONDARY)
        ipc.pointer_button(LEFT, False)
        saved(path, output=SECONDARY, x=200, y=150)
        assert not changed(clean, frame(tmp, ipc, PRIMARY)), "moving left a ghost behind"
        x, y = resize_corner(ipc, original["id"], SECONDARY)
        ipc.drag(x, y, x + 50, y + 40, output=SECONDARY)
        saved(path, w=410, h=220)
        click_note(ipc, original["id"], "pin")
        saved(path, pinned=True)
        x, y = title_point(ipc, original["id"], SECONDARY)
        ipc.drag(x, y, x + 120, y + 32, output=SECONDARY)
        x, y = resize_corner(ipc, original["id"], SECONDARY)
        ipc.drag(x, y, x + 72, y + 42, output=SECONDARY)
        click_note(ipc, original["id"], "body")
        ipc.key_press("End")
        ipc.type_text("!")
        # Clean shutdown immediately, before the typing debounce expires.
    return saved(path, id=original["id"], title="Today", body=body + "!", output=SECONDARY,
                 x=200, y=150, w=410, h=220, pinned=True, accent="red", opacity=40)


def run(tmp):
    (tmp / "Desktop").mkdir()
    Image.new("RGB", (8, 8), (96, 40, 72)).save(tmp / "wallpaper.png")
    dead_keys.compile_client(tmp)
    path = tmp / "XDG_DATA_HOME/rediwm/sticky-notes.json"
    record = edit_and_move(tmp, path)
    assert not list((tmp / "Desktop").iterdir()), "text paste created desktop files"

    # A missing output temporarily brings the card home. Editing the note on
    # that display must preserve its preferred output and position.
    with desktop(tmp, 1, fixed=False) as ipc:
        click_note(ipc, record["id"], "body")
        ipc.key_press("End")
        ipc.type_text("?")
        record["body"] += "?"
        saved(path, **record)

    with desktop(tmp, 2) as ipc:
        assert not ipc.get_windows()
        ipc.move_cursor(80, 80, PRIMARY)
        primary = frame(tmp, ipc, PRIMARY)
        before = frame(tmp, ipc, SECONDARY)
        click_note(ipc, record["id"], "close")
        ipc.move_cursor(80, 80, PRIMARY)
        assert changed(primary, frame(tmp, ipc, PRIMARY)) or changed(before, frame(tmp, ipc, SECONDARY)), \
            "closing a nonempty note skipped confirmation"
        ipc.key_press("Escape")
        assert not changed(primary, frame(tmp, ipc, PRIMARY)), "cancel left the dialog visible"
        assert not changed(before, frame(tmp, ipc, SECONDARY)), "cancel changed note"
        click_note(ipc, record["id"], "body", RIGHT)
        ipc.key_press("Up")  # Delete Note
        ipc.key_press("Return")
        ipc.key_press("Tab")  # Cancel is initially focused.
        ipc.key_press("Return")
        wait_for(lambda: notes(path) == [], "confirmed delete did not persist")
        clean = frame(tmp, ipc, SECONDARY)
        assert changed(before, clean), "deleted note still visible"

    with desktop(tmp, 2) as ipc:
        assert not changed(clean, frame(tmp, ipc, SECONDARY)), "deleted note returned after restart"
        # Force both the menu and the card to fit the bottom-right corner.
        # Placement follows the original click, even when the menu shifts up.
        output = next(item for item in ipc.get_outputs() if item["name"] == SECONDARY)
        right = output["logical_width"]
        bottom = output["logical_height"] - output["bottom_exclusion"]
        ipc.click_at(right - 26, bottom - 66, RIGHT, SECONDARY)
        ipc.wait_for_frame(output=SECONDARY)
        UIDriver(ipc).panel_click("desktop_menu", "new_note")
        empty = saved(path, output=SECONDARY, x=right - 360, y=bottom - 180, title="", body="")
        click_note(ipc, empty["id"], "close")
        wait_for(lambda: notes(path) == [], "empty note required confirmation")
    assert notes(path) == []

    with desktop(tmp, 1) as ipc:
        new_note(ipc, PRIMARY, 101, 103)
        ipc.type_text("Before")
        saved(path, body="Before")
        header = (90, 43, 300, 68)
        original = frame(tmp, ipc, PRIMARY).crop(header)
        # A directory at the file path makes atomic replacement fail even as root.
        backup = path.with_suffix(".backup")
        path.rename(backup)
        path.mkdir()
        ipc.type_text(" recovery")
        wait_for(lambda: changed(original, frame(tmp, ipc, PRIMARY).crop(header)), "missing unsaved warning")
        assert notes(backup)[0]["body"] == "Before"
        path.rmdir()
        backup.rename(path)
        saved(path, body="Before recovery")
        wait_for(lambda: not changed(original, frame(tmp, ipc, PRIMARY).crop(header)), "stale unsaved warning")

    damaged = b'{"version":1,"notes":['
    path.write_bytes(damaged)
    with desktop(tmp, 1) as ipc:
        new_note(ipc, PRIMARY, 105, 106)
        ipc.type_text("Blocked")
    assert path.read_bytes() == damaged, "startup replaced an unreadable file"


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="rediwm-sticky-notes-") as directory:
        run(Path(directory))
    print("PASS: desktop sticky notes, text clipboard, two scales, monitor loss and restart")
