#!/usr/bin/env python3
"""Camera and window zoom overlays show their levels and let input pass through."""
from wayland_test_socket import wayland_display_name
import os
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops, ImageOps
from desktop_zoom import build_client
from ipc_client import IPCClient, spawn_compositor, stop_process


def check_window_zoom(ipc, tmp, scale, clear_corner):
    build_client(tmp)
    display = wayland_display_name(tmp)
    client = subprocess.Popen([str(tmp/'client')],
        env=dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display),
        stdout=subprocess.DEVNULL)
    try:
        ipc.wait_for('window_mapped', app_id='rediwm.zoom-fixture')
        window, = ipc.get_windows()
        wid = window['id']
        ipc.action('set_window_zoom', {'id': wid, 'percent': 100})
        ipc.action('move_window_to', {'id': wid, 'x': 240, 'y': 180})
        ipc.wait_for('window_geometry_settled', window_id=wid)
        ipc.move_cursor(440, 370)

        def capture():
            ipc.wait_for_frame()
            path = tmp/'window-zoom.png'
            path.unlink(missing_ok=True)
            ipc.screenshot(path=str(path))
            with Image.open(path) as image:
                return image.convert('RGB')

        def step(percent, camera_percent):
            ipc.key(56, True)
            try:
                ipc.action('scroll', {'dx': 0, 'dy': 40})
            finally:
                ipc.key(56, False)
            ipc.wait_for_frame()
            ipc.wait_for('window_geometry_settled', window_id=wid)
            window, = ipc.get_windows()
            assert window['zoom_percent'] == percent, window
            camera = ipc.action('get_camera')
            assert camera['zoom_percent'] == camera_percent, camera
            frame = ipc.get_window_debug(wid)['chrome_box']
            z = camera_percent / 100
            center = (frame['x'] - camera['x'] + frame['width'] * percent / 200) * z
            top = (frame['y'] - camera['y']) * z
            box = tuple(round(v * scale) for v in (center-44, top-46, center+44, top-3))
            frame = capture()
            shot = frame.crop(box)
            corner = frame.crop((0, 0, clear_corner.width, clear_corner.height))
            assert not ImageChops.difference(corner, clear_corner).getbbox(), "window zoom showed canvas brackets"
            beneath = ipc.hit_test(round(center), round(top-24))
            time.sleep(1.4)
            faded = capture().crop(box)
            assert ipc.hit_test(round(center), round(top-24)) == beneath, 'window zoom OSD intercepted input'
            bounds = ImageChops.difference(shot, faded).getbbox()
            assert bounds is not None, 'window zoom OSD missing or failed to fade'
            expected = (8, 6, 80, 38)
            assert all(abs(actual - want * scale) <= 2 for actual, want in zip(bounds, expected)), bounds
            label = shot.crop(tuple(round(v * scale) for v in (19, 12, 69, 32)))
            return label.point(lambda value: 255 if value > 180 else 0).convert('L')

        label_85 = step(85, 100)
        ipc.move_cursor(3, 3)
        ipc.action('set_zoom', {'percent': 70})
        ipc.move_cursor(320, 270)
        label_70 = step(70, 70)
        assert label_85.getbbox() and label_70.getbbox(), 'window zoom percentage missing'
        assert ImageChops.difference(label_85, label_70).getbbox(), 'window zoom percentage stayed the same'
        print(f'PASS: window zoom OSD placement, fixed size, input and timeout ({scale}x)')
    finally:
        stop_process(client)


