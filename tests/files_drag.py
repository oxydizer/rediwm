#!/usr/bin/env python3
"""Drag selected files to a native GTK peer or a real browser upload target."""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import zipfile

from PIL import Image, ImageChops

from files_browser import wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process
from ui_driver import UIDriver

ROOT = Path(__file__).resolve().parents[1]


def run(browser=False, select=False, list_view=False):
    with tempfile.TemporaryDirectory(prefix="rediwm-files-drag-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        names = ["a space #.txt", "b-雪.txt"]
        for name in names:
            (home / name).write_text("drag upload payload")
        comp, log = spawn_compositor(tmp, config_content="[ipc]\nautomation = true\n[compositor]\nxwayland = false\n",
                                     renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                                     env_extra={"HOME": str(home)})
        peers = []
        try:
            with IPCClient(tmp).connect() as ipc:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=str(tmp),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"), XDG_CONFIG_HOME=str(tmp / "config"),
                           REDIWM_CONFIG=str(tmp / "rediwm-config.toml"), WAYLAND_DISPLAY=display,
                           GDK_BACKEND="wayland", DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent",
                           REDIWM_FILES_DEVICES="0")
                for key in ("DISPLAY", "REDIWM_SOCKET", "WAYLAND_DEBUG"):
                    env.pop(key, None)
                def launch(argv, name):
                    with (tmp / name).open("w") as out:
                        peer = subprocess.Popen(argv, env=env, stdin=subprocess.PIPE, stdout=out, stderr=out)
                    peers.append(peer)
                    return peer

                files = launch([str(ROOT / "zig-out/bin/rediwm-files"), str(home)], "files.log")
                src = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"), None), "Files did not map")
                ipc.action('set_window_size', {"id": src["id"], "width": 600, "height": 500})
                ipc.action('move_window_to', {"id": src["id"], "x": 10, "y": 30})
                if browser:
                    page = tmp / "upload.html"
                    page.write_text('<title>drop-ready</title><body style="margin:0;background:white">'
                                    '<div id="target" style="position:absolute;left:100px;top:100px;'
                                    'width:400px;height:300px;outline:2px solid gray">Drop files here</div>'
                                    '<script>const t=document.getElementById("target");'
                                    't.ondragover=e=>{e.preventDefault();e.dataTransfer.dropEffect="copy";'
                                    't.style.outlineColor="green";document.title="drop-hover";};'
                                    't.ondragleave=()=>{t.style.outlineColor="gray";document.title="drop-left";};'
                                    't.ondrop=async e=>{e.preventDefault();'
                                    'const fs=[...e.dataTransfer.files];const texts=await Promise.all(fs.map(f=>f.text()));'
                                    'document.title="received:"+fs.length+":"+texts.join("|");};</script>')
                    executable = os.environ.get("REDIWM_TEST_BRAVE") or shutil.which("brave")
                    assert executable, "Brave required for --browser"
                    launch([executable, "--ozone-platform=wayland", f"--user-data-dir={tmp / 'profile'}",
                            "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
                            "--disable-gpu", page.as_uri()], "dest.log")
                else:
                    launch([sys.executable, str(ROOT / "tests/dnd_gtk_client.py"), "dest"], "dest.log")
                dst = wait_for(lambda: next((w for w in ipc.get_windows() if "drop-ready" in w["title"] or "GTK DnD Fixture" in w["title"]), None), "destination did not map", 30)
                ipc.action('set_window_size', {"id": dst["id"], "width": 600, "height": 500})
                ipc.action('move_window_to', {"id": dst["id"], "x": 680, "y": 30})
                ipc.action('focus_window', {"id": src["id"]})
                time.sleep(.5)
                box = ipc.get_window_debug(src["id"])["client_box"]
                dest = ipc.get_window_debug(dst["id"])["client_box"]
                def move(x, y):
                    ipc.action('move_cursor', {"x": round(x), "y": round(y)})
                def button(pressed):
                    ipc.action('pointer_button', {"button": 272, "pressed": pressed})
                if list_view:
                    ui.client_click(src, "list")
                    time.sleep(.2)
                if select:
                    # Start in the gutter, cover both items and release. The
                    # external drop below proves exactly which paths selected.
                    top = 157 if list_view else 127
                    move(box["x"] + 165, box["y"] + top)
                    time.sleep(.08)
                    button(True)
                    time.sleep(.08)
                    for step in range(1, 11):
                        move(box["x"] + 165 + 395 * step / 10,
                             box["y"] + top + (70 if list_view else 210) * step / 10)
                        if step == 3:
                            # A watcher refresh during a gesture must not
                            # cancel the band or reorder the selected items.
                            (home / ".refresh-probe").write_text("refresh")
                        time.sleep(.03)
                    preview = os.environ.get("REDIWM_FILES_SELECTION_PREVIEW")
                    if preview:
                        ipc.screenshot(path=preview)
                    button(False)
                    time.sleep(.1)
                else:
                    for key, pressed in ((29, True), (30, True), (30, False), (29, False)):
                        ipc.action('key', {"keycode": key, "pressed": pressed})
                x, y = ui.client_point(src, ui.client_locate(src, {"entry": {"name": names[0]}}))
                tx, ty = dest["x"] + 250, dest["y"] + 300
                def icon_pixels():
                    path = tmp / "drag.png"
                    path.unlink(missing_ok=True)
                    ipc.screenshot(path=str(path))
                    with Image.open(path) as image:
                        return image.convert("RGB").crop((round(tx + 8), round(ty + 16),
                                                          round(tx + 40), round(ty + 48)))
                before_icon = icon_pixels() if browser else None
                move(x, y)
                ipc.action('pointer_button', {"button": 272, "pressed": True})
                time.sleep(.08)
                for step in range(1, 17):
                    move(x + (tx-x)*step/16, y + (ty-y)*step/16)
                    time.sleep(.05)
                time.sleep(.3)
                if browser:
                    def title_is(title):
                        return any(title in w["title"] for w in ipc.get_windows())
                    wait_for(lambda: title_is("drop-hover"), "upload target did not highlight")
                    # Cross out of the page target, then out of the browser,
                    # and re-enter. The icon must not intercept target motion.
                    move(dest["x"] + 40, ty)
                    wait_for(lambda: title_is("drop-left"), "upload target did not receive leave")
                    move(x, y)
                    time.sleep(.1)
                    for step in range(1, 9):
                        move(x + (tx-x)*step/8, y + (ty-y)*step/8)
                        time.sleep(.05)
                    wait_for(lambda: title_is("drop-hover"), "upload target did not highlight on re-entry")
                    wait_for(lambda: ImageChops.difference(before_icon, icon_pixels()).getbbox(),
                             "file drag icon was not rendered below the cursor")
                ipc.action('pointer_button', {"button": 272, "pressed": False})
                if browser:
                    expected = "received:2:drag upload payload|drag upload payload"
                    wait_for(lambda: any(expected in w["title"] for w in ipc.get_windows()), "browser did not read both dropped files")
                    wait_for(lambda: ImageChops.difference(before_icon, icon_pixels()).getbbox() is None,
                             "file drag icon remained after drop")
                else:
                    wait_for(lambda: "drag-data-received" in (tmp / "dest.log").read_text(), "GTK did not receive drag")
                    received = (tmp / "dest.log").read_text()
                    for name in names:
                        assert (home / name).as_uri() in received, received
                assert files.poll() is None
                assert all((home / name).exists() for name in names)
                print("PASS Files " + ("list " if list_view else "grid ") + ("drag-selection and " if select else "") + "multi-file drag to " + ("browser upload" if browser else "GTK"))
        except Exception:
            for name in ("files.log", "dest.log", "compositor.log"):
                if (tmp / name).exists():
                    print(name, (tmp / name).read_text()[-5000:])
            raise
        finally:
            for peer in reversed(peers):
                stop_process(peer)
            stop_process(comp)
            log.close()


