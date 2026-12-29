#!/usr/bin/env python3
"""MIME icons, app-icon fallback and real GIO opening with private associations."""
from wayland_test_socket import wayland_display_name
import os
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from PIL import Image, ImageChops

from files_browser import wait_for
from ui_driver import UIDriver, ClientTargetError
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process

ROOT = Path(__file__).resolve().parents[1]


def appimage_fixture(tmp):
    """A real ELF with an appended SquashFS, never executed during registration."""
    folder = tmp / 'portable'
    folder.mkdir()
    appdir = tmp / 'appdir'
    appdir.mkdir()
    (appdir / 'portable.desktop').write_text(
        '[Desktop Entry]\nType=Application\nName=Portable Hub\nName[en_NZ]=Portable Hub NZ\n'
        'Comment[de]=Alles\\san einem Ort\nKeywords[de]=Apps\\;Spiele;Werkzeuge;\n'
        'Exec="AppRun" --fixture %U\nIcon=portable\nTerminal=false\n'
        'Categories=Development;\nMimeType=x-scheme-handler/rediwm-appimage-test;x-scheme-handler/rediwm-existing-test;application/x-rediwm-specific;\n'
        'TryExec=/nonexistent/appimage\nPath=/nonexistent/appdir\nDBusActivatable=true\n'
        'Actions=unsafe;\n[Desktop Action unsafe]\nName=Unsafe\nExec=/usr/bin/false\n')
    icon = appdir / 'usr/share/icons/portable.png'
    icon.parent.mkdir(parents=True)
    Image.new('RGBA', (32, 32), (36, 120, 220, 255)).save(icon)
    (appdir / '.DirIcon').symlink_to('usr/share/icons/portable.png')
    squash = tmp / 'appimage.squashfs'
    subprocess.run(['mksquashfs', str(appdir), str(squash), '-noappend', '-no-progress',
                    '-processors', '1'], check=True, capture_output=True)
    marker = tmp / 'appimage-opened'
    source = tmp / 'appimage.c'
    source.write_text('#include <stdio.h>\nint main(int argc, char **argv) {\n'
        f'FILE *f = fopen({json.dumps(str(marker))}, "w"); if (!f) return 1;\n'
        'for (int i = 1; i < argc; ++i) fprintf(f, "%s\\n", argv[i]); fclose(f); return 0; }\n')
    # Exercise both Desktop Entry escaping layers, field-code escaping, and
    # argv passing without letting shell punctuation become a shell command.
    image = folder / 'Hub $`"\\100%.AppImage'
    subprocess.run(['cc', str(source), '-o', str(image)], check=True, capture_output=True)
    elf = bytearray(image.read_bytes())
    elf[8:11] = b'AI\x02'
    image.write_bytes(elf + squash.read_bytes())
    image.chmod(0o600)
    return folder, image, marker, icon.read_bytes()


