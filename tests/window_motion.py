"""Window motion and close effects exercised by window_ribbons.py."""
import os
import subprocess
import time

from PIL import Image, ImageChops
from desktop_zoom import wait_for
from ipc_client import stop_process


def check_motion(ipc, tmp, display, shot, move, base):
    """Pin the clock to separate a bent window, its wake and the close smoke."""
    effects = ("window_cloth = true\nliquid_collisions = true\nunderwater = true\n"
               'close_smoke = true\nsmoke_color = "danger"\ndrag_feedback = false\n')
    config = tmp / "rediwm-config.toml"
    config.write_text(base.replace("[desktop]", effects + "[desktop]") + '[animations]\nreduced_motion = "off"\n')
    ipc.reload_config()
    clients = []

    def launch(name, x):
        clients.append(subprocess.Popen([str(tmp / "client"), "--app-id", name], env=dict(
            os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display, REDIWM_TEST_DECORATION="server"),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        wid = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["app_id"] == name), None),
                       f"{name} did not map")
        ipc.action("move_window_to", {"id": wid, "x": x, "y": 140})
        ipc.wait_for("window_geometry_settled", window_id=wid)
        return wid

    def step(ms):
        ipc.action("set_anim_time", {"ms": clock + ms})
        ipc.wait_for_frame()

    try:
        neighbor = launch("collision-target", 600)
        moving = launch("cloth-source", 80)
        clock = int(time.monotonic() * 1000)
        start = ipc.get_window_debug(moving)["chrome_box"]
        target = ipc.get_window_debug(neighbor)["chrome_box"]
        # Drag by the titlebar to bring the two live frame edges into contact.
        x, y = start["x"] + start["width"] // 4, start["y"] + 15
        gap = target["x"] - start["x"] - start["width"]
        assert gap > 0, (start, target)
        step(1000)
        move(x, y)
        ipc.pointer_button(272, True)
        for sample in range(1, 9):
            step(1000 + sample * 24)
            move(x + round((gap + 4) * sample / 8), y)
            ipc.wait_for_frame()
        step(1230)
        bent = shot("cloth", None)
        ipc.pointer_button(272, False)
        step(1540)
        wake = shot("wake", None)
        step(1820)
        lingering = shot("wake-lingering", None)
        step(2500)
        rest = shot("rest", None)
        left = ipc.get_window_debug(moving)["chrome_box"]["x"]
        bottom = start["y"] + start["height"]
        # The free bottom edge bends backward and the neighbor compresses.
        diff = ImageChops.difference(bent, rest)
        assert diff.crop((left - 36, bottom - 60, left - 2, bottom - 10)).getbbox(), "cloth stayed rigid"
        assert diff.crop((target["x"] + 60, bottom - 8, target["x"] + 180, bottom + 10)).getbbox(), "no impact"
        behind = (start["x"] - 40, start["y"], left - 45, bottom)
        water = ImageChops.difference(wake, rest)
        assert water.crop(behind).getbbox(), "wallpaper stayed still"
        assert ImageChops.difference(lingering, rest).crop(behind).getbbox(), "wake faded too soon"
        # The top and bottom wave fronts should extend along the entire
        # original frame, well away from the midpoint of its trailing edge.
        for edge in (start["y"], bottom):
            for fraction in (0.25, 0.75):
                sample_x = start["x"] + round(start["width"] * fraction)
                band = (edge - 115, edge - 45) if edge == start["y"] else (edge + 45, edge + 115)
                change = water.crop((sample_x - 12, band[0], sample_x + 12, band[1]))
                assert max(peak for _, peak in change.getextrema()) > 8, ("missing edge ripple", edge, fraction)

        ipc.action("close_window", {"id": moving})
        ipc.wait_for("window_closed", window_id=moving)
        step(2640)
        puff = shot("smoke", None)
        step(4200)
        gone = shot("smoke-cleared", None)
        center = (left + 60, start["y"] + 40, target["x"] - 50, bottom - 40)
        assert ImageChops.difference(puff, gone).crop(center).getbbox(), "close lost the smoke"
        # The newly focused neighbor must not cover the expanding cloud.
        overlap = (target["x"] + 10, target["y"] + 60, target["x"] + 70, bottom - 45)
        spill = ImageChops.difference(puff, gone).crop(overlap)
        assert max(peak for _, peak in spill.getextrema()) > 15, "smoke behind focused window"
        step(4500)
        assert not ImageChops.difference(gone, shot("settled", None)).crop(center).getbbox()

        # Black stays dark even with white window text. The last client frame
        # breaks up from the top, then the plume sweeps below the window.
        paper = tmp / "smoke-background.png"
        Image.new("RGB", (8, 8), "white").save(paper)
        black = f'move_smoke = true\nclose_smoke = true\nsmoke_color = "black"\nwallpaper = "{paper}"\n'
        config.write_text(base.replace("[desktop]", black + "[desktop]") +
                          '[animations]\nreduced_motion = "off"\n[theme]\nwindow_fg = "#ffffff"\n')
        ipc.reload_config()
        wait_for(lambda: ipc.query("get_wallpaper")["displayed_path"] == str(paper), "white wallpaper")
        check_move_smoke(ipc, neighbor, shot, move, step)
        step(6000)
        frame = ipc.get_window_debug(neighbor)["chrome_box"]
        x, y = frame["x"], frame["y"]
        width, height = frame["width"], frame["height"]
        ipc.action("close_window", {"id": neighbor})
        ipc.wait_for("window_closed", window_id=neighbor)
        step(6030)
        fading = shot("smoke-fade", None)
        step(6140)
        cloud = shot("smoke-black", None)
        step(6240)
        falling = shot("smoke-down", None)
        step(6700)
        clear = shot("smoke-black-cleared", None)
        # The middle of the red band survives the initial top-edge breakup.
        red, green, blue = fading.getpixel((x + width // 2, y + height // 3))
        assert red > max(green, blue) + 80, "window vanished before the smoke covered it"
        core = (x + width * 2 // 5, y + height * 2 // 5, x + width * 3 // 5, y + height * 3 // 5)
        assert clear.crop(core).convert("L").getextrema()[0] > 220, "smoke did not clear"
        assert max(peak for _, peak in cloud.crop(core).getextrema()) < 30, "black smoke lost its dense core"
        below = (x, y + height + 30, x + width, y + height + 120)
        plume = ImageChops.subtract(clear, falling).crop(below)
        assert max(peak for _, peak in plume.getextrema()) > 15, "smoke stayed inside the window"
        config.write_text(base)
        ipc.reload_config()
        wait_for(lambda: ipc.query("get_wallpaper")["displayed_path"] != str(paper), "restore wallpaper")
    finally:
        for child in clients:
            stop_process(child)
        ipc.action("set_anim_time", {"ms": None})


def check_move_smoke(ipc, wid, shot, move, step):
    """A drag hides the frame but preserves its grab and client input region."""
    step(5000)
    ipc.wait_for("window_geometry_settled", window_id=wid)
    frame = ipc.get_window_debug(wid)["chrome_box"]
    width, height = frame["width"], frame["height"]
    # Drag from the titlebar, then reverse direction while the cloud is opaque.
    x, y = frame["x"] + width // 4, frame["y"] + 15
    move(x, y)
    ipc.pointer_button(272, True)
    for sample in range(1, 9):
        step(5000 + sample * 20)
        move(x - sample * 50, y)
        ipc.wait_for_frame()
    for sample in range(1, 7):
        step(5160 + sample * 20)
        move(x - 400 + sample * 55, y)
        ipc.wait_for_frame()
    step(5320)
    moved = ipc.get_window_debug(wid)["chrome_box"]
    left = moved["x"]
    assert left == frame["x"] - 70, "smoke lost the drag"
    row = moved["y"] + height // 2
    assert ipc.hit_test(left + width // 2, row)["window_id"] == wid
    assert ipc.hit_test(left - 50, row)["window_id"] is None, "smoke intercepted input"
    turn = shot("smoke-turn", None)
    step(5560)
    recovery = shot("smoke-recovery", None)
    step(5980)
    held = shot("smoke-held", None)
    ipc.pointer_button(272, False)
    step(5990)
    restored = shot("smoke-restored", None)
    core = (left + 20, moved["y"] + 50, left + width - 20, moved["y"] + height - 20)
    wake = (frame["x"] - 370, row - 80, left - 20, row + 80)
    assert turn.crop(wake).convert("L").getextrema()[0] < 80, "lost the old curl on reversal"
    assert max(high for _, high in ImageChops.difference(recovery, held).crop(core).getextrema()) > 80
    assert not ImageChops.difference(held, restored).crop(core).getbbox(), "window did not reform at rest"
    for fraction in (0.25, 0.75):
        point = (left + round(width * fraction), moved["y"] + round(height * fraction))
        assert max(held.getpixel(point)) > 180, "client did not return while held still"