def run_pin():
    """Drag folders and a file onto PLACES: a line marks the gap, a release pins there."""
    with tempfile.TemporaryDirectory(prefix="rediwm-files-pin-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        for name in ("pinned folder", "second folder"):
            (home / name).mkdir()
        (home / "note.txt").write_text("pin me")
        state = tmp / "state/rediwm/files-places"
        comp, log = spawn_compositor(tmp, config_content="[ipc]\nautomation = true\n[compositor]\nxwayland = false\n",
                                     renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                                     env_extra={"HOME": str(home)})
        files = None
        try:
            with IPCClient(tmp).connect() as ipc:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=str(tmp),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"), XDG_CONFIG_HOME=str(tmp / "config"),
                           REDIWM_CONFIG=str(tmp / "rediwm-config.toml"), WAYLAND_DISPLAY=display,
                           DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent", REDIWM_FILES_DEVICES="0")
                for key in ("DISPLAY", "REDIWM_SOCKET", "WAYLAND_DEBUG"):
                    env.pop(key, None)
                with (tmp / "files.log").open("w") as out:
                    files = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(home)],
                                             env=dict(env, WAYLAND_DEBUG="client"), stdout=out, stderr=out)
                win = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"), None), "Files did not map")
                ipc.action('set_window_size', {"id": win["id"], "width": 1000, "height": 588})
                ipc.action('move_window_to', {"id": win["id"], "x": 10, "y": 30})
                ipc.action('focus_window', {"id": win["id"]})
                time.sleep(.6)
                def move(x, y):
                    ipc.move_cursor(round(x), round(y))

                def button(pressed, code=272):
                    ipc.pointer_button(code, pressed)

                def pins():
                    if not state.exists():
                        return []
                    paths = (line for line in state.read_text().splitlines() if line.startswith("/"))
                    return [path for path in paths if Path(path).name in {"pinned folder", "second folder", "note.txt"}]

                def sidebar_item(path):
                    return {"sidebar": {"kind": "pin", "id": str(path)}}

                def point(target):
                    return ui.client_point(win, ui.client_locate(win, target))

                def pin_gap(before=None):
                    """A pin slot lies at the next pin's top or the preceding
                    pin/Projects row's bottom. These are the same boundaries
                    used by placeRect and the painted pinBoundary line."""
                    def synchronized_rows():
                        rows = ui.client_snapshot(win)["sidebar_rows"]
                        fixture_paths = {str(n) for n in names}
                        live = [r["id"] for r in rows if r["kind"] == "pin" and r["id"] in fixture_paths]
                        return rows if live == pins() else None

                    rows = wait_for(synchronized_rows, "live sidebar did not catch up with persisted bookmarks")
                    visible_pins = [r for r in rows if r["kind"] == "pin" and r.get("visible", True)]
                    if before is not None:
                        row = next((r for r in visible_pins if r["id"] == str(before)), None)
                        assert row is not None, f"pin not visible for insertion: {before}"
                        rect, y = row["rect"], row["rect"]["y"]
                    elif visible_pins:
                        rect = visible_pins[-1]["rect"]
                        y = rect["y"] + rect["h"]
                    else:
                        row = next((r for r in rows if r["kind"] == "builtin" and r["id"] == "Projects"), None)
                        assert row is not None and row.get("visible", True), "Projects row not visible"
                        rect = row["rect"]
                        y = rect["y"] + rect["h"]
                    box = ipc.get_window_debug(win["id"])["client_box"]
                    # Hover two pixels inside the slot and probe the actual
                    # boundary for the accent-colored insertion line.
                    return (round(box["x"] + rect["x"] + rect["w"] * .4),
                            round(box["y"] + y + 2),
                            round(box["x"] + rect["x"] + rect["w"] * .5),
                            round(box["y"] + y))

                def accent_at(x, y):
                    path = tmp / "hover.png"
                    path.unlink(missing_ok=True)
                    ipc.screenshot(path=str(path))
                    with Image.open(path) as image:
                        pixels = [image.convert("RGB").getpixel((round(x), round(y + delta)))
                                  for delta in range(-3, 4)]
                    return any(r > 180 and g < 90 and b < 110 for r, g, b in pixels)

                def drag_events():
                    # Source callbacks are the authority for gesture teardown:
                    # the bookmark file may be written before the DnD grab
                    # finishes. Never start the next drag into that grab.
                    lines = (tmp / "files.log").read_text(errors="replace").splitlines()
                    started = sum("-> wl_data_device#" in line and ".start_drag(" in line for line in lines)
                    finished = sum("wl_data_source#" in line and
                                   (".dnd_finished(" in line or ".cancelled(" in line)
                                   for line in lines)
                    return started, finished

                def selected_source(name):
                    return [entry["name"] for entry in ui.client_snapshot(win)["entries"]
                            if entry.get("selected", False)] == [name]

                def drag(source, destination, line=None):
                    entry = ui.client_locate(win, {"entry": {"name": source.name}})
                    # Use the icon side of the semantic card: it is inside
                    # itemAt's hit region and avoids any row accessory.
                    sx, sy = ui.client_point(win, entry, at={"x": .13, "y": .35})
                    tx, ty = destination if isinstance(destination, tuple) else point(destination)
                    began, ended = drag_events()
                    move(sx, sy)
                    button(True)
                    try:
                        wait_for(lambda: selected_source(source.name),
                                 f"file press did not select {source.name}; previous DnD grab may be active")
                        for step in range(1, 11):
                            move(sx + (tx - sx) * step / 10, sy + (ty - sy) * step / 10)
                            time.sleep(.04)
                        wait_for(lambda: drag_events()[0] > began,
                                 f"Wayland drag did not start for {source.name}")
                        if line is not None:
                            wait_for(lambda: accent_at(*line),
                                     f"no insertion line while dragging {source.name} onto PLACES")
                    except (TimeoutError, AssertionError):
                        print(f"drag source={source} origin={(sx, sy)} destination={(tx, ty)} probe={line}", flush=True)
                        print("selection:", [(e["name"], e.get("selected")) for e in ui.client_snapshot(win)["entries"]], flush=True)
                        print("drag events:", drag_events(), "before:", (began, ended), flush=True)
                        print("live sidebar:", ui.client_snapshot(win)["sidebar_rows"], flush=True)
                        diagnostic = Path.home() / "rediwm-pin-failure.png"
                        ipc.screenshot(path=str(diagnostic))
                        print(f"Failure screenshot: {diagnostic}", flush=True)
                        raise
                    finally:
                        button(False)
                    wait_for(lambda: drag_events()[1] > ended,
                             f"Wayland drag for {source.name} did not finish or cancel")

                def key(code, ctrl=False):
                    if ctrl:
                        ipc.action("key", {"keycode": 29, "pressed": True})
                    for pressed in (True, False):
                        ipc.action("key", {"keycode": code, "pressed": pressed})
                    if ctrl:
                        ipc.action("key", {"keycode": 29, "pressed": False})

                def menu(target, action):
                    ui.client_click(win, sidebar_item(target), button=0x111)
                    ui.client_click(win, {"menu": action})

                names = [home / "pinned folder", home / "second folder", home / "note.txt"]
                gap = pin_gap()
                drag(names[2], gap[:2])
                assert not state.exists(), "locked Places added a bookmark"
                ui.client_click(win, {"sidebar": {"kind": "bookmark_lock", "id": "bookmarks_lock"}})
                gap = pin_gap()
                drag(names[2], gap[:2], line=gap[2:])
                wait_for(lambda: pins() == [str(names[2])], "the dropped file was not pinned")
                gap = pin_gap(before=names[2])
                drag(names[0], gap[:2], line=gap[2:])
                wait_for(lambda: pins() == [str(names[0]), str(names[2])], "folder did not land above the first pin")
                gap = pin_gap(before=names[2])
                drag(names[1], gap[:2], line=gap[2:])
                wait_for(lambda: pins() == [str(n) for n in names], "folder did not land between the pins")
                viewport = ui.client_snapshot(win)["viewport"]
                drag(names[0], ui.client_point(win, {"rect": viewport}, at={"x": .85, "y": .85}))
                gap = pin_gap(before=names[0])
                drag(names[0], gap[:2])
                assert pins() == [str(n) for n in names]

                # Reorder a bookmark by its stable path.
                sx, sy = point(sidebar_item(names[1]))
                gap = pin_gap(before=names[0])
                move(sx, sy)
                button(True)
                for step in range(1, 11):
                    move(sx + (gap[0] - sx) * step / 10,
                         sy + (gap[1] - sy) * step / 10)
                    time.sleep(.04)
                wait_for(lambda: accent_at(*gap[2:]), "no insertion line during bookmark reorder")
                button(False)
                expected = [str(names[i]) for i in (1, 0, 2)]
                wait_for(lambda: pins() == expected, "sidebar drag did not reorder the bookmarks")
                menu(names[1], "rename_bookmark")
                ipc.action("type_text", {"text": "Destination"})
                key(28)
                wait_for(lambda: "\t-\tDestination" in state.read_text(), "bookmark label did not save")
                assert pins() == expected

                menu(names[1], "open_window")
                new = wait_for(lambda: next((w for w in ipc.get_windows()
                                            if w["app_id"] == "rediwm-files" and w["id"] != win["id"]), None),
                               "folder bookmark did not open a new window")
                assert new["title"] == "second folder — RediWM Files", new
                assert next(w for w in ipc.get_windows() if w["id"] == win["id"])["title"] == win["title"]
                ipc.close_window(new["id"])
                wait_for(lambda: all(w["id"] != new["id"] for w in ipc.get_windows()), "new bookmark window did not close")
                ipc.action("focus_window", {"id": win["id"]})
                time.sleep(.3)
                menu(names[2], "remove_pin")
                wait_for(lambda: pins() == expected[:2], "file bookmark was not removed")
                assert names[2].read_text() == "pin me"
                gap = pin_gap(before=names[0])
                drag(names[2], gap[:2], line=gap[2:])
                wait_for(lambda: str(names[2]) in pins(), "drop onto an unlocked folder row did not add a bookmark")
                assert names[2].is_file() and not (names[1] / names[2].name).exists()
                menu(names[2], "remove_pin")  # Remove the reinserted file bookmark.
                wait_for(lambda: pins() == expected[:2], "inserted file bookmark was not removed")
                ui.client_click(win, {"sidebar": {"kind": "bookmark_lock", "id": "bookmarks_lock"}})
                key(107)  # End selects the last grid file.
                key(46, ctrl=True)
                menu(names[1], "paste_folder")
                pasted = names[1] / names[2].name
                wait_for(pasted.is_file, "clipboard paste did not reach the bookmark")
                assert pasted.read_text() == "pin me" and names[2].exists()

                ipc.action("key", {"keycode": 29, "pressed": True})
                drag(names[2], sidebar_item(names[0]))
                ipc.action("key", {"keycode": 29, "pressed": False})
                copied = names[0] / names[2].name
                wait_for(copied.is_file, "Ctrl-drop did not copy to the bookmark")
                assert names[2].is_file()

                pasted.unlink()
                drag(names[2], sidebar_item(names[1]))
                wait_for(lambda: pasted.is_file() and not names[2].exists(), "drop did not move to the bookmark")
                assert pasted.read_text() == copied.read_text() == "pin me"
                assert pins() == expected[:2]

                # Hold the external clipboard pipe open while navigation changes.
                if shutil.which("wl-copy") and shutil.which("wl-paste"):
                    external = tmp / "external.txt"
                    external.write_text("external")
                    sender = subprocess.Popen(["wl-copy", "--foreground", "--type", "text/uri-list"],
                                              env=env, stdin=subprocess.PIPE)
                    try:
                        sender.stdin.write((external.as_uri() + "\r\n").encode())
                        sender.stdin.close()
                        def clipboard_ready():
                            types = subprocess.run(["wl-paste", "--list-types"], env=env, capture_output=True, timeout=2)
                            return b"text/uri-list" in types.stdout
                        wait_for(clipboard_ready, "external clipboard offer did not arrive")
                        sender.send_signal(signal.SIGSTOP)
                        files_log = tmp / "files.log"
                        receive = '.receive("text/uri-list"'
                        prior = files_log.read_text(errors="replace").count(receive)
                        menu(names[1], "paste_folder")
                        wait_for(lambda: files_log.read_text(errors="replace").count(receive) > prior,
                                 "Files did not request the external clipboard")
                        ui.client_click(win, sidebar_item(names[0]))  # Navigate to the other bookmark.
                        wait_for(lambda: any(w["id"] == win["id"] and w["title"] == "pinned folder — RediWM Files"
                                             for w in ipc.get_windows()), "navigation did not complete during clipboard receive")
                        sender.send_signal(signal.SIGCONT)
                        target = names[1] / external.name
                        wait_for(target.is_file, "navigation cancelled an explicit bookmark paste")
                        assert target.read_text() == "external" and not (names[0] / external.name).exists()
                    finally:
                        if sender.poll() is None:
                            sender.send_signal(signal.SIGCONT)
                        stop_process(sender)
                assert files.poll() is None
                print("PASS Places lock, pin insertion, reorder, rename, remove, paste, Ctrl-copy and move")
        except Exception:
            for name in ("files.log", "compositor.log"):
                if (tmp / name).exists():
                    print(name, (tmp / name).read_text()[-5000:])
            raise
        finally:
            if files:
                stop_process(files)
            stop_process(comp)
            log.close()