def check_appimage(ipc, key, ui, win, portable, appimage, appimage_marker, appimage_icon, apps, data, config, env):
    # The AppImage's third context action integrates it without
    # executing it. All registrations remain in the private XDG dirs.
    ipc.action('key', {"keycode": 29, "pressed": True})
    key(38)  # Ctrl+L
    ipc.action('key', {"keycode": 29, "pressed": False})
    ipc.type_text(str(portable))
    key(28)
    wait_for(lambda: any(w['title'] == 'portable — RediWM Files' for w in ipc.get_windows()),
             'AppImage folder did not open')
    time.sleep(.3)

    def add_appimage():
        # The AppImage's third context action integrates it without
        # executing it; the row is chosen by action id.
        ui.client_click(win, {"entry": {"name": appimage.name}}, button=0x111)
        ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                       what="the AppImage context menu")
        ui.client_click(win, {"menu": "add_application"})

    add_appimage()
    registered = lambda: list(apps.glob('rediwm-appimage-*.desktop'))
    wait_for(lambda: len(registered()) == 1, 'Add to applications did not create a launcher')
    entry = registered()[0]
    text = entry.read_text()
    assert 'Name=Portable Hub\n' in text and 'Name[en_NZ]=Portable Hub NZ\n' in text, text
    assert 'Comment[de]=Alles\\san einem Ort\n' in text, text
    assert 'Keywords[de]=Apps\\;Spiele;Werkzeuge;\n' in text, text
    for unsafe in ('TryExec=', 'Path=', 'DBusActivatable=', 'Actions=', '[Desktop Action'):
        assert unsafe not in text, text
    assert not appimage_marker.exists(), 'registration executed the AppImage'
    assert appimage.stat().st_mode & 0o777 == 0o700
    installed_icon = next((data / 'icons').rglob('rediwm-appimage-*.png'))
    assert installed_icon.read_bytes() == appimage_icon
    uri = 'rediwm-appimage-test://login?code=private%20callback&state=a-b'
    def callback_registered():
        result = subprocess.run(['gio', 'mime', 'x-scheme-handler/rediwm-appimage-test'],
                                env=env, capture_output=True, text=True)
        return entry.name in result.stdout
    wait_for(callback_registered, 'AppImage URL handler was not registered')
    subprocess.run(['gio', 'open', uri], env=env, check=True, capture_output=True)
    wait_for(appimage_marker.exists, 'browser callback did not launch the registered AppImage')
    assert appimage_marker.read_text() == '--fixture\n' + uri + '\n'
    assert 'application/x-rediwm-specific=openscad.desktop;' in (config / 'mimeapps.list').read_text()
    existing = subprocess.run(['gio', 'mime', 'x-scheme-handler/rediwm-existing-test'], env=env,
                              check=True, capture_output=True, text=True)
    assert 'Default application for' in existing.stdout and 'existing-link.desktop' in existing.stdout.splitlines()[0], existing.stdout
    appimage_marker.unlink()
    time.sleep(.3)
    add_appimage()
    time.sleep(.5)
    assert len(registered()) == 1 and entry.read_text() == text, 'repeated Add duplicated the launcher'
    assert not appimage_marker.exists()
    ui.client_click(win, {"entry": {"name": appimage.name}}, button=0x111)
    ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                   what="the AppImage context menu")
    ui.client_click(win, {"menu": "run"})
    wait_for(appimage_marker.exists, 'default context action did not run the AppImage')
    assert appimage_marker.read_text() == ''
    appimage_marker.unlink()
    ui.client_click(win, {"entry": {"name": appimage.name}})
    time.sleep(.1)
    assert not appimage_marker.exists(), 'single click ran the executable AppImage'
    ui.client_double_click(win, {"entry": {"name": appimage.name}})
    wait_for(appimage_marker.exists, 'double-click did not run the executable AppImage')
    assert appimage_marker.read_text() == ''
    appimage_marker.unlink()
    # The start menu's live catalog and its own Exec parser must see the
    # new launcher too, including the same punctuation-heavy image path.
    def launch_from_catalog():
        try:
            ipc.launch(entry.name)
        except IPCError as error:
            if 'UnknownDesktopId' in str(error):
                return False
            raise
        return True
    wait_for(launch_from_catalog, 'the application catalog did not discover the AppImage')
    wait_for(appimage_marker.exists, 'the start menu launcher did not run the AppImage')
    assert appimage_marker.read_text() == '--fixture\n'
    appimage_marker.unlink()

    scripts = portable.parent / 'scripts'
    scripts.mkdir()
    script = scripts / 'script with spaces.sh'
    script.write_text('#!/bin/sh\npwd > script-ran\n')
    script.chmod(0o600)
    ran = scripts / 'script-ran'
    opened = portable.parent / 'opened'
    opened.unlink(missing_ok=True)
    ipc.action('key', {'keycode': 29, 'pressed': True})
    key(38)  # Ctrl+L
    ipc.action('key', {'keycode': 29, 'pressed': False})
    ipc.type_text(str(scripts))
    key(28)
    wait_for(lambda: any(w['title'] == 'scripts — RediWM Files' for w in ipc.get_windows()),
             'script folder did not open')
    time.sleep(.3)
    ui.client_click(win, {"entry": {"name": script.name}}, button=0x111)
    ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                   what="the script context menu")
    ui.client_click(win, {"menu": "open"})
    wait_for(lambda: opened.exists() and opened.read_text() == 'openscad\n' + str(script),
             'non-executable script did not open with its MIME default')
    assert not ran.exists()
    script.chmod(0o700)
    key(63)  # F5
    time.sleep(.3)
    opened.unlink()
    ui.client_double_click(win, {"entry": {"name": script.name}})
    wait_for(lambda: opened.exists() and opened.read_text() == 'openscad\n' + str(script),
             'double-click did not open the executable shell script with its MIME default')
    assert not ran.exists()
    ui.client_click(win, {"entry": {"name": script.name}}, button=0x111)
    ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                   what="the script context menu")
    ui.client_click(win, {"menu": "run"})
    wait_for(lambda: ran.exists() and ran.read_text().strip() == str(scripts),
             'default context action did not run the script in its directory')


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-files-associations-") as directory:
        tmp = Path(directory)
        open_with_only = "--open-with-only" in sys.argv
        unknown_type_only = "--unknown-type-only" in sys.argv
        if not (open_with_only or unknown_type_only):
            portable, appimage, appimage_marker, appimage_icon = appimage_fixture(tmp)
        data, config, home = tmp / "data", tmp / "config", tmp / "home"
        apps = data / "applications"
        mime = data / "mime"
        icons = data / "icons/hicolor"
        for path in (apps, mime / "packages", icons / "48x48/apps", config, home):
            path.mkdir(parents=True, exist_ok=True)
        (icons / "index.theme").write_text('[Icon Theme]\nName=Test\nDirectories=48x48/apps\n'
                                          '[48x48/apps]\nSize=48\nType=Fixed\nContext=Applications\n')
        colors = {"openscad": "#ff0000", "specific-file": "#0000ff", "override-app": "#ff00ff", "application-x-generic": "#00ff00"}
        for name, color in colors.items():
            (icons / f"48x48/apps/{name}.svg").write_text(
                '<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48">'
                f'<rect width="48" height="48" fill="{color}"/></svg>')
        types = [("application/x-openscad", "scad", None),
                 ("application/x-rediwm-specific", "specific", "specific-file"),
                 ("application/x-rediwm-override", "override", None),
                 ("application/x-rediwm-noicon", "noicon", None),
                 ("application/pdf", "pdf", None),
                 ("video/mp4", "mp4", None),
                 ("text/x-shellscript", "sh", None)]
        xml = '<mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">'
        for mime_type, extension, icon in types:
            xml += f'<mime-type type="{mime_type}"><comment>Test model</comment><glob pattern="*.{extension}" weight="80"/>'
            if icon:
                xml += f'<icon name="{icon}"/>'
            xml += '</mime-type>'
        (mime / "packages/test.xml").write_text(xml + '</mime-info>')
        marker = tmp / "opened"
        launcher = tmp / "record-open"
        launcher.write_text('#!/usr/bin/python3\nimport pathlib,sys\npathlib.Path(' + repr(str(marker)) + ').write_text(sys.argv[1]+"\\n"+sys.argv[2])\n')
        launcher.chmod(0o755)
        for app, icon in (("openscad", "openscad"), ("override", "override-app"),
                          ("missing", "no-such-app-icon-rediwm"), ("celluloid", "override-app"),
                          ("thunar", "no-such-app-icon-rediwm")):
            (apps / f"{app}.desktop").write_text('[Desktop Entry]\nType=Application\n'
                f'Name={app}\nIcon={icon}\nExec={launcher} {app} %f\nTerminal=false\n'
                'MimeType=' + ';'.join(t[0] for t in types) +
                (';x-scheme-handler/file;\n' if app == 'thunar' else ';\n'))
        (apps / "alternate.desktop").write_text('[Desktop Entry]\nType=Application\n'
            f'Name=Alternate Editor\nIcon=override-app\nExec={launcher} alternate %f\nTerminal=false\n')
        for i in range(12):
            (apps / f"extra-{i}.desktop").write_text('[Desktop Entry]\nType=Application\n'
                f'Name=Z Extra {i:02d}\nExec={launcher} extra-{i} %f\nTerminal=false\n')
        (apps / 'existing-link.desktop').write_text('[Desktop Entry]\nType=Application\n'
            'Name=Existing link handler\nExec=/usr/bin/true %U\nMimeType=x-scheme-handler/rediwm-existing-test;\n')
        defaults = ["openscad", "openscad", "override", "missing", "", "celluloid", "openscad"]
        (config / "mimeapps.list").write_text('[Default Applications]\n' + ''.join(
            f'{t[0]}={app}.desktop;\n' for t, app in zip(types, defaults) if app) +
            'x-scheme-handler/file=thunar.desktop;\nx-scheme-handler/rediwm-existing-test=existing-link.desktop;\n')
        for name in ("a model #.scad", "b.specific", "c.override", "d.noicon"):
            (home / name).write_text('cube([1, 2, 3]);\n')
        if unknown_type_only:
            (home / "towatch").write_text(
                "https://www.youtube.com/watch?v=example\n"
            )
        env = dict(os.environ, HOME=str(home), XDG_DATA_HOME=str(data), XDG_DATA_DIRS=str(data),
                   XDG_CONFIG_HOME=str(config), XDG_CONFIG_DIRS=str(config), XDG_STATE_HOME=str(tmp / "state"),
                   XDG_CURRENT_DESKTOP="RediWM", BROWSER="/usr/bin/false", REDIWM_ICON_THEME="hicolor",
                   XDG_RUNTIME_DIR=str(tmp), REDIWM_CONFIG=str(tmp / "rediwm-config.toml"),
                   WLR_BACKENDS="headless", REDIWM_FILES_DEVICES="0", WLR_RENDERER="gles2", WLR_HEADLESS_OUTPUTS="1", REDIWM_SCALE="1",
                   DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus",
                   DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent-rediwm-associations")
        for key in ("WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY", "REDIWM_SOCKET", "WAYLAND_DEBUG"):
            env.pop(key, None)
        subprocess.run(["update-mime-database", str(mime)], env=env, check=True, capture_output=True)
        subprocess.run(["update-desktop-database", str(apps)], env=env, check=True)
        comp, log = spawn_compositor(tmp, config_content='[compositor]\nxwayland = false\n', env_extra=env)
        client = None
        try:
            with IPCClient(tmp).connect() as ipc:
                ui = UIDriver(ipc)
                display = wayland_display_name(tmp)
                with (tmp / "files.log").open("w") as out:
                    client = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(home)],
                        env=dict(env, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display,
                                 REDIWM_CONFIG=str(tmp / "rediwm-config.toml")), stdout=out, stderr=out)
                win = wait_for(lambda: next((w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"), None), "Files did not map")
                ipc.action('set_window_size', {"id": win["id"], "width": 960, "height": 540})
                ipc.action('move_window_to', {"id": win["id"], "x": 10, "y": 10})
                ipc.focus_window(win["id"])
                ipc.wait_for('window_geometry_settled', window_id=win['id'])
                box = ipc.get_window_debug(win["id"])["client_box"]
                def key(code):
                    for pressed in (True, False):
                        ipc.action('key', {"keycode": code, "pressed": pressed})
                def menu_key():
                    # The keyboard context menu is Shift+F10; the Menu key
                    # itself is not in the compositor's keymap.
                    ipc.action('key', {"keycode": 42, "pressed": True})
                    key(68)
                    ipc.action('key', {"keycode": 42, "pressed": False})

                if unknown_type_only:
                    towatch = home / "towatch"
                    marker.unlink(missing_ok=True)
                    ui.client_double_click(win, {"entry": {"name": "towatch"}})
                    time.sleep(.2)
                    key(103)  # Up: Existing link handler -> celluloid.
                    key(103)  # Up: celluloid -> Alternate Editor.
                    key(28)   # Open Alternate Editor.
                    wait_for(
                        lambda: marker.exists(),
                        "unknown-type Open With did not launch Alternate Editor",
                    )
                    assert marker.read_text() == "alternate\n" + str(towatch)
                    print("PASS: unknown-type double-click opens Alternate Editor")
                    return
                if not open_with_only and "--appimage-only" in sys.argv:
                    check_appimage(ipc, key, ui, win, portable, appimage, appimage_marker, appimage_icon, apps, data, config, env)
                    print("PASS: AppImage context action, metadata, defaults, idempotence, browser callback and catalog launch")
                    return
                def picker():
                    key(102)  # Home selects the first file.
                    menu_key()  # Open its context menu.
                    key(108)  # Open With is exactly one row below Open.
                    key(28)
                    time.sleep(.15)

                def all_apps():
                    key(15)  # Search to results.
                    key(15)  # Results to Choose another app.
                    key(28)


                def check_picker_search():
                    marker.unlink(missing_ok=True)
                    picker()
                    key(45)  # Query with no results.
                    key(1)  # Clear the query while keeping the picker open.
                    key(28)
                    wait_for(marker.exists, "Escape closed the picker before clearing the search")
                    assert marker.read_text() == 'openscad\n' + str(home / 'a model #.scad')
                    marker.unlink()

                    # Edit a query from the initially focused field. Alternate
                    # Editor appears only after switching to all apps.
                    picker()
                    key(45)
                    ipc.action('key', {"keycode": 29, "pressed": True})
                    key(30)  # Ctrl+A.
                    ipc.action('key', {"keycode": 29, "pressed": False})
                    for code in (30, 38, 20, 45, 14, 102, 111):  # altx, Backspace, Home, Delete.
                        key(code)
                    ipc.action('key', {"keycode": 42, "pressed": True})
                    key(30)  # Replace the first letter with uppercase A.
                    ipc.action('key', {"keycode": 42, "pressed": False})
                    key(28)
                    time.sleep(.2)
                    assert not marker.exists(), "an empty recommended result launched an application"
                    all_apps()
                    key(28)
                    wait_for(marker.exists, "Open With did not launch the chosen application")
                    assert marker.read_text() == 'alternate\n' + str(home / 'a model #.scad')
                    assert 'application/x-openscad=openscad.desktop;' in (config / 'mimeapps.list').read_text()

                    # Other apps remain reachable beyond the visible rows.
                    marker.unlink()
                    picker()
                    all_apps()
                    key(107)  # End scrolls to the last installed app.
                    key(28)
                    wait_for(marker.exists, "last application was not reachable")
                    assert marker.read_text() == 'extra-11\n' + str(home / 'a model #.scad')

                    # Save a default through the same picker, then ordinary Open
                    # must use it, including correct escaping of the file path.
                    marker.unlink()
                    picker()
                    for code in (30, 38, 20, 18, 19, 49, 30, 20, 18, 52):  # alternate. matches the desktop ID.
                        key(code)
                    all_apps()
                    key(15)
                    key(15)  # Remember checkbox.
                    key(57)
                    key(15)  # Cancel.
                    key(15)  # Open.
                    key(28)
                    wait_for(marker.exists, "remembered application was not launched")
                    assert marker.read_text() == 'alternate\n' + str(home / 'a model #.scad')
                    wait_for(lambda: 'application/x-openscad=alternate.desktop;' in (config / 'mimeapps.list').read_text(),
                             "Open With did not save the default")
                    marker.unlink()
                    time.sleep(.3)  # Wait for the directory refresh following Open.
                    key(102)
                    key(28)
                    wait_for(marker.exists, "ordinary Open ignored the chosen default")
                    assert marker.read_text() == 'alternate\n' + str(home / 'a model #.scad')

                if open_with_only:
                    check_picker_search()
                    print("PASS: Open With search, launch and default persistence")
                    return

                screenshot = tmp / "icons.png"
                # The icon glyph's centre sits at a fixed offset inside the
                # card; the card itself is the entry's published rect, so
                # the probe follows layout changes.
                icon_offset = (50, 44)
                expected = {
                    "a model #.scad": (255, 0, 0),
                    "b.specific": (0, 0, 255),
                    "c.override": (255, 0, 255),
                    "d.noicon": (0, 255, 0),
                }
                def correct_icons():
                    screenshot.unlink(missing_ok=True)
                    ipc.screenshot(path=str(screenshot))
                    snap = ui.client_snapshot(win)
                    with Image.open(screenshot) as image:
                        pixels = image.convert("RGB")
                        entries = {entry["name"]: entry["rect"] for entry in snap["entries"]}
                        return all(name in entries and pixels.getpixel((
                            int(box["x"] + entries[name]["x"] + icon_offset[0]),
                            int(box["y"] + entries[name]["y"] + icon_offset[1]),
                        )) == color for name, color in expected.items())
                if "--properties-only" not in sys.argv:
                    wait_for(correct_icons, "MIME/app/fallback icon pixels differ")
                    # Real GIO opening must honor the same association, including %f
                    # argument handling for spaces and punctuation in the filename.
                    for name, app in (("a model #.scad", "openscad"), ("c.override", "override")):
                        marker.unlink(missing_ok=True)
                        ui.client_click(win, {"entry": {"name": name}})
                        for pressed in (True, False):
                            ipc.action('key', {"keycode": 28, "pressed": pressed})
                        wait_for(lambda: marker.exists(), "associated application was not launched")
                        assert marker.read_text() == app + '\n' + str(home / name), marker.read_text()
                def drag_dialog(dx, dy):
                    # The open modal's title band, resolved by identity; the
                    # drag delta is the subject, so the card must follow it.
                    band = ui.client_locate(win, {"dialog": "title"})
                    x, y = ui.client_point(win, band)
                    path = tmp / "dialog-drag.png"
                    path.unlink(missing_ok=True)
                    ipc.screenshot(path=str(path))
                    with Image.open(path) as image:
                        region = (int(x - 10), int(y - 5), int(x + 110), int(y + 15))
                        before = image.convert("RGB").crop(region)
                    ipc.move_cursor(int(x), int(y))
                    ipc.action('pointer_button', {"button": 272, "pressed": True})
                    ipc.move_cursor(int(x + dx), int(y + dy))
                    ipc.action('pointer_button', {"button": 272, "pressed": False})
                    time.sleep(.2)
                    path.unlink(missing_ok=True)
                    ipc.screenshot(path=str(path))
                    with Image.open(path) as image:
                        after = image.convert("RGB").crop((region[0] + dx, region[1] + dy,
                                                            region[2] + dx, region[3] + dy))
                    assert ImageChops.difference(before, after).getbbox() is None, "dialog titlebar did not move"

                # Properties is the last context action; its permission cells
                # change only the chosen bit, and Alt+Enter opens the same card.
                target = home / 'a model #.scad'
                target.chmod(0o640)
                ui.client_click(win, {"entry": {"name": target.name}}, button=0x111)
                ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                               what="the file context menu")
                ui.client_click(win, {"menu": "properties"})
                ui.wait_client(win, lambda s: (s.get("dialog") or {}).get("kind") == "properties",
                               what="the Properties card")
                time.sleep(.2)
                preview = os.environ.get("REDIWM_PROPERTIES_PREVIEW")
                if preview:
                    Path(preview).unlink(missing_ok=True)
                    ipc.screenshot(path=preview)
                # Moving the card must also move its permission hit targets.
                drag_dialog(70, 0)
                ui.client_click(win, {"dialog": "owner_execute"})
                wait_for(lambda: target.stat().st_mode & 0o777 == 0o740,
                         "Properties did not toggle owner execute")
                ui.client_click(win, {"dialog": "owner_execute"})
                wait_for(lambda: target.stat().st_mode & 0o777 == 0o640,
                         "Properties changed unrelated permission bits")
                ui.client_click(win, {"dialog": "close"})  # Uses the moved position.
                time.sleep(.2)
                ui.client_click(win, {"entry": {"name": target.name}})
                ipc.action('key', {"keycode": 56, "pressed": True})
                key(28)
                ipc.action('key', {"keycode": 56, "pressed": False})
                time.sleep(.2)  # Wait for the asynchronous Properties reply.
                key(15)  # Open.
                key(15)  # Owner Read.
                key(15)  # Group Read.
                key(15)  # Others Read.
                key(57)
                wait_for(lambda: target.stat().st_mode & 0o777 == 0o644,
                         "Alt+Enter or keyboard permission navigation failed")
                # A renamed/replaced path must not redirect a permission edit.
                original = home / 'original.scad'
                target.rename(original)
                target.write_text('replacement')
                target.chmod(0o600)
                key(57)
                wait_for(lambda: original.stat().st_mode & 0o777 == 0o640,
                         "Properties lost the original inode after replacement")
                assert target.stat().st_mode & 0o777 == 0o600
                target.unlink()
                original.rename(target)
                key(1)
                time.sleep(.2)
                # The bottom row remains keyboard accessible at minimum size.
                ui.client_click(win, {"entry": {"name": target.name}}, button=0x111)
                ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                               what="the file context menu")
                ui.client_click(win, {"menu": "properties"})
                ipc.action('set_window_size', {"id": win["id"], "width": 360, "height": 280})
                time.sleep(.3)
                for _ in range(10):
                    key(15)  # Others Execute, scrolled into view.
                key(57)
                wait_for(lambda: target.stat().st_mode & 0o777 == 0o641,
                         "compact Properties lost its keyboard targets")
                key(57)
                wait_for(lambda: target.stat().st_mode & 0o777 == 0o640,
                         "compact Properties did not clear Others Execute")
                key(1)
                ipc.action('set_window_size', {"id": win["id"], "width": 960, "height": 540})
                time.sleep(.3)
                box = ipc.get_window_debug(win["id"])["client_box"]

                # The same card opens for both selected files. A mixed bit
                # enables everywhere, and the next press disables everywhere.
                second = home / "b.specific"
                target.chmod(0o1640)
                second.chmod(0o740)
                ui.client_click(win, {"entry": {"name": target.name}})
                ipc.action('key', {"keycode": 29, "pressed": True})
                ui.client_click(win, {"entry": {"name": second.name}})
                ipc.action('key', {"keycode": 29, "pressed": False})
                ipc.action('key', {"keycode": 56, "pressed": True})
                key(28)
                ipc.action('key', {"keycode": 56, "pressed": False})
                time.sleep(.2)
                if preview:
                    group_preview = Path(preview).with_stem(Path(preview).stem + "-multi")
                    group_preview.unlink(missing_ok=True)
                    ipc.screenshot(path=str(group_preview))
                for _ in range(7):  # Owner Execute, with no Open action.
                    key(15)
                key(57)
                wait_for(lambda: (target.stat().st_mode & 0o7777, second.stat().st_mode & 0o7777)
                                 == (0o1740, 0o740), "mixed Owner Execute did not enable on both files")
                key(57)
                wait_for(lambda: (target.stat().st_mode & 0o7777, second.stat().st_mode & 0o7777)
                                 == (0o1640, 0o640), "checked Owner Execute did not clear on both files")
                key(1)
                ui.client_click(win, {"entry": {"name": target.name}})
                target.chmod(0o640)
                if "--properties-only" in sys.argv:
                    print("PASS: single- and multi-selection Properties")
                    return

                # Cancel preserves the association and launches nothing.
                marker.unlink()
                picker()
                drag_dialog(70, 0)  # The six-row picker has little vertical travel.
                preview = os.environ.get("REDIWM_OPEN_WITH_PREVIEW")
                if preview:
                    ipc.screenshot(path=preview)
                key(45)  # A query must be cleared before Escape can close.
                key(1)
                key(1)
                assert not marker.exists()
                assert 'application/x-openscad=openscad.desktop;' in (config / 'mimeapps.list').read_text()

                check_picker_search()

                # Pointer targets remain aligned when the modal is compact:
                # the close control resolves from the compact geometry, and
                # the strict point check would fail if it were misaligned.
                picker()
                ipc.action('set_window_size', {"id": win["id"], "width": 360, "height": 280})
                time.sleep(.3)
                ui.client_click(win, {"dialog": "close"})
                ipc.action('set_window_size', {"id": win["id"], "width": 960, "height": 540})
                time.sleep(.3)
                box = ipc.get_window_debug(win["id"])["client_box"]

                # PDFs keep their bundled fallback but an explicitly selected
                # alternative must also become the ordinary Open handler.
                pdf = home / 'e.pdf'
                pdf.write_bytes(b'%PDF-1.4\n')
                key(63)
                time.sleep(.4)
                key(107)  # End selects the new PDF.
                menu_key()  # Keyboard context menu.
                key(108)
                key(28)
                all_apps()  # Initially select Alternate Editor.
                key(15)
                key(15)
                key(57)  # Remember.
                key(15)
                key(15)
                marker.unlink()
                key(28)
                wait_for(marker.exists, "chosen PDF application did not launch")
                assert marker.read_text() == 'alternate\n' + str(pdf)
                time.sleep(.3)
                marker.unlink()
                key(28)
                wait_for(marker.exists, "ordinary PDF Open ignored the saved default")
                assert marker.read_text() == 'alternate\n' + str(pdf)

                # A file:// handler must not override the video's MIME default
                # when the user double-clicks it.
                video = home / 'z-video.mp4'
                video.write_bytes(b'\x00\x00\x00\x18ftypmp42')
                key(63)  # Refresh the directory listing.
                time.sleep(.4)
                marker.unlink(missing_ok=True)
                ui.client_double_click(win, {"entry": {"name": video.name}})
                wait_for(marker.exists, "double-click ignored the video MIME default")
                assert marker.read_text() == 'celluloid\n' + str(video)

                # Files without a recognized MIME association should offer
                # Open With instead of reporting that they could not open.
                # "towatch" deliberately has no extension and no default app.
                towatch = home / 'towatch'
                towatch.write_text('https://www.youtube.com/watch?v=example\n')
                key(63)  # Refresh the directory listing.
                time.sleep(.4)
                marker.unlink(missing_ok=True)
                ui.client_double_click(win, {"entry": {"name": towatch.name}})
                time.sleep(.2)
                key(28)  # Alternate Editor is first in the unfiltered app list.
                wait_for(marker.exists,
                         "unknown-type double-click did not open the Open With picker")
                assert marker.read_text() == 'alternate\n' + str(towatch), marker.read_text()

                # A directory's second action remains Cut, not Open With.
                folder = home / '0-folder'
                folder.mkdir()
                key(63)  # F5 refresh.
                time.sleep(.4)
                ui.client_click(win, {"entry": {"name": folder.name}}, button=0x111)
                ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "file",
                               what="the folder context menu")
                ui.client_click(win, {"menu": "cut"})
                key(28)  # Open the selected folder; a modal would intercept this.
                wait_for(lambda: any(w['title'] == '0-folder — RediWM Files' for w in ipc.get_windows()),
                         "folder context menu unexpectedly opened an app picker")
                check_appimage(ipc, key, ui, win, portable, appimage, appimage_marker, appimage_icon, apps, data, config, env)
                assert client.poll() is None
                print("PASS: MIME icons, Properties, Open With, default persistence, AppImage registration and URL callbacks")
        except Exception:
            if (tmp / "compositor.log").exists():
                print((tmp / "compositor.log").read_text()[-5000:])
            if (tmp / "files.log").exists():
                print((tmp / "files.log").read_text()[-5000:])
            raise
        finally:
            if client:
                stop_process(client)
            stop_process(comp)
            log.close()


if __name__ == "__main__":
    run()
