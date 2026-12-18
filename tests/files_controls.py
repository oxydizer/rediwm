#!/usr/bin/env python3
"""Headless file-manager toolbar, search, sort, view and context-menu checks."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import zipfile

from files_browser import wait_for
from files_trash import fake_gio_empty

ROOT = Path(__file__).resolve().parents[1]


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-files-controls-") as directory:
        tmp = Path(directory)
        home = tmp / "Home"
        home.mkdir()
        for name in ("Archive", "Documents", "Downloads", "Music", "Pictures",
                     "Projects", "Research", "Work", "Desktop"):
            (home / name).mkdir()
        (home / "alpha-file.txt").write_text("small")
        (home / "zeta-file.txt").write_text("large" * 100)
        (home / ".hidden-file").write_text("hidden")
        data = tmp / "data"
        data.mkdir()
        recent_file = data / "recently-used.xbel"
        recent_old = home / "Research" / "a older file.bin"
        recent_new = home / "Work" / "z résumé.bin"
        recent_old.write_text("older")
        recent_new.write_text("newer")

        def write_recent(newest=recent_new):
            entries = [(recent_old.as_uri(), "2026-01-01T00:00:00Z"),
                       (recent_new.as_uri(), "2026-02-01T00:00:00Z"),
                       ((home / "gone.bin").as_uri(), "2026-03-01T00:00:00Z"),
                       ("file://remote-host/tmp/remote.bin", "2026-04-01T00:00:00Z")]
            body = "".join(
                '<bookmark href="' + uri + '" visited="' +
                ("2026-05-01T00:00:00Z" if uri == newest.as_uri() else date) +
                '" modified="' + date + '"><info><metadata owner="http://freedesktop.org">'
                '<mime:mime-type type="application/octet-stream"/>'
                '<bookmark:applications><bookmark:application name="Fixture" exec="gio open %u" '
                'modified="' + date + '" count="1"/></bookmark:applications>'
                '</metadata></info></bookmark>' for uri, date in entries)
            replacement = recent_file.with_suffix(".tmp")
            replacement.write_text('<xbel version="1.0" xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks" '
                                   'xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info">' + body + '</xbel>')
            replacement.replace(recent_file)

        write_recent()
        helpers = tmp / "bin"
        helpers.mkdir()
        marker = tmp / "opened"
        opener = helpers / "gio"
        trash_files = data / "Trash" / "files"
        opener.write_text(
            '#!/bin/sh\n' + fake_gio_empty(trash_files) +
            '[ "$1" = "open" ] || exit 1\nprintf "%s" "$2" > "' + str(marker) + '"\n')
        opener.chmod(0o755)
        applications = data / "applications"
        applications.mkdir()
        (applications / "rediwm-test-opener.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Test Opener\n"
            f"Exec={opener} open %f\nMimeType=application/octet-stream;text/plain;\n")
        config_home = tmp / "config"
        config_home.mkdir()
        (config_home / "mimeapps.list").write_text(
            "[Default Applications]\n"
            "application/octet-stream=rediwm-test-opener.desktop;\n"
            "text/plain=rediwm-test-opener.desktop;\n")
        config = tmp / "config.toml"
        config.write_text("")
        env = dict(os.environ, HOME=str(home), XDG_RUNTIME_DIR=directory,
                   XDG_DATA_HOME=str(tmp / "data"), XDG_CONFIG_HOME=str(config_home),
                   REDIWM_CONFIG=str(config), WLR_BACKENDS="headless", REDIWM_FILES_DEVICES="0",
                   WLR_HEADLESS_OUTPUTS="1", WLR_RENDERER=os.environ.get("REDIWM_TEST_RENDERER", "gles2"),
                   REDIWM_SCALE="1", XDG_STATE_HOME=str(tmp / "state"), PATH=str(helpers) + ":" + os.environ["PATH"],
                   REDIWM_IPC_AUTOMATION="1")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("REDIWM_SOCKET", None)
        processes = []

        def start(binary, *args, **extra):
            with (tmp / (binary + ".log")).open("w") as log:
                p = subprocess.Popen([str(ROOT / "zig-out/bin" / binary), *args],
                                     env=dict(env, **extra), stdout=log, stderr=log)
            processes.append(p)
            return p

        try:
            start("rediwm")
            paths = wait_for(lambda: list(tmp.glob("rediwm-*.sock")), "IPC unavailable")
            with socket.socket(socket.AF_UNIX) as sock:
                sock.settimeout(10)
                sock.connect(str(paths[0]))
                reader = sock.makefile("r")

                def request(value):
                    sock.sendall((json.dumps(value) + "\n").encode())
                    result = json.loads(reader.readline())
                    assert "Ok" in result, result
                    return result["Ok"]

                def action(name, params):
                    return request({"version": 1, "command": name, "params": params})

                def key(code, ctrl=False, alt=False):
                    modifiers = ([29] if ctrl else []) + ([56] if alt else [])
                    for mod in modifiers:
                        action('key', {"keycode": mod, "pressed": True})
                    for pressed in (True, False):
                        action('key', {"keycode": code, "pressed": pressed})
                    for mod in reversed(modifiers):
                        action('key', {"keycode": mod, "pressed": False})
                    time.sleep(.1)

                def windows():
                    return [w for w in request({'version': 1, 'command': 'windows'}).get("Windows", [])
                            if w["app_id"] == "rediwm-files"]

                display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
                start("rediwm-files", str(home), WAYLAND_DISPLAY=display)
                win = wait_for(lambda: next(iter(windows()), None), "file manager did not map")
                action('focus_window', {"id": win["id"]})
                time.sleep(.3)

                def click(x, y, button=272):
                    debug = request({"version": 1, "command": 'get_window_debug', "params": {"id": win["id"]}})["WindowDebug"]
                    box = debug["client_box"]
                    action('move_cursor', {"x": box["x"] + x, "y": box["y"] + y})
                    for pressed in (True, False):
                        action('pointer_button', {"button": button, "pressed": pressed})
                    time.sleep(.15)

                # Where Files puts things at the default 960 px width and scale 1.
                # Places rows are 32 px from y=81 with an 8 px gap after Home,
                # Trash and Recent; "sidebar rows sit where files_controls.py
                # clicks them" in src/files/app_sidebar_tests.zig pins these.
                def place_y(row):
                    return 81 + 32 * row + (8 if row >= 3 else 0) + 16
                HOME, TRASH, RECENT, DOCUMENTS = place_y(0), place_y(1), place_y(2), place_y(4)
                # Built with Git (the default), the Details button is a
                # 48 px split (chevron included) with Grid connected at its
                # left; without Git both halves are 28 px. Pass --no-git
                # for a -Dgit-integration=false build.
                git_enabled = "--no-git" not in sys.argv
                split_details = git_enabled
                GRID_X, LIST_X = (884, 924) if split_details else (904, 934)
                SORT_X, NEW_X = (848, 812) if split_details else (868, 832)

                def text(value):
                    action('type_text', {"text": value})
                    time.sleep(.2)

                def search(value):
                    key(33, ctrl=True)  # Ctrl+F selects the local query.
                    text(value)

                def sort_menu_row(row):
                    """Open the Sort menu and run its `row`-th entry.

                    The retired Filter button's rows moved in here: the
                    eight sort options and Reset Folder View, then the
                    folder's filters under a separator.
                    """
                    click(SORT_X, 20)
                    for _ in range(row):
                        key(108)
                    key(28)

                def title(value):
                    wait_for(lambda: windows() and windows()[0]["title"] == value + " — RediWM Files",
                             "navigation did not reach " + value)

                def check_empty_trash_sidebar():
                    # Empty Trash works from the sidebar while Home stays open.
                    payload = trash_files / "empty-trash-fixture.txt"
                    payload.write_text("keep until confirmed")
                    info = trash_files.parent / "info"
                    info.mkdir(mode=0o700, exist_ok=True)
                    for path in (trash_files.parent, trash_files, info):
                        path.chmod(0o700)
                    metadata = info / (payload.name + ".trashinfo")
                    metadata.write_text(
                        "[Trash Info]\nPath=" + (home / payload.name).as_uri().removeprefix("file://")
                        + "\nDeletionDate=2026-11-03T12:00:00\n")
                    original_metadata = metadata.read_text()

                    def trash_entry_unchanged(message):
                        assert payload.is_file() and payload.read_text() == "keep until confirmed", message
                        assert metadata.is_file() and metadata.read_text() == original_metadata, message

                    def empty_trash_dialog():
                        click(70, TRASH, button=273)
                        key(108)  # Down: Open in New Window
                        key(108)  # Down: Empty Trash…
                        key(28)   # Open the confirmation, without executing it.
                        trash_entry_unchanged("Trash changed before confirmation")

                    empty_trash_dialog()
                    key(1)  # Escape cancels.
                    trash_entry_unchanged("Cancel changed Trash")
                    title("Home")
                    empty_trash_dialog()
                    key(28)  # Unfocused Enter confirms; the first Tab would expose Cancel.
                    try:
                        wait_for(lambda: not any(trash_files.iterdir()) and not metadata.exists(),
                                 "Confirmed Empty Trash left payloads or their metadata")
                    except TimeoutError:
                        print(f"TRASH STATE: payload={payload.exists()} metadata={metadata.exists()}")
                        raise
                    title("Home")

                if "--empty-trash-only" in sys.argv:
                    title("Home")
                    trash_files.mkdir(mode=0o700, parents=True, exist_ok=True)
                    check_empty_trash_sidebar()
                    print("PASS: Sidebar Empty Trash cancel and confirm")
                    return

                def opened(name):
                    wait_for(lambda: marker.exists() and marker.read_text() == str(home / name),
                             "did not open " + name)
                    marker.unlink()

                def open_place_window(y, expected_title):
                    before = windows()
                    original = next(w for w in before if w["id"] == win["id"])
                    ids = {w["id"] for w in before}
                    click(70, y, 273)
                    key(108)  # Open in New Window
                    key(28)
                    new = wait_for(lambda: next((w for w in windows() if w["id"] not in ids), None),
                                   "sidebar did not open a new window")
                    wait_for(lambda: any(w["id"] == new["id"] and
                                         w["title"] == expected_title + " — RediWM Files" for w in windows()),
                             "new window did not open " + expected_title)
                    assert next(w for w in windows() if w["id"] == win["id"])["title"] == original["title"], \
                        "Open in New Window navigated the original window"
                    action('close_window', {"id": new["id"]})
                    wait_for(lambda: all(w["id"] != new["id"] for w in windows()),
                             "new window did not close")
                    action('focus_window', {"id": win["id"]})
                    time.sleep(.2)

                if "--live-search-only" in sys.argv:
                    import shutil

                    # Keep the same recursive search open. The displayed rows
                    # are sorted after every refresh, so assert membership,
                    # not an assumed traversal or insertion order.
                    stable = home / "needle-00-stable.txt"
                    removed = home / "needle-10-remove.txt"
                    stable.write_text("stable")
                    removed.write_text("remove")
                    nested = home / "Documents"
                    # Down advances by a grid row in grid view. Use list
                    # view so keyboard enumeration visits every result.
                    click(LIST_X, 20)
                    sort_menu_row(10)  # Show hidden files
                    search("needle-")

                    def open_row(index):
                        marker.unlink(missing_ok=True)
                        key(102)  # Home: first result row.
                        for _ in range(index):
                            key(108)  # Down
                        key(28)
                        return marker.read_text() if marker.exists() else None

                    def result_paths():
                        # List view has one item per Down press. Opening each
                        # item is observable through the isolated gio opener.
                        # Down at the end repeats the final item.
                        paths = []
                        key(102)
                        for index in range(10):
                            path = open_row(index)
                            if path is None or path in paths:
                                break
                            paths.append(path)
                        return set(paths)

                    def expect_paths(expected):
                        target = {str(p) for p in expected}
                        wait_for(lambda: result_paths() == target,
                                 "visible recursive search results did not become " + str(sorted(target)),
                                 timeout=15)

                    root_added = home / "needle-20-root.txt"
                    nested_added = nested / "needle-30-nested.txt"
                    source = tmp / "copy-source"
                    source.mkdir()
                    copied_name = "needle-40-copied.txt"
                    (source / copied_name).write_text("copied")
                    destination = nested / "copied-folder"
                    copied = destination / copied_name
                    tail = home / "needle-50-tail.txt"

                    expect_paths([stable, removed])
                    root_added.write_text("root")
                    expect_paths([stable, removed, root_added])
                    removed.unlink()
                    expect_paths([stable, root_added])

                    nested_added.write_text("nested")
                    expect_paths([stable, root_added, nested_added])

                    shutil.copytree(source, destination)
                    expect_paths([stable, root_added, nested_added, copied])
                    tail.write_text("tail")
                    expect_paths([stable, root_added, nested_added, copied, tail])
                    shutil.rmtree(destination)
                    expect_paths([stable, root_added, nested_added, tail])
                    nested_added.unlink()
                    expect_paths([stable, root_added, tail])
                    (nested / "unrelated.txt").write_text("unrelated")
                    time.sleep(.5)
                    expect_paths([stable, root_added, tail])
                    title("Home")
                    print("Live recursive search creation, deletion and nested folder copy passed.")
                    return

                if "--containing-folder-only" in sys.argv:
                    def containing_folder(expected_title):
                        click(250, 130, 273)
                        key(108)
                        key(28)
                        title(expected_title)
                        assert [window["id"] for window in windows()] == [win["id"]]

                    # Current-folder results must have separate directory and
                    # search entries even though both use Home as their path.
                    search("zeta-file")
                    containing_folder("Home")
                    key(28)
                    opened("zeta-file.txt")
                    key(105, alt=True)
                    key(102)  # Home selects the first row of the restored search.
                    key(28)
                    opened("zeta-file.txt")
                    key(106, alt=True)
                    key(28)
                    opened("zeta-file.txt")

                    search("Archive")
                    containing_folder("Home")
                    key(28)
                    title("Archive")
                    key(105, alt=True)
                    title("Home")

                    # Recursive results with equal basenames take the full
                    # path. The first result is hidden by a .hidden file.
                    target = home / "Documents" / "needle.txt"
                    target.write_text("target")
                    (target.parent / ".hidden").write_text(target.name + "\n")
                    (home / "Downloads" / target.name).write_text("decoy")
                    sort_menu_row(10)  # Show hidden files
                    search(target.name)
                    containing_folder("Documents")
                    key(28)
                    opened("Documents/needle.txt")

                    # Change the shared scope in the destination. Back should
                    # still run the saved recursive search and restore focus.
                    sort_menu_row(9)  # Folders only
                    key(105, alt=True)
                    title("Home")
                    key(28)
                    opened("Documents/needle.txt")
                    key(106, alt=True)
                    title("Documents")
                    key(28)
                    opened("Documents/needle.txt")

                    target.unlink()
                    key(105, alt=True)
                    title("Home")
                    key(28)
                    assert not marker.exists(), "Back selected the other file with the same basename"
                    key(102)
                    key(28)
                    opened("Downloads/needle.txt")
                    key(106, alt=True)
                    title("Documents")
                    key(28)
                    assert not marker.exists(), "Forward selected an unrelated item"
                    (target.parent / ".hidden").unlink()
                    target.parent.rmdir()
                    key(105, alt=True)
                    key(106, alt=True)
                    title("Documents")
                    print("Files search action, containing folder selection, and Back/Forward passed.")
                    return

                if "--recent-history-only" in sys.argv:
                    # Keep this integration test independent of unrelated
                    # sidebar/window controls further down in this script.
                    write_recent(recent_old)
                    click(70, RECENT)
                    title("Recent")

                    # The selected entry is the newest one in this fixture.
                    click(250, 130, 273)
                    # Up wraps to Properties; Remove from History is just
                    # above it. Counting Downs would depend on whether this
                    # machine offers Open With for .bin files.
                    key(103)
                    key(103)
                    key(28)

                    wait_for(
                        lambda: recent_file.exists() and
                        recent_old.as_uri() not in recent_file.read_text() and
                        recent_new.as_uri() in recent_file.read_text(),
                        "Remove from History did not remove only the selected entry",
                    )
                    assert recent_old.is_file(), \
                        "Remove from History deleted the underlying file"
                    assert recent_new.is_file(), \
                        "Remove from History deleted an unrelated file"

                    # Re-enter Recent and open the surviving item. This
                    # verifies that the view refreshed after the mutation.
                    click(70, RECENT)
                    title("Recent")
                    key(102)
                    key(28)
                    opened("Work/z résumé.bin")
                    title("Recent")

                    # Clear History must also remove remote and missing URIs.
                    click(70, RECENT, 273)
                    key(108)  # Open in New Window.
                    key(108)  # Clear History.
                    key(28)
                    wait_for(
                        lambda: recent_file.exists() and
                        "href=" not in recent_file.read_text(),
                        "Clear History did not remove every XBEL entry",
                    )
                    assert "remote-host" not in recent_file.read_text(), \
                        "Clear History retained a remote entry"
                    assert recent_old.is_file() and recent_new.is_file(), \
                        "Clear History deleted an underlying file"
                    title("Recent")

                    print("PASS: Recent history removal, clearing, view refresh and file preservation")
                    return

                if "--single-click-only" in sys.argv:
                    import tomllib
                    from ipc_client import IPCClient
                    from ui_driver import UIDriver

                    with IPCClient(tmp) as ipc:
                        ui = UIDriver(ipc)

                        def move_local(x, y):
                            box = ipc.get_window_debug(win["id"])["client_box"]
                            ipc.move_cursor(box["x"] + x, box["y"] + y)

                        def cursor(x, y, expected):
                            move_local(x, y)
                            # Let the client handle enter/motion before accepting
                            # a cursor left by the Settings window.
                            time.sleep(.15)
                            wait_for(lambda: ipc.get_input_state()["cursor_name"] == expected,
                                     "Files cursor did not become " + expected)

                        def toggle(enabled):
                            ipc.open_control_center()
                            ui.wait_settled("control_center")
                            ui.click(ui.scroll_into_view("files_single_click_open"), panel="control_center")
                            wait_for(lambda: tomllib.loads(config.read_text()).get("compositor", {}).get(
                                "files_single_click_open") is enabled, "single-click setting did not save")
                            settings = next(w for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
                            ipc.close_window(settings["id"])
                            ui.wait_absent("control_center")
                            ipc.focus_window(win["id"])

                        def navigate_home():
                            key(38, ctrl=True)
                            text(str(home))
                            key(28)
                            title("Home")

                        for list_view in (False, True):
                            box = ipc.get_window_debug(win["id"])["client_box"]
                            click(box["width"] - ((144 if split_details else 134) if list_view else (190 if split_details else 170)), 20)
                            ix, iy = (252, 150) if list_view else (278, 146)
                            nx, ny = (330, 150) if list_view else (278, 190)
                            search("Archive")
                            cursor(ix, iy, "pointer")
                            cursor(nx, ny, "default")
                            click(nx, ny)
                            title("Home")
                            for modifier in (29, 42):  # Ctrl/Shift click selects.
                                ipc.key(modifier, True)
                                click(ix, iy)
                                ipc.key(modifier, False)
                                title("Home")
                            move_local(ix, iy)
                            ipc.pointer_button(272, True)
                            move_local(ix + 10, iy)
                            ipc.pointer_button(272, False)
                            title("Home")  # Dragging must not open the folder.
                            click(ix, iy)
                            title("Archive")
                            navigate_home()
                            search("alpha-file.txt")
                            cursor(ix, iy, "pointer")
                            click(nx, ny)
                            assert not marker.exists(), "clicking a name opened the file"
                            click(ix, iy)
                            opened("alpha-file.txt")
                            toggle(False)
                            cursor(ix, iy, "default")  # Live preference reaches the open client.
                            click(ix, iy)
                            assert not marker.exists(), "disabled single-click opened the file"
                            click(ix, iy)
                            opened("alpha-file.txt")
                            search("Archive")
                            click(ix, iy)
                            title("Home")
                            click(ix, iy)
                            title("Archive")
                            navigate_home()
                            search("Archive")
                            toggle(True)
                            cursor(ix, iy, "pointer")
                        # Reload under a stationary pointer, including removing the preference.
                        config.write_text('[compositor]\nfiles_single_click_open = false\n')
                        wait_for(lambda: ipc.get_input_state()["cursor_name"] == "default",
                                 "stationary pointer did not follow disabled single-click")
                        config.write_text("")
                        wait_for(lambda: ipc.get_input_state()["cursor_name"] == "pointer",
                                 "removing the preference did not restore default single-click")
                    print("PASS: icon-only single-click files/folders, hand cursors, selection, drag cancellation, Settings persistence and live reload in both views")
                    return

                if "--archive-only" in sys.argv:
                    archive_dir = tmp / "archive-check"
                    archive_dir.mkdir()
                    archive = archive_dir / "sample.zip"
                    with zipfile.ZipFile(archive, "w") as z:
                        z.writestr("/", "")
                        z.writestr("nested/item.txt", "archive member")
                        link = zipfile.ZipInfo("nested/link.txt")
                        link.create_system = 3
                        link.external_attr = 0o120777 << 16
                        z.writestr(link, "../nested/item.txt")
                    key(38, ctrl=True)
                    text(str(archive_dir))
                    key(28)
                    title("archive-check")
                    click(250, 130)
                    key(57)
                    title("sample.zip")
                    key(102)
                    key(28)
                    title("nested")
                    key(102)
                    key(28)
                    wait_for(marker.exists, "archive member did not open")
                    assert Path(marker.read_text()).read_text() == "archive member"
                    key(103, alt=True)
                    title("sample.zip")
                    key(103, alt=True)
                    title("archive-check")
                    click(250, 130, 273)
                    key(108)
                    key(108)
                    key(28)
                    wait_for(lambda: (archive_dir / "nested/item.txt").exists(), "Extract in place failed")
                    assert (archive_dir / "nested/item.txt").read_text() == "archive member"
                    wait_for(lambda: (archive_dir / "nested/link.txt").is_symlink(), "Archive link was not extracted")
                    assert os.readlink(archive_dir / "nested/link.txt") == "../nested/item.txt"
                    assert (archive_dir / "nested/link.txt").read_text() == "archive member"
                    print("PASS: ZIP root entry browsing, member opening and extraction with relative symlinks")
                    return

                # Both common evdev side-button pairs navigate on press only.
                for folder in ("Archive", "Documents"):
                    key(38, ctrl=True)  # Ctrl+L
                    text(str(home / folder))
                    key(28)
                    title(folder)
                action('move_cursor', {"x": win["x"] + 300, "y": win["y"] + 300})
                for button, folder in ((0x113, "Archive"), (0x114, "Documents"),
                                       (0x116, "Archive"), (0x115, "Documents")):
                    action('pointer_button', {"button": button, "pressed": True})
                    title(folder)
                    action('pointer_button', {"button": button, "pressed": False})
                    time.sleep(.1)
                    assert windows()[0]["title"] == folder + " — RediWM Files"
                # A modal editor must keep its current directory.
                key(49, ctrl=True)  # Ctrl+N: new folder
                for pressed in (True, False):
                    action('pointer_button', {"button": 0x113, "pressed": pressed})
                title("Documents")
                key(1)
                key(105, alt=True)
                key(105, alt=True)
                title("Home")

                # New windows use the clicked place and leave the current folder alone.
                open_place_window(DOCUMENTS, "Documents")
                open_place_window(HOME, "Home")
                open_place_window(RECENT, "Recent")
                open_place_window(TRASH, "Trash")

                # Trash below Home opens the local trash, even before its first use.
                click(70, TRASH)
                title("Trash")
                assert trash_files.is_dir(), "Trash shortcut did not create an empty location"
                click(70, HOME)
                title("Home")

                check_empty_trash_sidebar()

                # Recent below Trash uses shared history, newest opened first,
                # and opens real paths (including spaces and Unicode).
                click(70, RECENT)
                title("Recent")
                if "--places-only" in sys.argv and (preview := os.environ.get("REDIWM_FILES_PREVIEW")):
                    time.sleep(.3)
                    preview = Path(preview).resolve()
                    preview.unlink(missing_ok=True)
                    action('screenshot', {"path": str(preview)})
                key(102)  # Home: first item
                key(28)
                wait_for(lambda: marker.exists() and marker.read_text() == str(recent_new),
                         "Recent did not open the newest local file")
                marker.unlink()
                wait_for(lambda: "RediWM Files" in recent_file.read_text(),
                         "Files did not record the open in shared history")
                key(106, alt=True)  # Recent has no parent directory.
                title("Recent")
                key(38, ctrl=True)  # Ctrl+L, Enter keeps the virtual location.
                key(28)
                title("Recent")
                key(49, ctrl=True)  # Ctrl+N cannot create inside a virtual location.
                title("Recent")
                click(70, RECENT, 273)
                key(28)  # Open Recent in the current window.
                title("Recent")
                write_recent(recent_old)
                time.sleep(.3)
                key(102)
                key(28)
                wait_for(lambda: marker.exists() and marker.read_text() == str(recent_old),
                         "Recent did not refresh after an external history replacement")
                marker.unlink()

                # Remove from History forgets only the selected entry. It
                # must preserve other entries and never delete the file.
                click(250, 130, 273)
                key(103)  # Up wraps to Properties.
                key(103)  # Remove from History, whether or not Open With is offered.
                key(28)
                wait_for(
                    lambda: recent_file.exists() and
                    recent_old.as_uri() not in recent_file.read_text(),
                    "Remove from History did not remove the selected entry",
                )
                remaining_history = recent_file.read_text()
                assert recent_new.as_uri() in remaining_history, \
                    "Remove from History removed an unrelated entry"
                assert recent_old.is_file(), \
                    "Remove from History deleted the underlying file"
                assert recent_new.is_file(), \
                    "Remove from History deleted another underlying file"

                # Clear History removes every URI, including entries which
                # are remote or no longer exist locally.
                click(70, RECENT, 273)
                key(108)  # Open in New Window.
                key(108)  # Clear History.
                key(28)
                wait_for(
                    lambda: recent_file.exists() and
                    "href=" not in recent_file.read_text(),
                    "Clear History did not remove every XBEL entry",
                )
                cleared_history = recent_file.read_text()
                assert "remote-host" not in cleared_history, \
                    "Clear History retained a remote entry"
                assert recent_old.is_file() and recent_new.is_file(), \
                    "Clear History deleted underlying files"
                title("Recent")

                click(70, HOME)
                title("Home")

                # Toolbar New popup is actionable with the keyboard.
                click(NEW_X, 20)
                key(28)
                text("Toolbar Folder")
                key(28)
                wait_for(lambda: (home / "Toolbar Folder").is_dir(), "New menu failed")

                # The client repeats held keys itself, at the compositor's
                # repeat_info (default 25/s after 400 ms): 1.2 s is ~21 "a"s.
                click(NEW_X, 20)
                key(28)
                action('key', {"keycode": 30, "pressed": True})
                time.sleep(1.2)
                action('key', {"keycode": 30, "pressed": False})
                time.sleep(.2)
                key(28)
                repeated = wait_for(lambda: next((p.name for p in home.iterdir() if p.name.startswith("a") and set(p.name) == {"a"}), None),
                                    "held key did not make a folder")
                assert 8 <= len(repeated) <= 30, repeated
                # Keep Archive in the first cell even if the repeat-created
                # folder sorts before it and the deletion scan is still pending.
                search("Archive")
                (home / repeated).rmdir()

                # A right-click targets the clicked item, including rename.
                click(250, 130, 273)
                for _ in range(5):  # Open, containing folder, cut, copy, paste, Rename
                    key(108)
                key(28)
                text("Archive renamed")
                key(28)
                wait_for(lambda: (home / "Archive renamed").is_dir(), "context rename failed")
                assert not (home / "Archive").exists()
                key(1)  # Clear the local filter before testing empty space.

                # Empty-space menu near the edge must remain clickable after clamping.
                click(935, 500, 273)
                key(108)  # New File
                key(28)
                text("Context File.txt")
                key(28)
                wait_for(lambda: (home / "Context File.txt").is_file(), "background context menu failed")

                # Search is case-insensitive and Enter transfers focus to results.
                search("ARCHIVE")
                key(28)
                key(28)
                title("Archive renamed")
                key(105, alt=True)
                title("Home")

                # Sort by size, retaining the current query.
                search("-file.txt")
                key(28)
                sort_menu_row(2)  # Largest first
                key(102)
                key(28)
                opened("zeta-file.txt")

                # Switching to list changes hit testing as well as painting.
                click(LIST_X, 20)
                click(300, 180)  # Second 32px row below the pinned header
                key(28)
                opened("alpha-file.txt")

                # Folders-only filter yields no matches for this file query.
                sort_menu_row(9)  # Folders only
                key(102)
                key(28)
                assert not marker.exists(), "filtered file was still activatable"
                sort_menu_row(9)  # Folders only, off again
                key(102)
                key(28)
                opened("zeta-file.txt")

                # Restore a useful preview and show the file context menu.
                key(38, ctrl=True)  # Ctrl+L clears query and restores location mode.
                key(1)
                click(GRID_X, 20)  # Grid
                sort_menu_row(0)  # Name ascending
                key(102)
                time.sleep(.2)
                # Sidebar context menus target the clicked place without navigating first.
                click(70, DOCUMENTS, 273)  # Documents
                title("Home")
                key(28)  # Open
                title("Documents")
                click(70, DOCUMENTS, 273)
                key(103)
                key(103)
                key(28)  # Unlock Bookmarks
                click(70, DOCUMENTS, 273)
                for _ in range(4):
                    key(108)
                key(28)  # Remove from Places
                title("Documents")
                assert (home / "Documents").is_dir()
                bookmarks = tmp / "state/rediwm/files-places"
                wait_for(lambda: bookmarks.exists() and str(home / "Documents") not in bookmarks.read_text(),
                         "Removing Documents did not persist")
                click(70, DOCUMENTS)  # Downloads now occupies Documents' old row.
                title("Downloads")
                click(70, HOME, 273)
                key(103)  # Wrap to Properties.
                key(28)  # Properties opens a modal without navigating.
                title("Downloads")
                key(1)  # Close Properties before opening another menu.
                click(70, HOME, 273)
                key(28)
                title("Home")

                # The pane divider resizes independently of file selection and
                # stays within its minimum and half the client width.
                from PIL import Image

                def sidebar_shot():
                    shot = tmp / "sidebar.png"
                    shot.unlink(missing_ok=True)
                    action('screenshot', {"path": str(shot)})
                    box = request({"version": 1, "command": 'get_window_debug', "params": {"id": win["id"]}})["WindowDebug"]["client_box"]
                    with Image.open(shot) as full:
                        return full.convert("RGB").crop((box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"]))

                def pane_width_is(width):
                    image = sidebar_shot()
                    # The shared splitter paints one pixel when idle and
                    # two when engaged, immediately left of the boundary.
                    left = image.getpixel((width - 3, 120))
                    divider = image.getpixel((width - 1, 120))
                    right = image.getpixel((width, 120))
                    return divider != left and divider != right

                def drag_divider(start, end):
                    box = request({"version": 1, "command": 'get_window_debug', "params": {"id": win["id"]}})["WindowDebug"]["client_box"]
                    action('move_cursor', {"x": box["x"] + start, "y": box["y"] + 110})
                    action('pointer_button', {"button": 272, "pressed": True})
                    action('move_cursor', {"x": box["x"] + end, "y": box["y"] + 160})
                    action('pointer_button', {"button": 272, "pressed": False})

                drag_divider(208, 340)
                wait_for(lambda: pane_width_is(340), "sidebar did not grow with its divider")
                title("Home")
                click(LIST_X, 20)  # The same divider works in list view.
                drag_divider(340, 850)
                wait_for(lambda: pane_width_is(480), "sidebar exceeded half the window width")
                action('set_window_size', {"id": win["id"], "width": 600, "height": 540})
                wait_for(lambda: sidebar_shot().width == 600 and pane_width_is(300),
                         "sidebar did not clamp after the window shrank")
                action('set_window_size', {"id": win["id"], "width": 960, "height": 540})
                wait_for(lambda: sidebar_shot().width == 960 and pane_width_is(480),
                         "sidebar forgot its width after the window grew")
                drag_divider(480, 20)
                wait_for(lambda: pane_width_is(160), "sidebar shrank below its minimum")
                drag_divider(160, 208)
                wait_for(lambda: pane_width_is(208), "sidebar divider did not release")
                click(GRID_X, 20)  # Restore the grid for the remaining checks.
                click(70, DOCUMENTS)
                title("Downloads")
                click(70, HOME)
                title("Home")

                print("PASS: Files navigation, Recent, toolbar, Places and sidebar resizing", flush=True)
                if "--places-only" in sys.argv:
                    return

                # Git is on by default; --no-git skips this for a Files built
                # with -Dgit-integration=false.
                if git_enabled:
                    # Git View is a Details mode: a repository in the grid stays
                    # a grid until Details is chosen. Changes remain live across
                    # index updates and branch switches.
                    repo = home / "git-project"
                    repo.mkdir()
                    def git(*args):
                        return subprocess.check_output(
                            ["git", "-c", "user.name=Files Test", "-c", "user.email=files@example.invalid",
                             "-c", "commit.gpgsign=false", "-C", str(repo), *args],
                            env=dict(env, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null"),
                            stderr=subprocess.STDOUT)
                    git("init", "-b", "main")
                    (repo / "alpha.txt").write_text("original\nsecond\nthird\n")
                    (repo / "beta.txt").write_text("deleted")
                    git("add", ".")
                    git("commit", "-m", "initial")
                    git("checkout", "-b", "upstream")
                    git("commit", "--allow-empty", "-m", "upstream change")
                    git("checkout", "main")
                    git("branch", "--set-upstream-to=upstream")
                    git("commit", "--allow-empty", "-m", "local change")
                    (repo / "alpha.txt").write_text("modified\n" * 10)
                    git("add", "alpha.txt")
                    (repo / "alpha.txt").write_text("modified\n" * 28)
                    (repo / "beta.txt").unlink()
                    (repo / "gamma.txt").write_text("added")
                    git("add", "gamma.txt")
                    diff_ran = tmp / "repository-diff-helper-ran"
                    git("config", "diff.test.command", f"sh -c 'touch {diff_ran}'")
                    git("config", "diff.test.textconv", f"sh -c 'touch {diff_ran}'")
                    (repo / ".git/info/attributes").write_text("alpha.txt diff=test\n")
                    # Git view lists changed files flat, from any depth, below the others.
                    (repo / "zdir" / "inner").mkdir(parents=True)
                    (repo / "zdir" / "inner" / "omega.txt").write_text("nested")
                    key(38, ctrl=True)
                    text(str(repo))
                    key(28)
                    title("git-project")
                    time.sleep(.5)
                    # The Details split button: its body switches to Details,
                    # its chevron opens the View menu (File View, Git View).
                    def details_body():
                        click(git_shot().width - 48, 20)
                    def view_menu(row):
                        click(git_shot().width - 24, 20)
                        for _ in range(row):
                            key(108)
                        key(28)

                    from PIL import Image
                    def git_shot():
                        shot = tmp / "git.png"
                        shot.unlink(missing_ok=True)
                        action('screenshot', {"path": str(shot)})
                        box = request({"version": 1, "command": 'get_window_debug', "params": {"id": win["id"]}})["WindowDebug"]["client_box"]
                        with Image.open(shot) as full:
                            return full.convert("RGB").crop((box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"]))

                    # The Git card (collapsed by default) sits below Places;
                    # Documents was removed from Places above. Scrolled to the
                    # bottom, its last row is centered at y=496 and rows are
                    # 32 px apart (pinned in src/files/app_sidebar_tests.zig).
                    GIT_HEADER = 410
                    def git_row_y(rows, row):
                        return 496 - 32 * (rows - 1 - row)

                    def reveal_git_card():
                        # The Git card is the last sidebar section: scroll the
                        # sidebar to the bottom, where git_row_y measures from.
                        # A positive dy scrolls down (as in brave_input.py).
                        box = request({"version": 1, "command": 'get_window_debug', "params": {"id": win["id"]}})["WindowDebug"]["client_box"]
                        action('move_cursor', {"x": box["x"] + 100, "y": box["y"] + 300})
                        action('scroll', {"dx": 0, "dy": 1200})
                        time.sleep(.8)

                    def badges(offset=190):
                        image = git_shot()
                        # List cell ends at width-34; Git defaults to 164px.
                        x = image.width - offset
                        return [image.getpixel((x, 140 + row * 32)) for row in range(3)]

                    def changed_badges():
                        modified, deleted, added = badges()
                        return modified[1] > modified[0] + 12 and deleted[0] > deleted[1] + 12 and added[1] > added[0] + 12
                    details_body()
                    wait_for(changed_badges, "Git M/D/A badges did not appear")
                    click(70, GIT_HEADER)  # Expand the Git card.
                    # Both line-count colors appear beside M: staged and working
                    # changes combine into +28 -3, rather than double counting.
                    def count_pixels(image, row=0):
                        return image.crop((image.width - 160, 128 + row * 32,
                                           image.width - 40, 152 + row * 32)).tobytes()
                    raw = count_pixels(git_shot())
                    pixels = zip(raw[0::3], raw[1::3], raw[2::3])
                    assert any(g > r + 40 and g > b + 25 for r, g, b in pixels), "added-line count missing"
                    pixels = zip(raw[0::3], raw[1::3], raw[2::3])
                    assert any(r > g + 40 and r > b + 25 for r, g, b in pixels), "removed-line count missing"
                    assert not diff_ran.exists(), "line counts ran a repository's diff helper"
                    # Header divider moves the Git badge with it and never sorts.
                    image = git_shot()
                    box = request({"version": 1, "command": 'get_window_debug', "params": {"id": win["id"]}})["WindowDebug"]["client_box"]
                    divider = image.width - 198
                    action('move_cursor', {"x": box["x"] + divider, "y": box["y"] + 110})
                    action('pointer_button', {"button": 272, "pressed": True})
                    action('move_cursor', {"x": box["x"] + divider - 48, "y": box["y"] + 160})
                    action('pointer_button', {"button": 272, "pressed": False})
                    wait_for(lambda: (lambda p: p[1] > p[0] + 12)(git_shot().getpixel((image.width - 238, 140))),
                             "Name/Git divider did not resize the columns")
                    action('move_cursor', {"x": box["x"] + divider - 48, "y": box["y"] + 110})
                    action('pointer_button', {"button": 272, "pressed": True})
                    action('move_cursor', {"x": box["x"] + divider, "y": box["y"] + 110})
                    action('pointer_button', {"button": 272, "pressed": False})
                    wait_for(changed_badges, "Git columns did not resize back")
                    # Content edits refresh just the counts as well as the status.
                    counts_before = count_pixels(git_shot())
                    (repo / "alpha.txt").write_text("modified\n" * 29)
                    wait_for(lambda: count_pixels(git_shot()) != counts_before, "line counts did not refresh after editing")
                    (repo / "alpha.txt").write_text("modified\n" * 28)
                    wait_for(lambda: count_pixels(git_shot()) == counts_before, "line counts did not return after editing")
                    # No folder row precedes the files (they would push the badges down), and the
                    # nested file is the fourth row, labeled with its path from the folder.
                    def nested_row():
                        image = git_shot()
                        badge = image.getpixel((image.width - 190, 140 + 3 * 32))
                        return badge[1] > badge[0] + 12, image.crop((250, 140 + 3 * 32 - 12, 700, 140 + 3 * 32 + 12)).tobytes()
                    assert nested_row()[0], "nested changed file was not listed flat"
                    with_path = nested_row()[1]
                    def toggle_full_paths():
                        sort_menu_row(12)  # Show full paths (a repository's filter rows)
                    toggle_full_paths()
                    wait_for(lambda: nested_row()[1] != with_path, "Show full paths did not change the Name column")
                    toggle_full_paths()
                    wait_for(lambda: nested_row()[1] == with_path, "Show full paths did not return")
                    reveal_git_card()
                    image = git_shot()
                    # Git rows away from the pointer use the plain card surface: no
                    # red bar or highlight. Rows: the repository, main, upstream.
                    def near(a, b):
                        return max(abs(x - y) for x, y in zip(a, b)) < 8
                    row = git_row_y(3, 2)
                    assert near(image.getpixel((12, row)), image.getpixel((5, row))), "Git sidebar still has its red bar"
                    assert near(image.getpixel((170, row)), image.getpixel((5, row))), "Git sidebar still has its red highlight"
                    if preview := os.environ.get("REDIWM_FILES_GIT_PREVIEW"):
                        git_shot().save(preview)
                    # File View shows the repository as an ordinary folder and
                    # is remembered; Git View brings the Git column back.
                    prefs = tmp / "state/rediwm/files-view"
                    view_menu(0)
                    wait_for(lambda: prefs.read_bytes()[4] == 0, "File View was not chosen")
                    wait_for(lambda: all(max(pixel) - min(pixel) < 30 for pixel in badges(offset=90)),
                             "Git badges stayed in File View")
                    view_menu(1)
                    wait_for(lambda: prefs.read_bytes()[4] == 1, "Git View was not chosen")
                    wait_for(changed_badges, "Git badges did not return in Git View")
                    click(300, 170)  # Deleted beta.txt is retained but cannot open.
                    key(28)
                    assert not marker.exists(), "deleted tracked file was opened"
                    key(46, ctrl=True)
                    key(111)
                    key(1)
                    # Commit only changes metadata; alpha remains on disk unchanged.
                    git("add", "-A")
                    git("commit", "-m", "changes")
                    def clean_badges():
                        return all(max(pixel) - min(pixel) < 30 for pixel in badges()[:2])
                    wait_for(clean_badges, "Git index/commit did not refresh badges")
                    reveal_git_card()
                    before_branch = git_shot().crop((30, 300, 175, 510)).tobytes()
                    git("checkout", "-b", "feature")
                    wait_for(lambda: git_shot().crop((30, 300, 175, 510)).tobytes() != before_branch,
                             "branch switch did not refresh Git sidebar")
                    # Worktrees use a .git file, and subfolders inherit repository state.
                    worktree = home / "git-worktree"
                    git("worktree", "add", "-b", "linked", str(worktree))
                    (worktree / "nested").mkdir()
                    (worktree / "nested" / "untracked.txt").write_text("new")
                    key(38, ctrl=True)
                    text(str(worktree / "nested"))
                    key(28)
                    title("nested")
                    # A folder's view is its own (subfolders do not inherit
                    # it), so this new folder opens in the default grid; Git
                    # View, with its column, is a Details mode.
                    details_body()
                    wait_for(lambda: (lambda pixel: pixel[1] > pixel[0] + 12)(badges()[0]),
                             "worktree subfolder did not show untracked status")
                    reveal_git_card()
                    # Rows: the repository, then feature, linked, main, upstream.
                    click(75, git_row_y(5, 0))  # The repository row opens the worktree root.
                    title("git-worktree")
                    # The expanded card lists every branch and a branch row
                    # switches to it; New Branch is the New menu's last row.
                    def worktree_branch():
                        return subprocess.check_output(
                            ["git", "-C", str(worktree), "branch", "--show-current"],
                            env=dict(env, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")).decode().strip()
                    assert worktree_branch() == "linked"
                    click(NEW_X, 20)  # New
                    key(103)  # Up wraps to the last row: New Branch…
                    key(28)
                    text("topic")
                    key(28)
                    wait_for(lambda: worktree_branch() == "topic", "New branch row did not create and switch")
                    reveal_git_card()
                    # The repository, then feature, linked, main, topic, upstream.
                    click(75, git_row_y(6, 2))
                    wait_for(lambda: worktree_branch() == "linked", "branch row did not switch branches")
                    # A folder from an archive or a USB stick brings its .git/config
                    # along: opening it must not run the filter that config names.
                    foreign = home / "foreign-repo"
                    foreign.mkdir()
                    ran = tmp / "foreign-filter-ran"
                    def foreign_git(*args):
                        subprocess.check_output(
                            ["git", "-c", "user.name=Files Test", "-c", "user.email=files@example.invalid",
                             "-c", "commit.gpgsign=false", "-C", str(foreign), *args],
                            env=dict(env, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null"),
                            stderr=subprocess.STDOUT)
                    foreign_git("init", "-b", "main")
                    (foreign / "notes.txt").write_text("tracked")
                    foreign_git("add", ".")
                    foreign_git("commit", "-m", "initial")
                    (foreign / ".gitattributes").write_text("* filter=x\n")
                    foreign_git("config", "filter.x.clean", f"sh -c 'touch {ran}; cat'")
                    time.sleep(1.1)
                    (foreign / "notes.txt").touch()  # Stat-dirty: status would compare contents.
                    key(38, ctrl=True)
                    text(str(foreign))
                    key(28)
                    title("foreign-repo")
                    wait_for(lambda: "not showing Git status for" in (tmp / "rediwm-files.log").read_text(),
                             "Files did not refuse the repository's own filter")
                    time.sleep(.5)
                    assert not ran.exists(), "opening a folder ran its repository's filter command"
                    key(38, ctrl=True)
                    text(str(home))
                    key(28)
                    title("Home")
                    time.sleep(.3)
                    # Leaving Git restores the user's grid preference.
                    assert (tmp / "state/rediwm/files-view").read_bytes()[1] == 0
                    click(250, 130)
                    key(28)
                    title("Archive renamed")
                    key(105, alt=True)
                    title("Home")
                    print("Git badges, deleted rows, live commits/branches, worktrees and view restoration passed.")

                else:
                    print("SKIP: Git integration (--no-git)")

                # Archive browsing shares Files navigation, without unpacking on entry.
                archive_dir = tmp / "archive-check"
                archive_dir.mkdir()
                destination = tmp / "extracted"
                destination.mkdir()
                archive = archive_dir / "sample.zip"
                with zipfile.ZipFile(archive, "w") as z:
                    z.writestr("/", "")  # Some ZIP creators include an explicit root directory.
                    z.writestr("nested/item.txt", "archive member")
                    z.writestr("top.txt", "top level")
                key(38, ctrl=True)
                text(str(archive_dir))
                key(28)
                title("archive-check")
                time.sleep(.3)
                click(250, 130)
                key(57)  # Space browses the archive.
                title("sample.zip")
                time.sleep(.3)
                assert list(archive_dir.iterdir()) == [archive], "browsing extracted the archive"
                key(102)  # Home, then Enter opens the implicit nested folder.
                key(28)
                title("nested")
                time.sleep(.3)
                key(102)
                key(28)  # Open just one member through the existing opener.
                wait_for(marker.exists, "archive member did not open")
                member_path = Path(marker.read_text())
                assert member_path.read_text() == "archive member"
                assert not (member_path.parent.parent / "top.txt").exists()
                marker.unlink()
                key(49, ctrl=True)  # Read-only: New, Rename and Delete do nothing.
                key(60)
                key(111)
                key(103, alt=True)
                title("sample.zip")
                key(103, alt=True)
                title("archive-check")
                key(105, alt=True)
                title("sample.zip")
                key(106, alt=True)
                title("archive-check")
                time.sleep(.3)
                click(250, 130)
                click(250, 130)
                title("sample.zip")
                key(103, alt=True)
                title("archive-check")
                time.sleep(.3)

                # Extract to uses the real folder chooser, and its result starts the job.
                click(250, 130, 273)
                for _ in range(3):
                    key(108)
                key(28)
                def picker():
                    return next((w for w in request({'version': 1, 'command': 'windows'}).get("Windows", [])
                                 if w["app_id"] == "rediwm-file-chooser"), None)
                choice = wait_for(picker, "extraction folder picker did not open")
                action('focus_window', {"id": choice["id"]})
                key(1)
                wait_for(lambda: picker() is None, "folder picker did not cancel")
                assert list(destination.iterdir()) == []
                action('focus_window', {"id": win["id"]})
                click(250, 130, 273)
                for _ in range(3):
                    key(108)
                key(28)
                choice = wait_for(picker, "folder picker did not reopen")
                action('focus_window', {"id": choice["id"]})
                key(38, ctrl=True)
                text(str(destination))
                key(28)
                time.sleep(.3)
                key(15)  # File view -> filename; Enter accepts the current folder.
                key(28)
                wait_for(lambda: (destination / "nested/item.txt").exists(), "Extract to failed")
                assert (destination / "top.txt").read_text() == "top level"
                action('focus_window', {"id": win["id"]})
                click(250, 130, 273)
                key(108)
                key(108)
                key(28)
                wait_for(lambda: (archive_dir / "nested/item.txt").exists(), "Extract in place failed")
                assert archive.exists()
                print("Archive browsing, member opening, read-only navigation and both extraction actions passed.")

                if preview := os.environ.get("REDIWM_FILES_PREVIEW"):
                    click(250, 130, 273)
                    preview = Path(preview)
                    preview.unlink(missing_ok=True)
                    action('screenshot', {"path": str(preview)})
                    from PIL import Image
                    with Image.open(preview) as image:
                        image.crop((win["x"], win["y"], win["x"] + win["width"],
                                    win["y"] + win["height"])).save(preview)
                print("Toolbar creation, context menus, search, sorting, filtering and list hit testing passed.")
        except Exception:
            for log in tmp.glob("*.log"):
                print(log.read_text()[-5000:])
            raise
        finally:
            for p in reversed(processes):
                if p.poll() is None:
                    p.terminate()
                    p.wait(timeout=5)


if __name__ == "__main__":
    run()