def run_trash():
    """Drag files onto the sidebar's Trash row: an outline marks it, a release trashes at once."""
    with tempfile.TemporaryDirectory(prefix="rediwm-files-trash-drop-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        for name in ("keep folder", "trash folder"):
            (home / name).mkdir()
        (home / "note.txt").write_text("trash me")
        trash = tmp / "data/Trash/files"
        calls = tmp / "gio-calls"
        helpers = tmp / "bin"
        helpers.mkdir()
        # A stand-in for gio: real trashing refuses the tmpfs this test lives on.
        gio = helpers / "gio"
        gio.write_text("#!/usr/bin/python3\n"
                       "import pathlib, shutil, sys\n"
                       f"pathlib.Path({str(calls)!r}).open('a').write(repr(sys.argv[1:]) + '\\n')\n"
                       "assert sys.argv[1:3] == ['trash', '--'], sys.argv\n"
                       f"dest = pathlib.Path({str(trash)!r})\n"
                       "dest.mkdir(parents=True, exist_ok=True)\n"
                       "for path in sys.argv[3:]: shutil.move(path, dest / pathlib.Path(path).name)\n")
        gio.chmod(0o755)
        comp, log = spawn_compositor(tmp, config_content="[ipc]\nautomation = true\n[compositor]\nxwayland = false\n",
                                     renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                                     env_extra={"HOME": str(home)})
        files = None
        try:
            with IPCClient(tmp).connect() as ipc:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=str(tmp),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"), XDG_CONFIG_HOME=str(tmp / "config"),
                           REDIWM_CONFIG=str(tmp / "rediwm-config.toml"), WAYLAND_DISPLAY=display,
                           DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent", REDIWM_FILES_DEVICES="0",
                           PATH=f"{helpers}:{os.environ['PATH']}")
                for key in ("DISPLAY", "REDIWM_SOCKET", "WAYLAND_DEBUG"):
                    env.pop(key, None)
                with (tmp / "files.log").open("w") as out:
                    files = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(home)], env=env, stdout=out, stderr=out)
                win = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"), None), "Files did not map")
                ipc.action('set_window_size', {"id": win["id"], "width": 1000, "height": 588})
                ipc.action('move_window_to', {"id": win["id"], "x": 10, "y": 30})
                ipc.action('focus_window', {"id": win["id"]})
                time.sleep(.6)
                def move(x, y):
                    ipc.move_cursor(round(x), round(y))

                def button(pressed):
                    ipc.pointer_button(272, pressed)

                def row(name):
                    return {"sidebar": {"kind": "builtin", "id": name}}

                def accent_at(name):
                    # Verify the same highlight outline the renderer draws
                    # around the target's current placeRect.
                    item = ui.client_locate(win, row(name))
                    rect = item["rect"]
                    box_now = ipc.get_window_debug(win["id"])["client_box"]
                    x = box_now["x"] + rect["x"] + rect["w"] * .5
                    y = box_now["y"] + rect["y"]
                    path = tmp / "hover.png"
                    path.unlink(missing_ok=True)
                    ipc.screenshot(path=str(path))
                    with Image.open(path) as image:
                        pixels = [image.convert("RGB").getpixel((round(x), round(y + delta)))
                                  for delta in range(-3, 4)]
                    return any(r > 180 and g < 90 and b < 110 for r, g, b in pixels)

                def drag(name, destination, outline=False):
                    source = ui.client_locate(win, {"entry": {"name": name}})
                    target = ui.client_locate(win, row(destination))
                    sx, sy = ui.client_point(win, source)
                    tx, ty = ui.client_point(win, target)
                    # Press without release: single-click-open must not
                    # navigate away before the drag starts.
                    move(sx, sy)
                    button(True)
                    time.sleep(.1)
                    for step in range(1, 11):
                        move(sx + (tx - sx) * step / 10,
                             sy + (ty - sy) * step / 10)
                        time.sleep(.04)
                    time.sleep(.25)
                    if outline:
                        wait_for(lambda: accent_at(destination),
                                 f"no outline on the {destination} row while hovering it")
                    button(False)
                    time.sleep(.5)
                def gio_calls():
                    return calls.read_text().splitlines() if calls.exists() else []

                drag("note.txt", "Trash", outline=True)
                wait_for(lambda: (trash / "note.txt").exists(), "the dropped file was not trashed")
                assert not (home / "note.txt").exists()
                assert gio_calls() == [repr(["trash", "--", str(home / "note.txt")])], gio_calls()
                assert not accent_at("Trash"), "the Trash outline outlived the drop"
                drag("trash folder", "Trash")
                wait_for(lambda: (trash / "trash folder").is_dir(), "the dropped folder was not trashed")
                # Dropping the existing Home folder onto Home must not trash it.
                drag("keep folder", "Home")
                time.sleep(.3)
                assert len(gio_calls()) == 2, gio_calls()
                assert (home / "keep folder").is_dir()
                assert files.poll() is None
                print("PASS Files drag onto the Trash row trashes without a dialog; other rows do not")
        except Exception:
            for name in ("files.log", "compositor.log"):
                if (tmp / name).exists():
                    print(name, (tmp / name).read_text()[-5000:])
            raise
        finally:
            if files:
                stop_process(files)
            stop_process(comp)
            log.close()