def run():
    with tempfile.TemporaryDirectory(prefix='rediwm-zoom-osd-') as directory:
        tmp = Path(directory)
        scale = float(os.getenv('REDIWM_TEST_SCALE', '1'))
        proc, log = spawn_compositor(tmp, scale=str(scale),
            renderer=os.getenv('REDIWM_TEST_RENDERER', 'gles2'),
            config_content='''[compositor]
xwayland = false
mini_map_enabled = false
focus_zoom = "keep"
zoom_steps = [1.5, 1.0, 0.85, 0.70, 0.55]
camera_zoom_min = 0.55
camera_zoom_max = 2.0
[desktop]
enabled = false
[animations]
enabled = false
[input]
''', env_extra={'DBUS_SESSION_BUS_ADDRESS': '',
                'XDG_CONFIG_HOME': str(tmp/'config'), 'XDG_CACHE_HOME': str(tmp/'cache')})
        try:
            with IPCClient(tmp) as ipc:
                ipc.wait_for('wallpaper_presented', timeout_ms=10000)
                output = ipc.get_outputs()[0]
                w, h = output['logical_width'], output['logical_height']
                x = (w - 320)//2
                y = h - output['bottom_exclusion'] - 80
                box = tuple(round(v*scale) for v in (x, y, x+320, y+60))
                ipc.move_cursor(10, 10)

                def capture():
                    ipc.wait_for_frame()
                    (tmp/'shot.png').unlink(missing_ok=True)
                    ipc.screenshot(path=str(tmp/'shot.png'))
                    with Image.open(tmp/'shot.png') as image:
                        return image.convert('RGB')

                def check_meter(percent):
                    frame = capture()
                    shot = frame.crop(box)
                    row = [shot.getpixel((px, round(30*scale)))
                           for px in range(round(54*scale), round(236*scale))]
                    red = sum(r > 170 and r > g*2 and r > b*2 for r, g, b in row)
                    assert abs(red - 182*scale*percent/100) <= 3, (percent, red)
                    label = shot.crop(tuple(round(v*scale) for v in (248, 14, 308, 46)))
                    assert sum(min(label.getpixel((px, py))) > 180
                               for py in range(label.height) for px in range(label.width)) > 20*scale, 'zoom percentage missing'
                    return frame

                def check_level(percent):
                    assert ipc.action('get_camera')['zoom_percent'] == percent
                    frame = check_meter(percent)
                    assert ipc.get_input_state() == focus, 'zoom OSD changed input focus'
                    assert ipc.hit_test(x+160, y+30)['target_type'] == beneath, 'OSD intercepted input'
                    if preview := os.getenv('REDIWM_OSD_PREVIEW'):
                        folder = Path(preview)
                        folder.mkdir(parents=True, exist_ok=True)
                        frame.crop(box).save(folder/f'zoom-{percent}-{scale}.png')
                    return frame

                baseline = capture()
                patch = round(60 * scale)
                clear_corner = baseline.crop((0, 0, patch, patch))

                def corner_marks(frame):
                    diff = ImageChops.difference(frame, baseline)
                    bottom = round((h - output['bottom_exclusion']) * scale)
                    # Orient each patch like the upper-left mark and check both
                    # arms and the clear interior of the L against the wallpaper.
                    marks = []
                    for right, lower in ((False, False), (True, False), (False, True), (True, True)):
                        x0 = diff.width - patch if right else 0
                        y0 = bottom - patch if lower else 0
                        image = diff.crop((x0, y0, x0 + patch, y0 + patch))
                        if right:
                            image = ImageOps.mirror(image)
                        if lower:
                            image = ImageOps.flip(image)
                        ink = image.convert('L').point(lambda c: 255 if c > 18 else 0)
                        bounds = ink.getbbox()
                        assert bounds is not None, (right, lower)
                        x, y, end_x, end_y = bounds
                        assert end_x - x > 20 * scale and end_y - y > 20 * scale, bounds
                        inset = round(8 * scale)
                        assert ink.crop((x + inset, y, end_x, y + inset)).getbbox()
                        assert ink.crop((x, y + inset, x + inset, end_y)).getbbox()
                        assert not ink.crop((x + inset, y + inset, end_x, end_y)).getbbox(), bounds
                        marks.append(bounds)
                    return marks
                focus = ipc.get_input_state()
                beneath = ipc.hit_test(x+160, y+30)['target_type']
                corner_hit = ipc.hit_test(7, 7)
                ipc.action('set_zoom', {'percent': 55})
                still_marks = corner_marks(check_level(55))
                assert ipc.hit_test(7, 7) == corner_hit, "zoom frame intercepted input"
                ipc.key(125, True)
                ipc.key(56, True)
                try:
                    for percent in (70, 85, 100, 100, 100):
                        ipc.action('scroll', {'dx': 0, 'dy': -40})
                        # Modifier state is expected to change while held.
                        focus = ipc.get_input_state()
                        check_level(percent)
                finally:
                    ipc.key(56, False)
                    ipc.key(125, False)
                focus = ipc.get_input_state()
                ipc.action('pinch', {'phase': 'begin', 'fingers': 2})
                ipc.action('pinch', {'phase': 'update', 'scale': 3.0})
                live = next(a for a in ipc.action('get_animations') if a['site'] == 'camera.zoom')
                assert live['value'] == 1, live
                ipc.action('pinch', {'phase': 'end'})
                check_level(100)
                time.sleep(1.5)
                hidden = capture()
                assert not ImageChops.difference(baseline.crop(box), hidden.crop(box)).getbbox(), 'meter did not fade out'
                assert not ImageChops.difference(clear_corner, hidden.crop((0, 0, patch, patch))).getbbox(), 'corner did not fade out'
                print(f'PASS: zoom OSD pixels, percentage, input, timeout and 100% cap ({scale}x)')
                # Pin the animation clock and inspect the meter mid-zoom and
                # mid-pinch. The camera target can differ from either sample.
                config = tmp / 'rediwm-config.toml'
                original = config.read_text()
                config.write_text(original.replace('[animations]\nenabled = false', '[animations]\nenabled = true'))
                ipc.reload_config()
                clock = int(time.monotonic() * 1000)
                def tick(dt):
                    nonlocal clock
                    clock += dt
                    ipc.action('set_anim_time', {'ms': clock})
                    ipc.wait_for_frame()
                tick(0)
                ipc.action('set_zoom', {'percent': 55})
                tick(60)
                live = next(a for a in ipc.action('get_animations') if a['site'] == 'camera.zoom')
                percent = round(live['value'] * 100)
                assert 55 < percent < 100, live
                check_meter(percent)
                tick(1500)
                assert corner_marks(check_meter(55)) != still_marks, 'animated corners did not follow zoom'
                ipc.action('pinch', {'phase': 'begin', 'fingers': 2})
                ipc.action('pinch', {'phase': 'update', 'scale': .74/.55})
                check_meter(74)
                time.sleep(1.4)
                tick(400)
                check_meter(74)
                ipc.action('pinch', {'phase': 'end'})
                tick(1500)
                check_level(70)
                ipc.action('set_anim_time', {'ms': None})
                config.write_text(original)
                ipc.reload_config()
                ipc.action("reset_camera")
                check_window_zoom(ipc, tmp, scale, clear_corner)
        except Exception:
            print((tmp/'compositor.log').read_text()[-2500:])
            raise
        finally:
            stop_process(proc)
            log.close()


if __name__ == '__main__':
    run()
