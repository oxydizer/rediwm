"""Shared real-client cursor transition checks (Files and Images)."""
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile
import time

from PIL import Image
from desktop_zoom import ROOT, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


def assert_enter_serials(log):
    serial = None
    count = 0
    for line in log.read_text().splitlines():
        enter = re.search(r"wl_pointer#\d+\.enter\((\d+),", line)
        if enter:
            serial = int(enter[1])
        cursor = re.search(r"(?:wl_pointer#\d+\.set_cursor|wp_cursor_shape_device_v1#\d+\.set_shape)\((\d+),", line)
        if cursor:
            assert int(cursor[1]) == serial, ("cursor used a button/stale serial", line, serial)
            count += 1
    return count


def exercise_csd(ipc, win, log):
    def move(x, y):
        box = ipc.get_window_debug(win["id"])["client_box"]
        ipc.move_cursor(box["x"] + x, box["y"] + y)
        time.sleep(.12)

    # Click changes the button serial without generating another pointer enter.
    move(150, 180)
    for pressed in (True, False):
        ipc.action('pointer_button', {"button": 272, "pressed": pressed})
    before = assert_enter_serials(log)
    move(2, 140)
    move(150, 180)
    assert assert_enter_serials(log) >= before + 2, "edge/content cursor was not restored"
    # A compositor resize grab clears pointer focus; release must restore it.
    move(2, 140)
    for pressed in (True, False):
        ipc.action('pointer_button', {"button": 272, "pressed": pressed})
    move(150, 180)
    assert_enter_serials(log)
    assert "wp_cursor_shape_device_v1" in log.read_text(), "client bypassed compositor cursor theme"


def exercise_files_text(ipc, win, log):
    box = ipc.get_window_debug(win["id"])["client_box"]
    def shape(expected):
        time.sleep(.15)
        shapes = re.findall(r"wp_cursor_shape_device_v1#\d+\.set_shape\(\d+, (\d+)\)", log.read_text())
        assert shapes and int(shapes[-1]) == expected, (expected, shapes[-5:])
        assert_enter_serials(log)

    ipc.move_cursor(box["x"] + 200, box["y"] + 32 + 20)
    shape(4)  # Clickable breadcrumbs until Ctrl+L starts editing.
    ipc.key(29, True)
    ipc.key_down_up(38)
    ipc.key(29, False)
    shape(9)
    # Leave address editing without moving the pointer, then open a dialog.
    for pressed in (True, False):
        ipc.action('key', {"keycode": 1, "pressed": pressed})
    shape(4)
    # Opening/closing a dialog updates the stationary pointer too.
    for key, pressed in ((29, True), (42, True), (49, True), (49, False), (42, False), (29, False)):
        ipc.action('key', {"keycode": key, "pressed": pressed})
    shape(1)
    # The new-folder field uses the same text cursor.
    ipc.move_cursor(box["x"] + box["width"] // 2,
                    box["y"] + 32 + (box["height"] - 32 - 130) // 2 + 52)
    shape(9)
    for pressed in (True, False):
        ipc.action('key', {"keycode": 1, "pressed": pressed})
    shape(1)


def run():
    from cursor_shape import build_theme

    with tempfile.TemporaryDirectory(prefix="rediwm-client-cursor-") as directory:
        tmp = Path(directory)
        build_theme(tmp)
        shutil.copytree(tmp / "icons/default", tmp / "icons/selected")
        for path in (tmp / "icons/selected/cursors").iterdir():
            path.write_bytes(path.read_bytes()[:-4096] + struct.pack("<I", 0xff00ff00) * 1024)
        config = '[compositor]\nxwayland = false\n[input]\ncursor_theme = "default"\n'
        compositor, comp_log = spawn_compositor(
            tmp, config_content=config,
            env_extra={"XCURSOR_PATH": str(tmp / "icons"), "XCURSOR_THEME": "default"})
        client = None
        try:
            with IPCClient(tmp) as ipc:
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                log = tmp / "files.log"
                with log.open("w") as output:
                    client = subprocess.Popen(
                        [str(ROOT / "zig-out/bin/rediwm-files"), str(tmp)],
                        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                                 WAYLAND_DEBUG="client", REDIWM_FILES_FORCE_CSD="1",
                                 REDIWM_FILES_DEVICES="0"),
                        stdout=output, stderr=output)
                win = wait_for(lambda: next(iter(ipc.get_windows()), None), "Files did not map")
                ipc.focus_window(win["id"])
                ipc.wait_for("window_geometry_settled", window_id=win["id"])
                exercise_csd(ipc, win, log)
                exercise_files_text(ipc, win, log)
                box = ipc.get_window_debug(win["id"])["client_box"]

                def pixels(x, y, colour):
                    ipc.move_cursor(x, y)
                    time.sleep(.12)
                    shot = tmp / "cursor.png"
                    subprocess.run(["grim", "-c", str(shot)], check=True,
                                   env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display))
                    with Image.open(shot) as image:
                        assert image.convert("RGB").getpixel((int(x) + 8, int(y) + 8)) == colour

                # The system arrow must come from Xcursor, including over Files.
                pixels(20, 20, (255, 255, 255))
                pixels(box["x"] + 150, box["y"] + 180, (255, 255, 255))
                (tmp / "rediwm-config.toml").write_text(config.replace('"default"', '"selected"'))
                ipc.reload_config()
                # Already-open clients follow a live theme change.
                pixels(box["x"] + 150, box["y"] + 180, (0, 255, 0))
                pixels(20, 20, (0, 255, 0))
        finally:
            if client is not None:
                stop_process(client)
            stop_process(compositor)
            comp_log.close()
    print("PASS: themed shell/Files cursor pixels, live reload and CSD serials")