def run_transfer(same_window=False, copy=False, list_view=False, folder=True, ctrl_changes=(), spring=False, from_desktop=False):
    expected_copy = ctrl_changes[-1] if ctrl_changes else copy
    with tempfile.TemporaryDirectory(prefix="rediwm-files-transfer-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        source = home / ("Desktop" if from_desktop else "source")
        source.mkdir()
        target = source / "destination" if same_window else home / "target"
        target.mkdir()
        if folder and not same_window:
            target = target / "destination"
            target.mkdir()
        if spring:
            # After entering, the stationary pointer lands on this child's
            # row. Releasing without another motion must not retarget it.
            (target / "child").mkdir()
        name = "a space # 雪.txt"
        (source / name).write_text("transfer payload")
        if not same_window and not from_desktop:
            (source / "bundle").mkdir()
            (source / "bundle" / "child.txt").write_text("nested payload")
        comp, log = spawn_compositor(tmp, scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
                                     config_content="[compositor]\nxwayland = false\ndodge_file_drags = false\n" +
                                                    f"files_single_click_open = {str(spring).lower()}\n" +
                                                    ("desktop_icons_fixed = true\n[desktop]\nenabled = true\n" if from_desktop else ""),
                                     env_extra={"HOME": str(home), "REDIWM_DESKTOP_DIR": str(home / "Desktop"),
                                                "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data"),
                                                "XDG_CACHE_HOME": str(tmp / "cache"), "REDIWM_FILES_DEVICES": "0",
                                                "PATH": f"{ROOT / 'zig-out/bin'}:{os.environ['PATH']}"})
        peers = []
        try:
            with IPCClient(tmp).connect() as ipc:
                ui = UIDriver(ipc)
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=str(tmp),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"), XDG_CONFIG_HOME=str(tmp / "config"),
                           XDG_CACHE_HOME=str(tmp / "cache"),
                           REDIWM_CONFIG=str(tmp / "rediwm-config.toml"), WAYLAND_DISPLAY=display,
                           DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent", REDIWM_FILES_DEVICES="0")
                env.pop("DISPLAY", None)
                if spring:
                    env["WAYLAND_DEBUG"] = "client"
                def launch(path, x):
                    known = {w["id"] for w in ipc.get_windows()}
                    out = (tmp / f"files-{x}.log").open("w")
                    try:
                        peers.append(subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(path)], env=env, stdout=out, stderr=out))
                    finally:
                        out.close()
                    window = wait_for(lambda: next((w for w in ipc.get_windows() if w["id"] not in known), None), "Files did not map")
                    ipc.action('set_window_size', {"id": window["id"], "width": 600, "height": 500})
                    ipc.action('move_window_to', {"id": window["id"], "x": x, "y": 30})
                    return window
                src = None if from_desktop else launch(source, 10)
                dst = src if same_window else launch(target.parent if folder else target, 10 if from_desktop else 680)
                if src:
                    ipc.action('focus_window', {"id": src["id"]})
                for window in ([dst] if from_desktop or same_window else [src, dst]):
                    ipc.wait_for("window_geometry_settled", window_id=window["id"])
                time.sleep(.5)
                box = ipc.get_window_debug(src["id"])["client_box"] if src else None
                dest = ipc.get_window_debug(dst["id"])["client_box"]
                def move(x, y):
                    ipc.action('move_cursor', {"x": round(x), "y": round(y)})
                def button(pressed):
                    ipc.action('pointer_button', {"button": 272, "pressed": pressed})
                if list_view:
                    for window in ([dst] if from_desktop or same_window else [src, dst]):
                        ui.client_click(window, "list")
                    time.sleep(.3)
                # Folders sort first: the source file is second in a shared window.
                if from_desktop:
                    output = ipc.get_outputs()[0]
                    # Desktop numbers its columns from the right. Keep the
                    # receiving window on the left so the source stays visible.
                    sx = output["x"] + output["logical_width"] - 48
                    sy = output["y"] + 60
                else:
                    sx, sy = ui.client_point(src, ui.client_locate(src, {"entry": {"name": name}}))
                if folder:
                    tx, ty = ui.client_point(dst, ui.client_locate(dst, {"entry": {"name": target.name}}))
                else:
                    tx, ty = dest["x"] + 250, dest["y"] + 350
                move(sx, sy)
                # A real press selects the source before motion starts the
                # spring drag. Do not send a separate click that could open it.
                if not spring:
                    button(True)
                    button(False)
                    time.sleep(.7)
                if not same_window and not from_desktop:
                    # The destination was focused by the Details click. Select
                    # the payload in the source, not in the receiving window.
                    ipc.action('focus_window', {"id": src["id"]})
                    wait_for(lambda: any(w["id"] == src["id"] and w["is_focused"] for w in ipc.get_windows()),
                             "source did not regain focus before Ctrl+A")
                    for key, pressed in ((29, True), (30, True), (30, False), (29, False)):
                        ipc.action('key', {"keycode": key, "pressed": pressed})
                if copy:
                    ipc.action('key', {"keycode": 29, "pressed": True})
                button(True)
                # Desktop needs a 150 ms press before motion can pick up an
                # icon. Files uses a movement threshold without this delay.
                time.sleep(.22 if from_desktop else .08)
                if from_desktop:
                    # Confirm the Desktop handed the drag to Wayland before
                    # entering the folder. This point is inside Files but below
                    # its items, so waiting here cannot start the dwell.
                    move(sx - 24, sy + 16)
                    move(dest["x"] + 300, dest["y"] + 335)
                    target_log = tmp / "files-10.log"
                    try:
                        wait_for(lambda: ".data_offer(" in target_log.read_text(errors="replace"),
                                 "Desktop did not hand a drag offer to Files")
                    except TimeoutError:
                        print(f"Desktop press: {(sx, sy)}; Files content: {dest}")
                        print((tmp / "compositor.log").read_text(errors="replace")[-5000:]
                              if (tmp / "compositor.log").exists() else "See REDIWM_TEST_LOG_DIR for compositor log")
                        raise
                    move(tx, ty)
                else:
                    for step in range(1, 17):
                        move(sx + (tx-sx)*step/16, sy + (ty-sy)*step/16)
                        time.sleep(.04)
                time.sleep(.2)
                if spring:
                    def entered():
                        return any(w["id"] == dst["id"] and "destination" in w["title"]
                                   for w in ipc.get_windows())
                    # Keep hovering beyond the old 650 ms delay.
                    time.sleep(.55)
                    assert not entered(), "folder opened before the dwell"
                    move(dest["x"] + 300, dest["y"] + 335)
                    time.sleep(1.3)
                    assert not entered(), "moving away did not cancel the dwell"
                    move(tx, ty)
                    try:
                        wait_for(entered, "hovered folder did not open during the drag")
                    except TimeoutError:
                        print("Window titles:", [(w["id"], w["title"]) for w in ipc.get_windows()])
                        for path in sorted(tmp.glob("files-*.log")):
                            lines = path.read_text(errors="replace").splitlines()
                            events = [line for line in lines if any(name in line for name in (
                                ".start_drag(", ".data_offer(", ".accept(", ".set_actions(",
                                'set_title(', 'wl_data_device#',
                            ))]
                            print(path.name, *events[-25:], sep="\n")
                        raise
                    assert (source / name).exists() and not (target / name).exists()
                    time.sleep(.8)
                    assert entered(), "the same hover opened a second folder"
                    assert not (target / "child" / name).exists()
                # Change Ctrl while stationary over the target: action updates
                # must not depend on another pointer motion or drag enter.
                for pressed in ctrl_changes:
                    ipc.action('key', {"keycode": 29, "pressed": pressed})
                    time.sleep(.2)
                button(False)
                if expected_copy:
                    ipc.action('key', {"keycode": 29, "pressed": False})
                try:
                    wait_for(lambda: (target / name).exists(), "file did not arrive at drop destination")
                except TimeoutError:
                    if spring:
                        print("Fixture entries:", sorted(str(p.relative_to(home)) for p in home.rglob("*")))
                        for path in sorted(tmp.glob("files-*.log")):
                            lines = path.read_text(errors="replace").splitlines()
                            events = [line for line in lines if any(name in line for name in (
                                ".start_drag(", ".receive(", ".send(", ".drop(", ".set_actions(",
                                ".action(", ".dnd_finished(", ".dnd_drop_performed(", ".cancelled(",
                            ))]
                            print(path.name, *events[-25:], sep="\n")
                    raise
                assert (target / name).read_text() == "transfer payload"
                if expected_copy:
                    assert (source / name).read_text() == "transfer payload"
                else:
                    wait_for(lambda: not (source / name).exists(), "move left the source behind")
                if not same_window and not from_desktop:
                    wait_for(lambda: (target / "bundle" / "child.txt").exists(), "nested folder did not arrive")
                    assert (target / "bundle" / "child.txt").read_text() == "nested payload"
                    if expected_copy:
                        assert (source / "bundle" / "child.txt").read_text() == "nested payload"
                    else:
                        wait_for(lambda: not (source / "bundle").exists(), "folder move left the source behind")
                assert peers[0].poll() is None, "Files display owner exited during transfer"
                # Files forwards any later launches to the display owner.
                for launcher in peers[1:]:
                    assert launcher.wait(timeout=3) == 0, "Forwarded Files launch failed"
                expected_windows = {dst["id"]}
                if src is not None:
                    expected_windows.add(src["id"])
                open_windows = {w["id"] for w in ipc.get_windows()}
                assert expected_windows <= open_windows, "A Files window closed during transfer"
                changes = f" Ctrl changes={ctrl_changes}" if ctrl_changes else ""
                route = "from Desktop" if from_desktop else "within window" if same_window else "between windows"
                print(f"PASS Files {'copy' if expected_copy else 'move'} {route} {'folder' if folder else 'background'} {'list' if list_view else 'grid'}{changes}")
        finally:
            for peer in peers:
                stop_process(peer)
            stop_process(comp)
            log.close()


