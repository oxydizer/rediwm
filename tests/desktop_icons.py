#!/usr/bin/env python3
"""The compositor-drawn desktop: inotify, input, transfers and persistence on an isolated headless output."""
import argparse
import base64
import math
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import tomllib
from PIL import Image, ImageChops
from ipc_client import IPCClient
from ui_driver import PanelTargetError, UIDriver

ROOT = Path(__file__).resolve().parents[1]

def difference(expected, actual):
    diff = ImageChops.difference(expected, actual)
    # GLES can composite unchanged background pixels one level differently
    # after camera changes, including on an unmodified compositor.
    return diff.point(lambda value: 0 if value <= 1 else value) if os.getenv('REDIWM_TEST_RENDERER', 'gles2') == 'gles2' else diff

def run(new_file_only=False, dialog_order="trailing"):
    with tempfile.TemporaryDirectory(prefix='rediwm-icons-') as directory:
        tmp = Path(directory)
        desktop = tmp / 'Desktop'
        env = dict(os.environ, XDG_RUNTIME_DIR=directory, XDG_CONFIG_HOME=str(tmp/'config'), XDG_CACHE_HOME=str(tmp/'cache'), XDG_STATE_HOME=str(tmp/'state'),
                   WLR_BACKENDS='headless', REDIWM_FILES_DEVICES='0', WLR_HEADLESS_OUTPUTS='1', WLR_RENDERER=os.getenv('REDIWM_TEST_RENDERER', 'gles2'),
                   REDIWM_SCALE='1', REDIWM_DESKTOP_BUILTINS="0", REDIWM_DESKTOP_DIR=str(desktop))
        config_path = tmp/'rediwm-config.toml'
        config_path.write_text('[ipc]\nautomation = true\n\n[compositor]\ndefault_file_manager = "rediwm-fixture-files.desktop"\n')
        env['REDIWM_CONFIG'] = str(config_path)
        helpers=tmp/'bin';helpers.mkdir()
        files_marker=tmp/'opened-folder'
        real_files=tmp/'launch-real-files'
        files_helper=helpers/'rediwm-files'
        files_helper.write_text('#!/bin/sh\n'
            'if [ "$1" = "--service" ]; then exec "'+str(ROOT/'zig-out/bin/rediwm-files')+'" "$@"; fi\n'
            'printf "%s" "$1" > "'+str(files_marker)+'"\n'
            'if [ -e "'+str(real_files)+'" ]; then exec "'+str(ROOT/'zig-out/bin/rediwm-files')+'" "$@"; fi\n')
        files_helper.chmod(0o755)
        # Keep Trash deterministic on /tmp mounts where gio rejects trashing.
        trash_failure = tmp/'fail-trash'
        trash_dir = tmp/'data/Trash/files'
        # Native Empty Trash requires both owned directories on the same mount.
        trash_dir.parent.mkdir(mode=0o700, parents=True)
        trash_dir.mkdir(mode=0o700)
        trash_info = trash_dir.parent/'info'
        trash_info.mkdir(mode=0o700)
        gio_helper = helpers/'gio'
        gio_helper.write_text('#!/usr/bin/python3\n'
            'import pathlib, shutil, sys\n'
            f'if pathlib.Path({str(trash_failure)!r}).exists(): sys.exit(1)\n'
            f'dest = pathlib.Path({str(trash_dir)!r})\n'
            'dest.mkdir(parents=True, exist_ok=True)\n'
            'if sys.argv[1:] == ["trash", "--empty"]:\n'
            ' for path in dest.iterdir():\n'
            '  if path.is_dir(): shutil.rmtree(path)\n'
            '  else: path.unlink()\n'
            ' sys.exit(0)\n'
            'assert sys.argv[1:3] == ["trash", "--"]\n'
            'for path in sys.argv[3:]: shutil.move(path, dest/pathlib.Path(path).name)\n')
        gio_helper.chmod(0o755)
        env['PATH']=str(helpers)+':'+env.get('PATH','')
        env['XDG_DATA_HOME']=str(tmp/'data')
        applications=tmp/'data/applications';applications.mkdir(parents=True)
        (applications/'rediwm-test.desktop').write_text('[Desktop Entry]\nType=Application\nName=RediWM Test Fixture\nExec=true %F\nIcon=folder\n')
        (applications/'rediwm-fixture-files.desktop').write_text('[Desktop Entry]\nType=Application\nName=Files Fixture\nExec='+str(files_helper)+' %F\nCategories=FileManager;\n')
        env.pop('WAYLAND_DISPLAY', None)
        env.pop('REDIWM_SOCKET', None)
        processes = []
        def start(binary, **extra):
            log = (tmp / (binary + '.log')).open('w')
            p = subprocess.Popen([str(ROOT/'zig-out/bin'/binary)], env=dict(env, **extra), stdout=log, stderr=log)
            log.close()
            processes.append(p)
            return p
        def wait_for(predicate, message, timeout=10):
            deadline = time.monotonic()+timeout
            while not predicate():
                assert all(p.poll() is None for p in processes), 'process exited'
                assert time.monotonic()<deadline, message
                time.sleep(.05)
        ui_client = None
        try:
            start('rediwm')
            wait_for(lambda: list(tmp.glob('rediwm-*.sock')), 'IPC unavailable')
            sock = socket.socket(socket.AF_UNIX)
            sock.settimeout(10)
            sock.connect(str(next(tmp.glob('rediwm-*.sock'))))
            reader = sock.makefile('r')
            ui_client = IPCClient(tmp, timeout=10).__enter__()
            ui = UIDriver(ui_client)
            def request(value):
                sock.sendall((json.dumps(value)+'\n').encode())
                result = json.loads(reader.readline())
                assert 'Ok' in result, result
                return result['Ok']
            def action(name, params=None):
                return request({"version": 1, "command": name, "params": params or {}})
            action('wait_for', {'condition': 'wallpaper_presented', 'timeout_ms': 10000})
            action('wait_for', {'condition': 'catalog_published', 'timeout_ms': 10000})
            def move(x,y): action('move_cursor',{'x':x,'y':y})
            def button(pressed, code=272): action('pointer_button',{'button':code,'pressed':pressed})
            def click(x,y,code=272):
                move(x,y)
                button(True,code)
                button(False,code)
                time.sleep(.12)
            def icon_id(target):
                if isinstance(target, Path):
                    path = base64.urlsafe_b64encode(os.fsencode(target)).decode("ascii").rstrip("=")
                    return "file_" + path
                return target  # Typed Home and Trash IDs, independent of localization.

            def icon_box(target):
                return ui.panel_target("desktop_icons", icon_id(target))["global_box"]

            def box_center(box):
                return (math.floor(box["x"] + box["width"] / 2 + .5),
                        math.floor(box["y"] + box["height"] / 2 + .5))

            def icon_click(target, code=272):
                ui.panel_click("desktop_icons", icon_id(target), button=code)
                time.sleep(.12)

            def double_click_icon(target):
                icon_click(target)
                time.sleep(.05)
                icon_click(target)

            def drag_icon_by_row(target, rows):
                # The destination is an empty grid cell; use the current
                # projected height rather than a fixed row pitch.
                box = icon_box(target)
                x, y = box_center(box)
                move(x,y);button(True);time.sleep(.18)
                move(x,y + rows * box["height"]);time.sleep(.05);button(False)

            def menu(identity):
                ui.panel_click("desktop_menu", identity)
                action("wait_for_frame")

            def inline(identity):
                ui.panel_click("desktop_inline", identity)
                action("wait_for_frame")

            def delete(identity):
                ui.panel_click("desktop_delete", identity)
                action("wait_for_frame")

            def key(code):
                for state in (True,False): action('key',{'keycode':code,'pressed':state})
            def capture(name):
                time.sleep(.3)
                path=tmp/(name+'.png')
                action('screenshot',{'path':str(path)})
                return Image.open(path).convert('RGB')
            background=capture('background')
            bottom_exclusion=action('outputs')['Outputs'][0]['bottom_exclusion']
            display=next(p.name for p in tmp.glob('wayland-*') if not p.name.endswith('.lock'))
            def check_new_file(baseline):
                layout = tmp/'config/rediwm-desktop/layout.toml'
                click(600,300,273)
                key(108)  # New File, using keyboard navigation in the menu.
                key(28)
                before_create = set(desktop.iterdir())
                ghost = capture('new-file-ghost')
                assert difference(baseline, ghost).crop((611,244,667,300)).getbbox(), 'new-file ghost absent from the menu cell'
                action('type_text', {'text':'Menu Keyboard.txt'})
                assert set(desktop.iterdir()) == before_create, 'new file was created before confirmation'
                key(28)
                created = desktop/'Menu Keyboard.txt'
                wait_for(created.is_file, 'typing did not replace the default name')
                assert created.stat().st_size == 0
                position = f'path = {json.dumps(str(created))}\ncell_col = 6\ncell_row = 2'
                wait_for(lambda: layout.exists() and position in layout.read_text(), 'new file did not keep its preview cell')
                # Use another empty cell while the first file is still present.
                # Unlinking it here races the Desktop worker's next snapshot.
                before_cancel = before_create | {created}
                click(800,300,273);menu("new_file")
                action('type_text', {'text':'Escape Cancel.txt'})
                key(1)
                assert set(desktop.iterdir()) == before_cancel, 'Escape created a file'
                click(800,300,273);menu("new_file")
                action('type_text', {'text':'Click Cancel.txt'})
                inline("cancel")
                assert set(desktop.iterdir()) == before_cancel, 'X created a file'
                click(800,300,273);menu("new_file")
                inline("confirm")
                default_file = desktop/'New file'
                wait_for(default_file.is_file, 'checkmark did not create the default file')
                default_file.unlink()
                created.unlink()

            # Disable transient navigation overlays for pixel comparisons.
            # The desktop starts and stops with its config section, like any reload.
            fixed_icons = True
            def set_desktop(enabled):
                config_path.write_text('[ipc]\nautomation = true\n\n[compositor]\ndefault_file_manager = "rediwm-fixture-files.desktop"\nmini_map_enabled = false\ncanvas_scroll_grid = false\ndesktop_icons_fixed = %s\ndialog_button_order = %s\n[desktop]\nenabled = %s\n' % (str(fixed_icons).lower(), json.dumps(dialog_order), str(enabled).lower()))
                action('reload_config')
            set_desktop(True)
            wait_for(desktop.exists,'desktop directory not created')
            time.sleep(.5)
            empty=capture('empty')
            assert difference(background,empty).getbbox() is None, 'empty desktop is not transparent'
            if new_file_only:
                check_new_file(empty)
                print('Desktop New File integration passed')
                return
            # Controlled launcher does not open or modify anything outside the temporary fixture.
            launcher=desktop/'Launch.desktop'
            marker=tmp/'launched'
            launcher.write_text('[Desktop Entry]\nType=Application\nName=Launch Test\nIcon=folder\nExec=touch "'+str(marker)+'" %U\n')
            identity = icon_id(launcher)
            wait_for(lambda: any(node.get("semantic_id") == identity
                                 for node in ui.widgets("desktop_icons")), "launcher not published in widget tree")
            # Like a download, it is not executable: it shows as the file it is and never runs.
            double_click_icon(launcher)
            time.sleep(.8)
            assert not marker.exists(), 'an untrusted desktop launcher ran'
            # The Desktop notification covers the launcher while hovered.
            def dismiss_toasts():
                for toast in action('get_notifications')['Notifications']['toasts']:
                    action('dismiss_notification', {'id': toast['id']})
                wait_for(lambda: not action('get_notifications')['Notifications']['toasts'], 'toast still visible')
            dismiss_toasts()
            # Allow Launching, the last row of its menu, marks it executable.
            icon_click(launcher,273)
            menu("allow_launching")
            wait_for(lambda: os.access(launcher, os.X_OK), 'Allow Launching did not mark the launcher executable')
            click(600,400)
            icons=capture('icons')
            assert difference(empty,icons).crop((1150,20,1270,145)).getbbox(), 'icon missing'
            # Default-on icons stay at the same pixels after a camera pan.
            move(0,0)
            action('set_camera', {'x': 300, 'y': 150})
            pinned=capture('icons-pinned')
            assert difference(icons,pinned).crop((0,0,1280,660)).getbbox() is None, 'fixed icons moved with camera'
            for percent in (70, 100):
                action('set_zoom', {'percent': percent})
                time.sleep(1.4)
                fixed_zoom=capture('icons-fixed-'+str(percent))
                assert difference(icons,fixed_zoom).crop((0,0,1280,660)).getbbox() is None, 'fixed icons scaled with camera'
            double_click_icon(launcher)
            wait_for(marker.exists,'fixed icon click after pan did not launch')
            marker.unlink()
            action('set_camera', {'x': 0, 'y': 0})
            wait_for(
                lambda: all(abs(action('get_camera')['Camera'][axis]) <= 1
                            for axis in ('x', 'y')),
                'camera did not return to origin')
            fixed_icons = False
            set_desktop(True)
            click(600,400)
            time.sleep(1) # let the launch feedback finish before comparing icon bounds
            icons=capture('icons-unpinned')
            # With the option off, icons share the window camera and input coordinates.
            # Account for camera offsets imposed by zoom-dependent bounds.
            original_box=difference(empty,icons).crop((0,0,1280,660)).getbbox()
            for percent in (85,70,60):
                move(0,0)
                action('set_zoom',{'percent':percent})
                time.sleep(1.4) # let the shared zoom OSD fade out
                cam = action('get_camera')['Camera']
                assert cam['zoom_percent'] == percent, cam
                zoomed=capture('icons-'+str(percent))
                # Crop the taskbar: its clock may tick between captures.
                box=difference(empty,zoomed).crop((0,0,1280,660)).getbbox()
                z=percent/100
                expected = tuple(
                    (b - cam[axis]) * z
                    for b, axis in zip(original_box, ('x','y','x','y')))
                assert box and all(abs(a-b)<=2 for a,b in zip(box,expected)), ('icon projection mismatch',percent,box,expected)
            def project(x,y):
                return (round((x-cam['x'])*z), round((y-cam['y'])*z))
            double_click_icon(launcher)
            wait_for(marker.exists,'zoomed double click did not launch')
            marker.unlink()
            time.sleep(.45)
            drag_icon_by_row(launcher, 1)
            layout=tmp/'config/rediwm-desktop/layout.toml'
            wait_for(lambda: layout.exists() and 'cell_row = 1' in layout.read_text(),'zoomed drag did not persist')
            time.sleep(.45)
            drag_icon_by_row(launcher, -1)
            wait_for(lambda: 'cell_row = 0' in layout.read_text(),'zoomed drag back did not persist')
            move(0,0)
            action('set_zoom',{'percent':100})
            time.sleep(1)
            action('set_camera', {'x':0,'y':0})
            wait_for(
                lambda: all(abs(action('get_camera')['Camera'][axis]) <= 1
                            for axis in ('x','y')),
                'camera did not return to origin')
            icon_click(launcher)
            selected=capture('selected')
            assert difference(icons,selected).getbbox(), 'selection did not draw'
            icon_click(launcher)
            time.sleep(.05)
            icon_click(launcher)
            wait_for(marker.exists,'double click did not launch')
            # Drag one cell down, then check persisted layout and restart.
            time.sleep(.45)
            drag_icon_by_row(launcher, 1)
            layout=tmp/'config/rediwm-desktop/layout.toml'
            wait_for(lambda: layout.exists() and 'cell_row = 1' in layout.read_text(),'drag did not persist')
            set_desktop(False);time.sleep(.3);set_desktop(True)
            time.sleep(.5)
            restored=capture('restored')
            assert difference(empty,restored).crop((1150,140,1270,255)).getbbox(), 'position not restored'
            click(600,300,273)
            menu_frame=capture('menu')
            assert difference(restored,menu_frame).crop((590,290,810,480)).getbbox(), 'empty context menu missing'
            ui.panel_hover("desktop_menu", "new_file")
            hovered=capture('menu-hover')
            assert difference(menu_frame,hovered).crop((600,300,800,540)).getbbox(), 'menu hover did not highlight a row'
            key(1)
            check_new_file(restored)
            time.sleep(.4)
            key(1)
            # Reacquiring focus after Escape must allow keyboard activation.
            icon_click(launcher)
            marker.unlink()
            key(28)
            wait_for(marker.exists,'keyboard focus not reacquired')
            # Desktop prompts must paint and receive input above client windows.
            from desktop_zoom import build_client
            build_client(tmp)
            cover=subprocess.Popen([str(tmp/'client')],env=dict(env,WAYLAND_DISPLAY=display),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            processes.append(cover)
            wait_for(lambda: any(w['app_id']=='rediwm.zoom-fixture' for w in action('windows')['Windows']), 'cover window did not map')
            cover_id=next(w['id'] for w in action('windows')['Windows'] if w['app_id']=='rediwm.zoom-fixture')
            action('set_window_size',{'id':cover_id,'width':800,'height':500})
            action('move_window_to',{'id':cover_id,'x':240,'y':100})
            time.sleep(.4)
            icon_click(launcher,273)
            covered=capture('covered-before-trash')
            menu("move_to_trash")  # The row is in a clamped context menu.
            prompt=capture('trash-above-window')
            assert difference(covered,prompt).crop((400,250,880,440)).getbbox(), 'Trash dialog is hidden behind the client'
            delete("cancel")  # Cancel must reach the dialog, not the covered client.
            canceled=capture('trash-canceled')
            assert difference(prompt,canceled).crop((400,250,880,440)).getbbox(), 'Cancel did not dismiss the desktop dialog'
            assert launcher.exists(), 'Cancel removed the launcher'
            move(0,0)
            action('set_zoom',{'percent':70})
            time.sleep(1.4)
            cam = action('get_camera')['Camera']
            assert cam['zoom_percent'] == 70, cam
            z = .7
            dialog_region = (*project(400,250), *project(880,440))
            icon_click(launcher,273)
            zoom_covered=capture('zoom-covered-before-trash')
            menu("move_to_trash")
            zoom_prompt=capture('zoom-trash-above-window')
            assert difference(zoom_covered,zoom_prompt).crop(dialog_region).getbbox(), 'Zoomed Trash dialog is hidden'
            delete("cancel")
            zoom_canceled=capture('zoom-trash-canceled')
            assert difference(zoom_prompt,zoom_canceled).crop(dialog_region).getbbox(), 'Zoomed Cancel missed the dialog'
            assert launcher.exists(), 'Zoomed Cancel removed the launcher'
            move(0,0)
            action('set_zoom',{'percent':100})
            time.sleep(1.4)
            action('set_camera', {'x':0,'y':0})
            wait_for(
                lambda: all(abs(action('get_camera')['Camera'][axis]) <= 1
                            for axis in ('x','y')),
                'camera did not return to origin')
            cover.terminate();cover.wait(timeout=3);processes.remove(cover)
            wait_for(lambda: not action('windows')['Windows'], 'cover window did not close')
            icon_click(launcher)
            # Shared deletion dialog: close and cancel preserve the selected file.
            key(111)
            preview = capture('delete-dialog')
            preview.save('/tmp/rediwm-desktop-delete-dialog.png')
            assert launcher.exists()
            close_before = ui.panel_target("desktop_delete", "close")["global_box"]
            move(600,230); button(True)
            move(660,280); button(False)
            moved = capture('delete-dialog-moved')
            assert difference(preview.crop((450,210,650,243)),
                                        moved.crop((510,260,710,293))).getbbox() is None, 'Desktop delete dialog did not move'
            close_after = ui.panel_target("desktop_delete", "close")["global_box"]
            assert (close_after["x"] - close_before["x"], close_after["y"] - close_before["y"]) == (60, 50)
            delete("close")
            assert launcher.exists()
            key(111)
            key(1)
            assert launcher.exists()
            key(111)
            key(15)  # Reveal keyboard focus on Cancel.
            action('key',{'keycode':42,'pressed':True})
            key(15)  # From Cancel, move backward in the displayed order.
            if dialog_order == "leading":
                key(15)  # The confirm button lies between Cancel and the checkbox.
            action('key',{'keycode':42,'pressed':False})
            key(57)
            time.sleep(.15)
            assert launcher.exists(), 'Checkbox deleted without confirmation'
            key(15)  # First footer button after the checkbox.
            if dialog_order == "trailing":
                key(15)  # Move past Cancel to the destructive button.
            key(28)
            wait_for(lambda: not launcher.exists(), 'Desktop permanent deletion failed')
            time.sleep(.5)
            removed=capture('removed')
            assert difference(empty,removed).crop((1150,140,1270,255)).getbbox() is None, 'removed icon remains'
            # Multi-selection uses Trash by default, including after a permanent deletion.
            for name in ('Trash A.txt', 'Trash B.txt'):
                (desktop/name).write_text('trash fixture')
            time.sleep(.5)
            icon_click(desktop/'Trash A.txt')
            action('key',{'keycode':29,'pressed':True});key(30);action('key',{'keycode':29,'pressed':False})
            trash_failure.touch()
            key(111)
            time.sleep(.15)
            assert (desktop/'Trash A.txt').exists() and (desktop/'Trash B.txt').exists()
            key(28)
            time.sleep(.5)
            assert (desktop/'Trash A.txt').exists() and (desktop/'Trash B.txt').exists(), 'Trash failure fell back to permanent deletion'
            dismiss_toasts()
            trash_failure.unlink()
            key(111); key(28)
            wait_for(lambda: not (desktop/'Trash A.txt').exists() and not (desktop/'Trash B.txt').exists(), 'Desktop multi-item Trash failed')
            for name in ('Trash A.txt', 'Trash B.txt'):
                assert (tmp/'data/Trash/files'/name).read_text() == 'trash fixture', 'Trash was bypassed'
            time.sleep(.4)
            # Rubber-band selection and inline rename use real seat input events.
            (desktop/'Alpha.txt').write_text('alpha')
            (desktop/'Bravo.txt').write_text('bravo')
            (desktop/'Folder').mkdir()
            time.sleep(.6)
            unselected=capture('unselected-files')
            move(1140,20);button(True);move(1255,246);time.sleep(.1);button(False)
            selected_files=capture('rubber-band')
            # Sample the selection background, not the space left of the cell.
            regions = {
                'Alpha.txt': (1190,30,1205,40),
                'Bravo.txt': (1190,142,1205,152),
                'Folder': (1190,254,1205,264),
            }
            delta = difference(unselected,selected_files)
            for name, region in regions.items():
                assert delta.crop(region).getbbox(), f'rubber band missed {name}'
            click(1000,400)
            move(1140,20);button(True);move(1255,210);time.sleep(.1);button(False)
            partial=capture('rubber-band-partial')
            delta=difference(unselected,partial)
            for name in ('Alpha.txt', 'Bravo.txt'):
                assert delta.crop(regions[name]).getbbox(), f'rubber band missed {name}'
            assert delta.crop(regions['Folder']).getbbox() is None, 'rubber band selected an excluded folder'
            click(1000,400)
            delta=difference(unselected,capture('rubber-band-cleared'))
            for name, region in regions.items():
                assert delta.crop(region).getbbox() is None, f'{name} remained highlighted'
            key(1)
            icon_click(desktop/'Alpha.txt')
            before_rename=capture('before-rename')
            key(60) # F2 selects the stem, leaving the extension intact.
            editor=capture('rename-editor')
            editor.save('/tmp/rediwm-desktop-rename.png')
            assert difference(before_rename,editor).crop((1040,94,1150,139)).getbbox(), 'rename editor clipped to icon bounds'
            action('type_text',{'text':'Preview'})
            inline("confirm")  # Checkmark is outside the text field.
            wait_for(lambda: (desktop/'Preview.txt').exists(), 'confirm button did not preserve the extension')
            wait_for(lambda: any(node.get("semantic_id") == icon_id(desktop/'Preview.txt')
                                 for node in ui.widgets("desktop_icons")), "rename not published in widget tree")
            try:
                icon_box(desktop/'Alpha.txt')
            except PanelTargetError as exc:
                assert "not found by path or semantic ID" in str(exc), exc
            else:
                raise AssertionError("old Desktop icon identity survived rename")
            key(60)
            action('type_text',{'text':'Canceled'})
            inline("cancel")
            assert (desktop/'Preview.txt').exists() and not (desktop/'Canceled.txt').exists(), 'cancel button renamed the file'
            time.sleep(.2)
            key(60)
            action('type_text',{'text':'Escaped'})
            key(1)
            assert (desktop/'Preview.txt').exists(), 'Escape renamed the file'
            icon_click(desktop/'Preview.txt')
            key(60)
            # Clicking and dragging selects text without moving the icon.
            field = ui.panel_target("desktop_inline", "name")["global_box"]
            field_y = field["y"] + field["height"] // 2
            move(field["x"] + 2,field_y);button(True)
            move(field["x"] + field["width"] - 2,field_y);button(False)
            action('type_text',{'text':'Dragged.txt'})
            key(28)
            wait_for(lambda: (desktop/'Dragged.txt').exists(), 'pointer selection did not replace the whole filename')
            time.sleep(.3)
            key(60)
            action('key',{'keycode':29,'pressed':True});key(30);action('key',{'keycode':29,'pressed':False})
            # Ctrl+A selects without deleting: collapse with Right, then edit.
            key(106);key(14)
            action('type_text',{'text':'t'})
            key(28)
            time.sleep(.2)
            assert (desktop/'Dragged.txt').exists(), 'Ctrl+A cleared the name instead of selecting it'
            key(60)
            action('key',{'keycode':29,'pressed':True});key(30);action('key',{'keycode':29,'pressed':False})
            action('type_text',{'text':'Renamed.txt'})
            key(28)
            wait_for(lambda: (desktop/'Renamed.txt').exists(),'inline rename failed')
            double_click_icon(desktop/'Folder')
            wait_for(files_marker.exists,'folder did not open rediwm-files')
            assert files_marker.read_text()==str(desktop/'Folder')
            # Creation is deferred until the inline editor is confirmed.
            before = set(desktop.iterdir())
            click(600,300,273);menu("new_folder")
            time.sleep(.3)
            assert set(desktop.iterdir()) == before, 'folder created before confirmation'
            action('type_text',{'text':'Created Folder'});key(28)
            wait_for(lambda: (desktop/'Created Folder').is_dir(),'New Folder name was not selected or editor lost focus')
            assert set(desktop.iterdir()) == before | {desktop/'Created Folder'}
            # Canceling must leave the filesystem unchanged.
            before = set(desktop.iterdir())
            click(300,300,273);menu("new_folder")
            time.sleep(.3);key(1)
            time.sleep(.3)
            assert set(desktop.iterdir()) == before, 'Escape left an unwanted folder'
            # An existing default name must not be overwritten.
            (desktop/'New folder').write_text('existing file')
            before = set(desktop.iterdir())
            click(300,450,273);key(28)  # New Folder, even if the menu shifted up.
            time.sleep(.3)
            assert set(desktop.iterdir()) == before, 'folder created before confirmation'
            action('type_text',{'text':'Another Folder'});key(28)
            wait_for(lambda: (desktop/'Another Folder').is_dir(), 'custom folder creation failed')
            assert (desktop/'New folder').read_text() == 'existing file'
            assert set(desktop.iterdir()) == before | {desktop/'Another Folder'}
            # Add Application uses the shared Open With card: selecting a row
            # needs confirmation, and Cancel must not create a shortcut.
            click(800,150,273);menu("add_application")
            action('type_text',{'text':'RediWM Test Fixture'})
            time.sleep(.8)
            assert not (desktop/'rediwm-test.desktop').exists()
            key(1)  # Cancel regardless of the configured footer order.
            assert not (desktop/'rediwm-test.desktop').exists(), 'Cancel added a launcher'
            before = set(desktop.glob('*.desktop'))
            click(800,150,273);menu("add_application")
            action('type_text',{'text':'No such installed application'})
            action("wait_for_frame")
            key(28)
            action("wait_for_frame")
            assert set(desktop.glob('*.desktop')) == before, 'empty search added an application'
            action('key', {'keycode':29,'pressed':True}) # Clear the search using Ctrl+A.
            key(30)
            action('key',{'keycode':29,'pressed':False})
            action('type_text',{'text':'RediWM Test Fixture'})
            time.sleep(.2)
            key(28)
            wait_for(lambda: (desktop/'rediwm-test.desktop').exists(),'application chooser did not add the launcher')
            assert (desktop/'rediwm-test.desktop').read_bytes() == (applications/'rediwm-test.desktop').read_bytes()
            # Remove fixture icons before transfer checks.
            for path in desktop.iterdir():
                if path.is_dir():path.rmdir()
                else:path.unlink()
            time.sleep(.6)
            # Build a normal xdg client which sends real drag and clipboard transfers.
            protocols=Path(subprocess.check_output(['pkg-config','--variable=pkgdatadir','wayland-protocols'],text=True).strip())
            xml=protocols/'stable/xdg-shell/xdg-shell.xml'
            for mode,name in [('client-header','xdg-shell-client-protocol.h'),('private-code','xdg-shell-protocol.c')]:
                subprocess.run(['wayland-scanner',mode,str(xml),str(tmp/name)],check=True)
            decoration_protocol = protocols/'unstable/xdg-decoration/xdg-decoration-unstable-v1.xml'
            for mode,name in [('client-header','xdg-decoration-client-protocol.h'),('private-code','xdg-decoration-protocol.c')]:
                subprocess.run(['wayland-scanner',mode,str(decoration_protocol),str(tmp/name)],check=True)
            sender_bin=tmp/'transfer-client'
            subprocess.run(['cc','-Wall','-Wextra','-I'+str(tmp),str(ROOT/'tests/desktop_transfer.c'),str(tmp/'xdg-shell-protocol.c'),str(tmp/'xdg-decoration-protocol.c'),'-lwayland-client','-o',str(sender_bin)],check=True)
            original=tmp/'Drop me.txt';original.write_text('transfer fixture')
            with (tmp/'sender.log').open('w') as log:
                sender=subprocess.Popen([str(sender_bin)],env=dict(env,WAYLAND_DISPLAY=display,REDIWM_TEST_TRANSFER=original.as_uri()+'\r\n'),stdout=log,stderr=log)
            processes.append(sender)
            wait_for(lambda: request({'version': 1, 'command': 'windows'})['Windows'],'sender window absent')
            window=request({'version': 1, 'command': 'windows'})['Windows'][0]
            # Desktop must remain behind normal windows.
            action('move_window_to',{'id':window['id'],'x':200,'y':150})
            time.sleep(.3)
            move(240,240);button(True);time.sleep(.15);move(1000,400);time.sleep(.15);button(False)
            destination = desktop/original.name
            sender_log = tmp/'sender.log'

            # External sources copy by default.
            wait_for(lambda: destination.is_file(), 'external file drop did not copy the source')
            assert not destination.is_symlink()
            assert destination.read_text() == 'transfer fixture'
            assert original.read_text() == 'transfer fixture'
            wait_for(
                lambda: sender_log.read_text().count('transfer-finished') >= 1,
                'external copy offer was not finished',
            )
            destination.unlink()
            time.sleep(.3)

            # Ctrl+drag copies a fresh source file.
            original.write_text('copy fixture')
            move(240,240)
            action('key', {'keycode':29,'pressed':True})
            try:
                button(True)
                time.sleep(.15)
                move(1000,400)
                time.sleep(.15)
                button(False)
            finally:
                action('key', {'keycode':29,'pressed':False})
            wait_for(
                lambda: destination.is_file(),
                'Ctrl+drop did not copy the source',
            )
            wait_for(
                lambda: sender_log.read_text().count('transfer-finished') >= 2,
                'copy offer was not finished',
            )
            assert not destination.is_symlink()
            assert destination.read_text() == 'copy fixture'
            assert original.read_text() == 'copy fixture'
            destination.unlink()

            # Clipboard paste uses a separate source incarnation.
            original.unlink()
            original.write_text('clipboard fixture')
            time.sleep(.3)
            click(240,240,273) # source sets clipboard with the genuine input serial
            click(1000,400)
            # Focus desktop with a new empty-area menu, then paste its external clipboard.
            click(1000,400,273)
            key(1)
            # Escape releases keyboard focus, so use menu Paste to reacquire it.
            click(1000,400,273)
            menu("paste")
            wait_for(lambda: (desktop/original.name).is_file(),'clipboard paste failed')
            assert not (desktop/original.name).is_symlink()
            assert (desktop/original.name).read_text()=='clipboard fixture'
            assert original.read_text()=='clipboard fixture'
            # Crossing a normal window must not change desktop-local drag coordinates.
            # Clipboard paste places its icon near the paste point, not at the
            # original top-right fixture cell. Use that icon's saved position.
            def icon_cell(path):
                if not layout.exists():
                    return None
                for icon in tomllib.loads(layout.read_text()).get('icons', []):
                    if icon['path'] == str(path):
                        return icon['cell_col'], icon['cell_row']
                return None

            wait_for(lambda: icon_cell(destination) is not None, 'pasted icon has no saved position')
            start_x, start_y = box_center(icon_box(destination))
            assert start_x > 600, 'crossing fixture must start outside the client window'
            assert 150 <= 240 < 410, 'crossing fixture must end inside the client window'
            move(start_x,start_y);button(True);time.sleep(.18);move(240,240);time.sleep(.1);button(False)
            wait_for(
                lambda: icon_cell(destination) == (10, 2),
                'drag crossing a window did not preserve desktop-local coordinates',
            )
            # Restart the fixture with the native transfer MIME marker.
            sender.terminate()
            sender.wait(timeout=3)
            processes.remove(sender)
            wait_for(lambda: not any(w['id'] == window['id'] for w in action('windows')['Windows']),
                     'external sender window did not close')
            native_source = tmp/'Native transfer.txt'
            native_destination = desktop/native_source.name
            native_log = tmp/'native-sender.log'
            native_source.write_text('native move fixture')
            with native_log.open('w') as log:
                native_sender = subprocess.Popen(
                    [str(sender_bin)],
                    env=dict(env, WAYLAND_DISPLAY=display,
                             REDIWM_TEST_TRANSFER=native_source.as_uri()+'\r\n',
                             REDIWM_TEST_NATIVE_TRANSFER='1'),
                    stdout=log, stderr=log)
            processes.append(native_sender)
            def native_windows():
                return [w for w in action('windows')['Windows']
                        if w['app_id'] == 'rediwm.desktop-transfer']
            wait_for(native_windows, 'native sender window absent')
            action('move_window_to', {'id':native_windows()[0]['id'], 'x':200, 'y':150})
            time.sleep(.3)
            move(240,240);button(True);time.sleep(.15);move(1000,400);time.sleep(.15);button(False)
            wait_for(lambda: native_destination.is_file() and not native_source.exists(),
                     'native default drop did not move source')
            wait_for(lambda: native_log.read_text().count('transfer-finished') >= 1,
                     'native move offer was not finished')
            assert not native_destination.is_symlink()
            assert native_destination.read_text() == 'native move fixture'
            native_destination.unlink()
            native_source.write_text('native copy fixture')
            time.sleep(.6)
            move(240,240)
            action('key', {'keycode':29,'pressed':True})
            try:
                button(True);time.sleep(.15);move(1000,400);time.sleep(.15);button(False)
            finally:
                action('key', {'keycode':29,'pressed':False})
            wait_for(lambda: native_destination.is_file(), 'native Ctrl+drop did not copy source')
            wait_for(lambda: native_log.read_text().count('transfer-finished') >= 2,
                     'native copy offer was not finished')
            assert not native_destination.is_symlink()
            assert native_destination.read_text() == native_source.read_text() == 'native copy fixture'
            native_destination.unlink()
            native_source.unlink()
            time.sleep(.6)
            # Wallpaper is decoded in the worker and painted behind icons.
            wallpaper=tmp/'wallpaper.jpg'
            Image.new('RGB',(8,8),(24,48,72)).save(wallpaper)
            settings=tmp/'config/rediwm-desktop/config.toml'
            settings.write_text('wallpaper = '+json.dumps(str(wallpaper))+'\nwallpaper_mode = "fill"\n')
            set_desktop(False);time.sleep(.3);set_desktop(True)
            time.sleep(.6)
            painted=capture('wallpaper')
            pixel=painted.getpixel((1000,300))
            assert all(abs(x-y)<=3 for x,y in zip(pixel,(24,48,72))), ('JPEG wallpaper missing',pixel)
            assert request({'version': 1, 'command': 'outputs'})['Outputs'][0]['bottom_exclusion']==bottom_exclusion
            request({'version': 1, 'command': 'open_appearance'})
            reader.close();sock.close()
            # Restart with built-ins in a scratch home. Mouse actions must map
            # real Files windows; keyboard wrapping checks the menu row counts.
            ui_client.__exit__(None, None, None)
            ui_client = None
            for p in reversed(processes):
                p.terminate()
                p.wait(timeout=3)
            processes.clear()
            home=tmp/'home';home.mkdir()
            env.update(HOME=str(home), REDIWM_DESKTOP_BUILTINS='1')
            fixed_icons=True
            config_path.write_text('[ipc]\nautomation = true\n\n[compositor]\ndefault_file_manager = "rediwm-fixture-files.desktop"\nmini_map_enabled = false\ndesktop_icons_fixed = true\ndialog_button_order = '+json.dumps(dialog_order)+'\n[desktop]\nenabled = true\n')
            start('rediwm')
            wait_for(lambda: list(tmp.glob('rediwm-*.sock')), 'built-in IPC unavailable')
            sock = socket.socket(socket.AF_UNIX)
            sock.settimeout(10)
            sock.connect(str(next(tmp.glob('rediwm-*.sock'))))
            reader = sock.makefile('r')
            ui_client = IPCClient(tmp, timeout=10).__enter__()
            ui = UIDriver(ui_client)
            action('wait_for', {'condition': 'wallpaper_presented', 'timeout_ms': 10000})
            action('wait_for', {'condition': 'catalog_published', 'timeout_ms': 10000})
            time.sleep(.6)
            files_marker.unlink(missing_ok=True)
            real_files.touch()
            def close_files():
                wait_for(lambda: any(w['app_id']=='rediwm-files' for w in action('windows')['Windows']), 'desktop-launched Files did not connect to its compositor')
                for window in action('windows')['Windows']:
                    if window['app_id']=='rediwm-files': action('close_window', {'id': window['id']})
                wait_for(lambda: not action('windows')['Windows'], 'Files did not close')
            icon_click("home",273);menu("open")
            wait_for(lambda: files_marker.exists() and files_marker.read_text()==str(home), 'Home context-menu click did not open Home')
            close_files()
            files_marker.unlink()
            icon_click("trash",273);menu("open")
            wait_for(lambda: files_marker.exists() and files_marker.read_text()==str(trash_dir), 'Trash context-menu click did not open Trash')
            close_files()
            real_files.unlink()
            files_marker.unlink()
            # Home now offers Open and Properties; two Down presses wrap to Open.
            icon_click("home",273);key(108);key(108);key(28)
            wait_for(lambda: files_marker.exists() and files_marker.read_text()==str(home), 'Home menu should wrap from Properties to Open')
            files_marker.unlink()
            icon_click("trash",273);key(108);key(108);key(108);key(28)
            wait_for(lambda: files_marker.exists() and files_marker.read_text()==str(trash_dir), 'Trash menu should wrap from Properties to Open')
            files_marker.unlink()
            # Properties is the Files window for the Trash itself: items and size, no permissions.
            card=(430,230,850,450)
            def trash_properties(name):
                icon_click("trash",273);menu("properties")
                time.sleep(.5)
                return capture(name)
            before_properties = capture('before-trash-properties')
            empty_properties = trash_properties('trash-properties-empty')
            assert difference(before_properties, empty_properties).crop(card).getbbox(), 'Trash Properties did not appear'
            key(1)
            assert not difference(before_properties, capture('trash-properties-closed')).crop(card).getbbox(), 'Escape left Trash Properties showing'
            (trash_dir/'report.txt').write_text('x'*1234)
            full_properties = trash_properties('trash-properties-full')
            assert difference(empty_properties, full_properties).crop(card).getbbox(), 'Trash Properties ignored what is in the Trash'
            key(15);key(28)  # Tab reaches Open: Files shows the Trash and the window closes.
            wait_for(lambda: files_marker.exists() and files_marker.read_text()==str(trash_dir), 'Open in Trash Properties did not open the Trash')
            assert not difference(before_properties, capture('trash-properties-opened')).crop(card).getbbox(), 'Open left Trash Properties showing'
            (trash_dir/'report.txt').unlink()
            trashed_file=trash_dir/'empty-trash.txt';trashed_file.write_text('fixture')
            metadata = trash_info/'empty-trash.txt.trashinfo'
            metadata.write_text('[Trash Info]\nPath=/fixture/empty-trash.txt\nDeletionDate=2026-01-01T00:00:00\n')
            icon_click("trash",273);menu("empty_trash")
            time.sleep(.2)
            assert trashed_file.exists(), 'Desktop emptied Trash before confirmation'
            key(1)
            assert trashed_file.exists(), 'Canceling Empty Trash deleted contents'
            icon_click("trash",273);menu("empty_trash")
            time.sleep(.2)
            assert trashed_file.exists(), 'Clicking Empty Trash bypassed confirmation'
            delete("confirm")  # Resolve the destructive action in either footer order.
            wait_for(lambda: not any(trash_dir.iterdir()), 'Empty Trash did not clear the scratch Trash')
            assert not metadata.exists(), 'Empty Trash left matching metadata'
            assert home.is_dir() and trash_dir.is_dir(), 'built-in action removed its folder'
            reader.close();sock.close()
            print('Desktop icons, built-in menus, Empty Trash, deletion dialogs, Trash, permanent deletion, selection, launch, persistence, rename, folders, drag/drop, clipboard, JPEG wallpaper and IPC passed')
        except Exception:
            for log in tmp.glob('*.log'): print(log.name,log.read_text()[-12000:])
            raise
        finally:
            if ui_client is not None:
                ui_client.__exit__(None, None, None)
            for p in reversed(processes):
                p.terminate()
                try:p.wait(timeout=3)
                except subprocess.TimeoutExpired:p.kill();p.wait()

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--new-file-only', action='store_true')
    parser.add_argument('--dialog-order', choices=('trailing', 'leading'), default='trailing')
    args = parser.parse_args()
    run(new_file_only=args.new_file_only, dialog_order=args.dialog_order)