def fallback():
    from theme_packs import cursor_bytes

    with tempfile.TemporaryDirectory(prefix="rediwm-fallback-cursor-") as directory:
        tmp = Path(directory)
        hook = tmp / "without-shape.so"
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                        ROOT / "tests/client_cursor_fallback.c", "-lwayland-server", "-ldl",
                        "-o", hook], check=True)
        child = tmp / "icons/child"
        parent = tmp / "icons/parent"
        for theme in (child, parent):
            (theme / "cursors").mkdir(parents=True)
        (child / "index.theme").write_text("[Icon Theme]\nInherits = missing, parent\n")
        (parent / "index.theme").write_text("[Icon Theme]\nInherits=child\n")
        (child / "cursors/default").write_bytes(b"Xcur")  # Skip corrupt overrides.

        def frame(size, xhot, yhot, argb):
            return size, 12, 12, xhot, yhot, struct.pack("<I", argb) * 144

        # The nearest size has two frames, interleaved with a smaller size.
        (parent / "cursors/spinner").write_bytes(cursor_bytes([
            frame(40, 1, 2, 0xff00ff00), frame(16, 0, 0, 0xff000000),
            frame(40, 3, 4, 0xffff0000)]))
        (parent / "cursors/left_ptr").symlink_to("spinner")
        (parent / "cursors/left_side").write_bytes(cursor_bytes([frame(40, 6, 3, 0xff00ffff)]))
        config = '[compositor]\nxwayland = false\n[animations]\nenabled = false\n'
        compositor, comp_log = spawn_compositor(tmp, config_content=config,
                                                env_extra={"LD_PRELOAD": str(hook)})
        client = None
        try:
            with IPCClient(tmp) as ipc:
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, HOME=str(tmp), WAYLAND_DISPLAY=display,
                           XDG_RUNTIME_DIR=str(tmp), XDG_DATA_HOME=str(tmp / "data"),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_CACHE_HOME=str(tmp / "cache"),
                           XCURSOR_THEME="child", XCURSOR_SIZE="37", XCURSOR_PATH="~/icons",
                           WAYLAND_DEBUG="client", REDIWM_FILES_FORCE_CSD="1", REDIWM_FILES_DEVICES="0")
                log = tmp / "files.log"
                with log.open("w") as output:
                    client = subprocess.Popen([ROOT / "zig-out/bin/rediwm-files", tmp], env=env,
                                              stdout=output, stderr=output)
                win = wait_for(lambda: next(iter(ipc.get_windows()), None), "Files did not map")
                ipc.focus_window(win["id"])
                ipc.wait_for("window_geometry_settled", window_id=win["id"])
                box = ipc.get_window_debug(win["id"])["client_box"]

                def hotspots():
                    return re.findall(r"wl_pointer#\d+\.set_cursor\(\d+, wl_surface#\d+, (\d+), (\d+)\)",
                                      log.read_text())

                ipc.move_cursor(box["x"] + 150, box["y"] + 180)
                wait_for(lambda: hotspots().count(("3", "4")) >= 2, "animated cursor did not advance")
                assert ("1", "2") in hotspots() and ("0", "0") not in hotspots(), hotspots()
                assert ipc.get_input_state()["cursor_source"] == "surface"
                # A static resize cursor replaces the animation. Check its pixels
                # on either side of the hotspot and that it has no more ticks.
                x, y = int(box["x"]) + 2, int(box["y"]) + 140
                ipc.move_cursor(x, y)
                wait_for(lambda: hotspots()[-1:] == [("6", "3")], "static edge cursor missing")
                before = hotspots()
                shot = tmp / "cursor.png"
                subprocess.run(["grim", "-c", str(shot)], env=env, check=True, stderr=subprocess.PIPE)
                with Image.open(shot) as image:
                    rgb = image.convert("RGB")
                    for point in ((x - 5, y - 2), (x + 4, y + 7)):
                        assert rgb.getpixel(point) == (0, 255, 255), (point, rgb.getpixel(point))
                time.sleep(.12)
                assert hotspots() == before, hotspots()
                ipc.move_cursor(box["x"] + 150, box["y"] + 180)
                wait_for(lambda: len(hotspots()) >= len(before) + 3, "animation did not restart")
                mark = len(log.read_text())
                ipc.move_cursor(5, 5)
                wait_for(lambda: re.search(r"wl_pointer#\d+\.leave\(", log.read_text()[mark:]), "pointer never left")
                after = hotspots()
                time.sleep(.12)
                assert hotspots() == after, hotspots()
                assert_enter_serials(log)
        finally:
            if client is not None:
                stop_process(client)
            stop_process(compositor)
            comp_log.close()
    print("PASS: native Xcursor theme lookup, sizes, pixels, animation and pointer leave")


if __name__ == "__main__":
    run()
    fallback()