def run_archive_sidebar():
    """Copy an implicit ZIP folder to Home in the same Files window."""
    with tempfile.TemporaryDirectory(prefix="rediwm-archive-drag-") as directory:
        tmp = Path(directory)
        home = tmp / "home"
        home.mkdir()
        archive = home / "sample.zip"
        output = home / "nested" / "payload.txt"
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("nested/payload.txt", "archive drag payload")
        original = archive.read_bytes()
        comp, log = spawn_compositor(tmp, config_content="[ipc]\nautomation = true\n[compositor]\nxwayland = false\n",
                                     renderer=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                                     env_extra={"HOME": str(home)})
        peer = None
        path = tmp / "files.log"
        try:
            with IPCClient(tmp).connect() as ipc:
                ui = UIDriver(ipc)
                ipc.require_renderer()
                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=str(tmp),
                           XDG_STATE_HOME=str(tmp / "state"), XDG_DATA_HOME=str(tmp / "data"),
                           XDG_CONFIG_HOME=str(tmp / "config"), WAYLAND_DISPLAY=display,
                           REDIWM_CONFIG=str(tmp / "rediwm-config.toml"),
                           DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent",
                           REDIWM_FILES_DEVICES="0", WAYLAND_DEBUG="client")
                env.pop("DISPLAY", None)
                env.pop("REDIWM_SOCKET", None)
                with path.open("w") as out:
                    peer = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(home)],
                                            env=env, stdout=out, stderr=out)
                win = wait_for(lambda: next((w for w in ipc.get_windows()
                                            if w["app_id"] == "rediwm-files"), None), "Files did not map")
                ipc.action("set_window_size", {"id": win["id"], "width": 960, "height": 540})
                ipc.action("move_window_to", {"id": win["id"], "x": 10, "y": 30})
                ipc.action("focus_window", {"id": win["id"]})
                time.sleep(.6)
                box = ipc.get_window_debug(win["id"])["client_box"]

                def move(x, y):
                    ipc.action("move_cursor", {"x": round(box["x"] + x), "y": round(box["y"] + y)})

                def button(pressed):
                    ipc.action("pointer_button", {"button": 272, "pressed": pressed})

                # First grid icon, then first locked Places row (Home).
                ui.client_click(win, {"entry": {"name": archive.name}})
                wait_for(lambda: any(w["id"] == win["id"] and "sample.zip" in w["title"]
                                     for w in ipc.get_windows()), "ZIP view did not open")
                time.sleep(.25)
                member = ui.client_locate(win, {"entry": {"name": "nested"}})
                sx, sy = ui.client_point(win, member)
                hx, hy = ui.client_point(win, ui.client_locate(win, {"sidebar": {"kind": "builtin", "id": "Home"}}))
                move(sx - box["x"], sy - box["y"])
                button(True)
                time.sleep(.1)
                move(sx - box["x"] - 20, sy - box["y"])
                wait_for(lambda: ".start_drag(" in path.read_text(errors="replace"),
                         "archive staging did not become a Wayland drag")
                move(hx - box["x"], hy - box["y"])
                time.sleep(.15)
                button(False)
                wait_for(output.is_file, "ZIP folder was not copied to Home")
                assert output.read_text() == "archive drag payload"
                assert archive.read_bytes() == original, "archive changed during a copy"
                assert any(w["id"] == win["id"] and "sample.zip" in w["title"]
                           for w in ipc.get_windows()), "source window left its archive view"
        except Exception:
            if path.exists():
                print(path.read_text(errors="replace")[-8000:], file=sys.stderr)
            raise
        finally:
            if peer is not None:
                stop_process(peer)
            stop_process(comp)
            log.close()
    print("PASS: ZIP folder copied onto Home from the same Files window")


if __name__ == "__main__":
    if "--archive-sidebar" in sys.argv:
        run_archive_sidebar()
        sys.exit(0)
    if "--spring-desktop" in sys.argv:
        run_transfer(copy=True, spring=True, from_desktop=True)
        sys.exit(0)
    if "--spring" in sys.argv:
        run_transfer(same_window=True, spring=True)
        run_transfer(copy=True, list_view=True, spring=True)
        run_transfer(copy=True, spring=True, from_desktop=True)
        sys.exit(0)
    if "--transfer" in sys.argv:
        run_transfer(same_window=True)
        run_transfer(same_window=True, copy=True, list_view=True)
        run_transfer(folder=False)
        run_transfer(copy=True)
        run_transfer(list_view=True)
        run_transfer(same_window=True, ctrl_changes=(True,))
        run_transfer(same_window=True, copy=True, ctrl_changes=(False,))
        run_transfer(ctrl_changes=(True,))
        run_transfer(copy=True, ctrl_changes=(False,))
        sys.exit(0)
    if "--pin" in sys.argv:
        run_pin()
        sys.exit(0)
    if "--trash" in sys.argv:
        run_trash()
        sys.exit(0)
    run("--browser" in sys.argv, "--select" in sys.argv, "--list" in sys.argv)
