#!/usr/bin/env python3
"""Optional window effects: move glow, minimize and resize ribbons. Private GLES session."""
import os
import signal
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops, ImageDraw
from desktop_zoom import build_client, wait_for
from window_motion import check_motion
from ipc_client import IPCClient, spawn_compositor, stop_process

BASE = '[compositor]\nxwayland = false\n[desktop]\nenabled = false\n'
ON = BASE + '[effects.window_move]\nenabled = true\n'


def assert_idle(ipc, reason):
    # The taskbar clock legitimately repaints on a wall-clock minute tick.
    # Keep the short no-animation-wakeups measurement away from that deadline.
    phase = time.time() % 60
    if phase >= 58:
        time.sleep(60.25 - phase)
    elif phase < .25:
        time.sleep(.25 - phase)
    ipc.wait_for_frame()
    ipc.reset_perf()
    time.sleep(.4)
    idle = ipc.get_perf()
    assert idle["output_commits"] == 0, (reason, idle)


def check_move_fade(ipc, shot, moving, box):
    # Pausing with the button held must hold the glow's shape as well as
    # releasing it. A fading glow can only lose contrast against the background.
    ipc.action("set_anim_time", {"ms": 1600})
    ipc.wait_for_frame()
    held = shot("move-held")
    ipc.action("set_anim_time", {"ms": 1700})
    ipc.wait_for_frame()
    held_later = shot("move-held-later")
    ipc.pointer_button(272, False)
    ipc.action("set_anim_time", {"ms": 1800})
    ipc.wait_for_frame()
    lingering = shot("lingering")
    ipc.action("set_anim_time", {"ms": 1850})
    ipc.wait_for_frame()
    lingering_later = shot("lingering-later")
    ipc.action("set_anim_time", {"ms": 2000})
    ipc.wait_for_frame()
    cleared = shot("move-cleared-quickly")
    ipc.action("set_anim_time", {"ms": 5000})
    ipc.wait_for_frame()
    faded_frame = shot("faded", None)
    faded = faded_frame.crop(box)
    assert ImageChops.difference(moving, faded).getbbox(), "enabled glow drew no pixels"
    assert ImageChops.difference(held, faded).getbbox(), "paused glow vanished instead of fading"
    assert ImageChops.difference(lingering, faded).getbbox(), "released glow vanished instead of fading"
    # Fractional-scale raster resampling flutters a level while the release's
    # drag-lift fall finishes; a real lingering glow would be far brighter.
    cleared_change = max(peak for _, peak in ImageChops.difference(cleared, faded).getextrema())
    assert cleared_change <= 3, "stopped glow lingered beyond half a second"
    for earlier, later in ((held, held_later), (lingering, lingering_later)):
        before = ImageChops.difference(earlier, faded)
        after = ImageChops.difference(later, faded)
        gained = ImageChops.subtract(after, before)
        assert max(peak for _, peak in gained.getextrema()) <= 3, "stationary drag glow changed shape instead of just fading"
    return faded_frame, faded


def check_minimize(ipc, win, shot, tmp, mixed, scale):
    ipc.action("set_anim_time", {"ms": 11000})
    ipc.minimize(win["id"])
    assert ipc.get_windows()[0]["is_minimized"]
    first = shot("minimize-start", None)
    ipc.action("set_anim_time", {"ms": 11320})
    ipc.wait_for_frame()
    middle = shot("minimize-middle", None)
    ipc.action("set_anim_time", {"ms": 12000})
    ipc.wait_for_frame()
    finished = shot("minimize-finished", None)
    body = tuple(round(v * scale) for v in (win["x"], win["y"], win["x"] + win["width"], win["y"] + win["height"]))
    assert ImageChops.difference(first.crop(body), finished.crop(body)).getbbox(), "minimize lost its snapshot"
    assert ImageChops.difference(middle.crop(body), finished.crop(body)).getbbox(), "minimize ribbon vanished before completion"
    assert ImageChops.difference(first, middle).getbbox(), "window did not deform"
    # No stale pixels or live effect frames after the real-time clock resumes.
    ipc.action("set_anim_time", {"ms": None})
    time.sleep(1)
    assert_idle(ipc, "minimize did not return to idle")
    ipc.restore(win["id"])
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    time.sleep(.3)
    # Restore while the snapshot is alive: no second ghost of the window.
    ipc.action("set_anim_time", {"ms": 13000})
    ipc.minimize(win["id"])
    ipc.action("set_anim_time", {"ms": 13300})
    ipc.wait_for_frame()
    ipc.restore(win["id"])
    ipc.action("set_anim_time", {"ms": 15000})
    ipc.wait_for_frame()
    restored = shot("minimize-restored", None)
    (tmp / "rediwm-config.toml").write_text(BASE + mixed)
    ipc.reload_config()
    ipc.wait_for_frame()
    assert ImageChops.difference(restored, shot("minimize-restored-clean", None)).getbbox() is None
    # Independent opt-out and reduced motion both suppress the snapshot.
    for index, suffix in enumerate(('[effects.window_minimize]\nenabled = false\n',
                                   '[animations]\nreduced_motion = "on"\n')):
        (tmp / "rediwm-config.toml").write_text(ON + mixed + suffix)
        ipc.reload_config()
        ipc.action("set_anim_time", {"ms": 16000})
        ipc.minimize(win["id"])
        ipc.action("set_anim_time", {"ms": 16320})
        ipc.wait_for_frame()
        disabled = shot(f"minimize-suppressed-{index}", None)
        ipc.action("set_anim_time", {"ms": 18000})
        ipc.wait_for_frame()
        assert ImageChops.difference(disabled, shot(f"minimize-suppressed-later-{index}", None)).getbbox() is None
        ipc.restore(win["id"])
    # Minimizing can own the shader by itself, and reload erases a live sheet.
    (tmp / "rediwm-config.toml").write_text(BASE + mixed + '[effects.window_minimize]\nenabled = true\n')
    ipc.reload_config()
    ipc.action("set_anim_time", {"ms": 20000})
    ipc.minimize(win["id"])
    ipc.action("set_anim_time", {"ms": 20320})
    ipc.wait_for_frame()
    separate = shot("minimize-only", None)
    (tmp / "rediwm-config.toml").write_text(BASE + mixed)
    ipc.reload_config()
    ipc.wait_for_frame()
    erased = shot("minimize-canceled", None)
    assert ImageChops.difference(separate.crop(body), erased.crop(body)).getbbox()
    ipc.action("set_anim_time", {"ms": 22000})
    ipc.wait_for_frame()
    assert ImageChops.difference(erased, shot("minimize-canceled-later", None)).getbbox() is None
    ipc.restore(win["id"])
    (tmp / "rediwm-config.toml").write_text(ON + mixed)
    ipc.reload_config()
    ipc.action("set_anim_time", {"ms": None})


def check_resize(ipc, win, shot, move, tmp, mixed, scale, process):
    ipc.action("move_window_to", {"id": win["id"], "x": 120, "y": 80})
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    config = BASE + mixed + '[effects.window_resize]\nenabled = true\n'
    for index, (edge, dx, dy) in enumerate((("se", 50, 30), ("nw", -35, -25), ("e", 60, 0), ("se", -45, -35))):
        (tmp / "rediwm-config.toml").write_text(config)
        ipc.reload_config()
        win = ipc.get_windows()[0]
        target_w = win["width"] + (-dx if edge == "nw" else dx)
        target_h = win["height"] + (-dy if edge == "nw" else dy)
        x = win["x"] - 2 if edge == "nw" else win["x"] + win["width"] + 2
        y = win["y"] - 2 if edge == "nw" else win["y"] + (win["height"] + 2 if edge == "se" else win["height"] / 2)
        start = 30000 + index * 6000
        ipc.action("set_anim_time", {"ms": start})
        move(x, y)
        ipc.pointer_button(272, True)
        assert ipc.get_input_state()["cursor_mode"] == "resize", edge
        ipc.action("set_anim_time", {"ms": start + 100})
        move(x + dx, y + dy)
        ipc.wait_for_frame()
        assert ipc.get_windows()[0]["width"] == win["width"], "window jumped to the pointer"
        if edge == "e":
            before = shot("resize-edge-grab", None)
            move(x + dx, y + 65)
            ipc.wait_for_frame()
            slid = ipc.get_windows()[0]
            assert (slid["width"], slid["height"]) == (win["width"], win["height"]), "sliding along the edge changed the size"
            after = shot("resize-edge-slid", None)
            for center, lit, dimmed in ((y, before, after), (y + 65, after, before)):
                region = tuple(round(v * scale) for v in (x + dx - 3, center - 3, x + dx + 4, center + 4))
                change = ImageChops.subtract(lit.crop(region), dimmed.crop(region))
                assert change.getextrema()[0][1] > 20, "resize outline did not follow the pointer along the edge"
        ipc.action("set_anim_time", {"ms": start + 140})
        resized = wait_for(lambda: current if abs((current := ipc.get_windows()[0])["width"] - win["width"]) > 2 else None,
                           "lagging resize did not advance")
        assert min(win["width"], target_w) + 2 < resized["width"] < max(win["width"], target_w) - 2, "resize has no visible lag"
        ipc.wait_for_frame()
        active = shot(f"resize-{edge}-{index}", None)
        # Release during the lag must keep easing, including fixed top/left edges.
        ipc.pointer_button(272, False)
        assert abs(ipc.get_windows()[0]["width"] - target_w) > 2
        ipc.action("set_anim_time", {"ms": start + 2000})
        ipc.wait_for("window_geometry_settled", window_id=win["id"])
        final = ipc.get_windows()[0]
        assert final["width"] == target_w
        assert final["height"] == target_h
        if edge == "nw":
            assert final["x"] + final["width"] == win["x"] + win["width"]
            assert final["y"] + final["height"] == win["y"] + win["height"]
        (tmp / "rediwm-config.toml").write_text(BASE + mixed)
        ipc.reload_config()
        ipc.wait_for_frame()
        clean = shot(f"resize-{edge}-{index}-clean", None)
        diff = ImageChops.difference(active, clean)
        assert diff.getbbox(), (edge, "no elastic resize membrane")

    # Fade while still held, resume on motion, then cancel through window detach.
    (tmp / "rediwm-config.toml").write_text(config)
    ipc.reload_config()
    win = ipc.get_windows()[0]
    x, y = win["x"] + win["width"] + 2, win["y"] + win["height"] + 2
    ipc.action("set_anim_time", {"ms": 50000})
    move(x, y)
    ipc.pointer_button(272, True)
    ipc.action("set_anim_time", {"ms": 50100})
    move(x + 20, y + 15)
    ipc.wait_for_frame()
    ipc.action("set_anim_time", {"ms": 54000})
    ipc.wait_for_frame()
    held = shot("resize-held-idle", None)
    ipc.action("set_anim_time", {"ms": None})
    time.sleep(.8)
    assert_idle(ipc, "stationary resize kept waking")
    ipc.action("set_anim_time", {"ms": 54100})
    move(x + 35, y + 20)
    ipc.wait_for_frame()
    ipc.minimize(win["id"])
    assert ipc.get_input_state()["cursor_mode"] == "passthrough"
    ipc.pointer_button(272, False)
    ipc.restore(win["id"])
    ipc.action("set_anim_time", {"ms": 56000})
    ipc.wait_for_frame()
    canceled = shot("resize-canceled", None)
    (tmp / "rediwm-config.toml").write_text(BASE + mixed)
    ipc.reload_config()
    ipc.wait_for_frame()
    assert ImageChops.difference(canceled, shot("resize-canceled-clean", None)).getbbox() is None
    assert held.size == canceled.size
    # Releasing a fresh resize fades the sheet and stops output wakeups.
    (tmp / "rediwm-config.toml").write_text(ON + mixed)
    ipc.reload_config()
    win = ipc.get_windows()[0]
    x, y = win["x"] + win["width"] + 2, win["y"] + win["height"] / 2
    ipc.action("set_anim_time", {"ms": 57000})
    move(x, y)
    ipc.pointer_button(272, True)
    ipc.action("set_anim_time", {"ms": 57100})
    move(x + 20, y)
    ipc.wait_for_frame()
    ipc.pointer_button(272, False)
    ipc.action("set_anim_time", {"ms": 57200})
    ipc.wait_for_frame()
    release = shot("resize-release", None)
    ipc.action("set_anim_time", {"ms": 59000})
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    assert ImageChops.difference(release, shot("resize-release-faded", None)).getbbox()
    assert ipc.get_windows()[0]["width"] == win["width"] + 20

    check_resize_settlement(ipc, move, tmp, mixed, config, process)


def check_resize_settlement(ipc, move, tmp, mixed, config, process):
    # A late pre-release ack must not discard the pending final size/anchor.
    win = ipc.get_windows()[0]
    x, y = win["x"] - 2, win["y"] - 2
    ipc.action("set_anim_time", {"ms": 60000})
    move(x, y)
    ipc.pointer_button(272, True)
    process.send_signal(signal.SIGSTOP)
    try:
        ipc.action("set_anim_time", {"ms": 60100})
        move(x - 25, y - 20)
        ipc.action("set_anim_time", {"ms": 60150})
        ipc.wait_for_frame()
        ipc.pointer_button(272, False)
        ipc.action("set_anim_time", {"ms": 65000})
        ipc.wait_for_frame()
    finally:
        process.send_signal(signal.SIGCONT)
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    final = ipc.get_windows()[0]
    assert final["width"] == win["width"] + 25 and final["height"] == win["height"] + 20
    assert final["x"] + final["width"] == win["x"] + win["width"]
    assert final["y"] + final["height"] == win["y"] + win["height"]
    # Reloading during a lag immediately releases the final requested size;
    # reduced motion starts with ordinary, immediate resize behavior.
    for index, reduced in enumerate((False, True)):
        (tmp / "rediwm-config.toml").write_text(config + ('[animations]\nreduced_motion = "on"\n' if reduced else ''))
        ipc.reload_config()
        win = ipc.get_windows()[0]
        x, y = win["x"] + win["width"] + 2, win["y"] + win["height"] / 2
        stamp = 70000 + index * 4000
        ipc.action("set_anim_time", {"ms": stamp})
        move(x, y)
        ipc.pointer_button(272, True)
        move(x + 15, y)
        ipc.wait_for_frame()
        if not reduced:
            assert ipc.get_windows()[0]["width"] == win["width"]
            (tmp / "rediwm-config.toml").write_text(BASE + mixed)
            ipc.reload_config()
        wait_for(lambda: ipc.get_windows()[0]["width"] == win["width"] + 15, "resize opt-out retained lag")
        ipc.pointer_button(272, False)
        ipc.action("set_anim_time", {"ms": stamp + 1000})
        ipc.wait_for("window_geometry_settled", window_id=win["id"])
    (tmp / "rediwm-config.toml").write_text(ON + mixed)
    ipc.reload_config()
    ipc.action("set_anim_time", {"ms": None})
    time.sleep(1)
    assert_idle(ipc, "resize effect kept waking after release")


def check_shell_resize(ipc, move):
    # Settings applies its size synchronously and has no client ack to finish
    # settlement. It must use the same lag and preserve the fixed right edge.
    ipc.open_control_center()
    win = wait_for(lambda: next((w for w in ipc.get_windows() if w.get("app_id") == "rediwm-settings"), None), "Settings did not map")
    ipc.action("move_window_to", {"id": win["id"], "x": 40, "y": 20})
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    win = next(w for w in ipc.get_windows() if w["id"] == win["id"])
    ipc.action("set_anim_time", {"ms": 80000})
    move(win["x"] - 2, win["y"] + 80)
    ipc.pointer_button(272, True)
    assert ipc.get_input_state()["cursor_mode"] == "resize"
    ipc.action("set_anim_time", {"ms": 80100})
    move(win["x"] - 17, win["y"] + 80)
    ipc.wait_for_frame()
    current = next(w for w in ipc.get_windows() if w["id"] == win["id"])
    assert current["width"] == win["width"], "shell resize skipped lag"
    ipc.action("set_anim_time", {"ms": 80140})
    ipc.wait_for_frame()
    current = next(w for w in ipc.get_windows() if w["id"] == win["id"])
    assert win["width"] < current["width"] < win["width"] + 15
    ipc.pointer_button(272, False)
    ipc.action("set_anim_time", {"ms": 82000})
    ipc.wait_for("window_geometry_settled", window_id=win["id"])
    current = next(w for w in ipc.get_windows() if w["id"] == win["id"])
    assert current["width"] == win["width"] + 15
    assert current["x"] + current["width"] == win["x"] + win["width"]
    ipc.action("close_window", {"id": win["id"]})
    ipc.action("set_anim_time", {"ms": 84000})
    wait_for(lambda: all(w["id"] != win["id"] for w in ipc.get_windows()), "Settings did not close")
    ipc.action("set_anim_time", {"ms": None})


def check_ghost_trails(ipc, tmp, display, shot, move):
    """Compare the same exposed strip during a fast drag and after its ghosts clear."""
    config = tmp / "rediwm-config.toml"
    options = "ghost_trails = true\ndrag_feedback = false\n"
    enabled = BASE.replace("[desktop]", options + "[desktop]") + '[animations]\nreduced_motion = "off"\n'
    config.write_text(enabled)
    ipc.reload_config()
    client = subprocess.Popen([str(tmp / "client"), "--app-id", "ghost-source"], env=dict(
        os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display, REDIWM_TEST_DECORATION="server"),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wid = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["app_id"] == "ghost-source"), None),
                       "ghost client did not map")
        ipc.wait_for("window_geometry_settled", window_id=wid)
        clock = int(time.monotonic() * 1000) + 1000

        def step(ms):
            ipc.action("set_anim_time", {"ms": clock + ms})
            ipc.wait_for_frame()

        step(0)
        frame = ipc.get_window_debug(wid)["chrome_box"]
        # Grab the titlebar and sample the exposed blue client area behind the left edge.
        x, y = frame["x"] + frame["width"] // 4, frame["y"] + 15
        move(x, y)
        ipc.pointer_button(272, True)
        step(20)
        move(x + 168, y)
        ipc.wait_for_frame()
        fast = shot("ghost-fast", None)
        moved = ipc.get_window_debug(wid)["chrome_box"]
        assert moved["x"] == frame["x"] + 168, (frame, moved)
        row = moved["y"] + moved["height"] * 3 // 4
        assert ipc.hit_test(moved["x"] - 42, row)["window_id"] is None, "ghost intercepted input"
        step(230)
        fading = shot("ghost-fading", None)
        step(460)
        rest = shot("ghost-still", None)

        def contrast(image):
            diff = ImageChops.difference(image, rest)
            return [diff.getpixel((moved["x"] - distance, row))[2] for distance in (14, 42, 70, 98, 126)]

        levels = contrast(fast)
        assert levels[0] > levels[1] > levels[2] > levels[3] > levels[4] == 0, levels
        assert all(0 < faded < peak for faded, peak in zip(contrast(fading)[:4], levels[:4]))
        step(500)
        move(x + 178, y)
        ipc.wait_for_frame()
        slow = shot("ghost-slow", None)
        step(600)
        assert not ImageChops.difference(slow, shot("ghost-slow-rest", None)).getbbox(), "slow drag left ghosts"
        # A release lets the four copies fade. Reduced motion clears them immediately.
        step(620)
        move(x + 346, y)
        ipc.wait_for_frame()
        ipc.pointer_button(272, False)
        step(830)
        released = shot("ghost-released", None)
        config.write_text(enabled.replace('reduced_motion = "off"', 'reduced_motion = "on"'))
        ipc.reload_config()
        ipc.wait_for_frame()
        cleared = shot("ghost-reduced", None)
        left = ipc.get_window_debug(wid)["chrome_box"]["x"]
        strip = (left - 110, row - 10, left - 35, row + 10)
        assert ImageChops.difference(released, cleared).crop(strip).getbbox(), "missing release trail"
        step(950)
        assert not ImageChops.difference(cleared, shot("ghost-end", None)).crop(strip).getbbox()
    finally:
        stop_process(client)
        ipc.action("set_anim_time", {"ms": None})


def check_crt(ipc, tmp, display, shot):
    """The center of the live frame is the CRT beam's origin in both directions."""
    config = tmp / "rediwm-config.toml"
    options = "crt_power_on = true\ncrt_shutdown = true\nclose_smoke = true\n"
    config.write_text(BASE.replace("[desktop]", options + "[desktop]") + '[animations]\nreduced_motion = "off"\n')
    ipc.reload_config()
    clock = int(time.monotonic() * 1000) + 1000

    def step(ms):
        ipc.action("set_anim_time", {"ms": clock + ms})
        ipc.wait_for_frame()

    step(0)
    empty = shot("crt-empty", None)
    client = subprocess.Popen([str(tmp / "client"), "--app-id", "crt-client"], env=dict(
        os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display, REDIWM_TEST_DECORATION="server"),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wid = wait_for(lambda: next((w["id"] for w in ipc.get_windows() if w["app_id"] == "crt-client"), None),
                       "CRT client did not map")
        frame = ipc.get_window_debug(wid)["chrome_box"]
        width, height = frame["width"], frame["height"]
        x, y = frame["x"], frame["y"]
        body = (x, y, x + width, y + height)

        def capture(name, ms):
            step(ms)
            return ImageChops.difference(empty, shot("crt-" + name, None)).crop(body)

        def verify(name, start, opening):
            samples = (("dot", 65), ("line", 195), ("picture", 290))
            for stage, offset in samples if opening else reversed(samples):
                image = capture(name + "-" + stage, start + (offset if opening else 390 - offset))
                bounds = image.getbbox()
                assert bounds, (name, stage, "missing")
                left, top, right, bottom = bounds
                assert abs(left + right - width) <= 4 and abs(top + bottom - height) <= 18, (name, stage, bounds)
                if stage == "dot":
                    assert right - left < width / 4 and bottom - top < height / 4, (name, bounds)
                elif stage == "line":
                    assert right - left > width * .8 and bottom - top < height / 4, (name, bounds)
                else:
                    assert height / 3 < bottom - top < height * .75, (name, bounds)
                    assert image.crop((0, height // 2, width, height * 2 // 3)).getbbox(), "lost client pixels"
            settled = capture(name + "-end", start + 500)
            assert bool(settled.getbbox()) == opening, (name, settled.getbbox())

        verify("open", 0, True)
        ipc.minimize(wid)
        verify("minimize", 500, False)
        ipc.restore(wid)
        verify("restore", 1000, True)
        ipc.minimize(wid)
        step(1600)
        ipc.restore(wid)
        # A quick reversal resumes at the partially collapsed picture.
        resumed = capture("reversed", 1620).getbbox()
        assert resumed and resumed[3] - resumed[1] > height / 2, resumed
        step(2000)
        ipc.action("close_window", {"id": wid})
        ipc.wait_for("window_closed", window_id=wid)
        verify("close", 2000, False)
    finally:
        stop_process(client)
        ipc.action("set_anim_time", {"ms": None})


def run():
    scale = float(os.environ.get("REDIWM_TEST_SCALE", "1"))
    with tempfile.TemporaryDirectory(prefix="rediwm-ribbons-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        outputs = os.environ.get("REDIWM_TEST_OUTPUTS", "1")
        mixed = ('[[outputs]]\nname = "HEADLESS-1"\nscale = 1\n' +
                 '[[outputs]]\nname = "HEADLESS-2"\nscale = 1.5\n') if outputs == "2" else ""
        process, log = spawn_compositor(tmp, scale="auto" if mixed else str(scale), outputs=outputs,
            config_content=ON + mixed, binary=os.environ.get("REDIWM_TEST_BINARY"), env_extra={
            "HOME": str(tmp), "XDG_CONFIG_HOME": str(tmp / "config"),
            "XDG_DATA_HOME": str(tmp / "data"), "XDG_CACHE_HOME": str(tmp / "cache"),
            "DBUS_SESSION_BUS_ADDRESS": "", "WLR_RENDERER_ALLOW_SOFTWARE": "1",
        })
        client = None
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                # Headless output creation order can put HEADLESS-2 on the
                # left. Crop using the selected output's actual raster scale.
                capture_output = min(ipc.get_outputs(), key=lambda out: out["x"])
                scale = capture_output["scale"]

                def move(x, y):
                    for out in ipc.get_outputs():
                        if out["x"] <= x < out["x"] + out["logical_width"] and out["y"] <= y < out["y"] + out["logical_height"]:
                            return ipc.move_cursor(round(x - out["x"]), round(y - out["y"]), output=out["name"])
                    raise AssertionError(("pointer outside layout", x, y))
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*")
                                                 if not p.name.endswith(".lock")), None), "display unavailable")
                client = subprocess.Popen([str(tmp / "client")], env=dict(os.environ,
                    XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display, REDIWM_TEST_DECORATION="server"),
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                win = wait_for(lambda: next(iter(ipc.get_windows()), None), "window unavailable")
                ipc.action("move_window_to", {"id": win["id"], "x": 100, "y": 140})
                ipc.wait_for("window_geometry_settled", window_id=win["id"])
                time.sleep(.4)
                ipc.action("set_anim_time", {"ms": 1000})
                move(180, 160)
                ipc.action("pointer_button", {"button": 272, "pressed": True})
                for step in range(1, 25):
                    ipc.action("set_anim_time", {"ms": 1000 + step * 20})
                    move(180 + step * 10, 160)
                    ipc.wait_for_frame()
                win = ipc.get_windows()[0]
                assert win["x"] > 300, ("glow intercepted the move", win)
                # Compare a band just outside the right edge: it holds the
                # perimeter glow and stays clear of the frame and the pointer
                # (over the titlebar). The window never moves between these
                # shots, so its ordinary shadow sits identically in both and
                # cancels out of every diff.
                box = tuple(round(v * scale) for v in (win["x"] + win["width"] + 2,
                    win["y"] + 80, win["x"] + win["width"] + 20, win["y"] + win["height"] - 30))

                def shot(name, region=box):
                    path = tmp / f"{name}.png"
                    ipc.screenshot(path=str(path), output=capture_output["name"])
                    if os.environ.get("REDIWM_TEST_ARTIFACT_DIR"):
                        dest = Path(os.environ["REDIWM_TEST_ARTIFACT_DIR"])
                        dest.mkdir(parents=True, exist_ok=True)
                        (dest / f"ribbon-{name}-{scale}.png").write_bytes(path.read_bytes())
                    frame = Image.open(path).convert("RGB")
                    if region is None:
                        # The taskbar clock uses wall time, independently of the
                        # pinned animation clock. Keep minute ticks out of diffs.
                        ImageDraw.Draw(frame).rectangle((frame.width - round(120 * scale),
                            frame.height - round(44 * scale), frame.width, frame.height), fill=(0, 0, 0))
                    return frame.crop(region)

                moving_frame = shot("moving", None)
                moving = moving_frame.crop(box)
                faded_frame, faded = check_move_fade(ipc, shot, moving, box)
                # Negative: nothing may draw where the corner flame trails and
                # their connecting sheet used to live. The region stops 35 px
                # short of the frame so the glow's reach stays out of it.
                trail_box = tuple(round(v * scale) for v in (max(0, win["x"] - 420),
                    max(0, win["y"] - 60), win["x"] - 35, win["y"] + win["height"] + 60))
                assert ImageChops.difference(moving_frame.crop(trail_box), faded_frame.crop(trail_box)).getbbox() is None, \
                    "corner flame trails remain"
                sheet_box = tuple(round(v * scale) for v in (win["x"] - 100,
                    win["y"] + win["height"] * .36, win["x"] - 60, win["y"] + win["height"] * .64))
                assert ImageChops.difference(moving_frame.crop(sheet_box), faded_frame.crop(sheet_box)).getbbox() is None, \
                    "connecting sheet remains"
                # Opposite the pointer, away from the titlebar: the exterior
                # frame halo must light up here too, then disappear.
                edge_box = tuple(round(v * scale) for v in (win["x"] + win["width"] + 2,
                    win["y"] + 80, win["x"] + win["width"] + 18, win["y"] + win["height"] - 30))
                edge = ImageChops.difference(moving_frame.crop(edge_box), faded_frame.crop(edge_box))
                assert edge.getextrema()[0][1] > 20, "dragged frame has no visible border glow"
                check_minimize(ipc, win, shot, tmp, mixed, scale)
                (tmp / "rediwm-config.toml").write_text(BASE + mixed)
                ipc.reload_config()
                ipc.wait_for_frame()
                disabled = shot("disabled")
                assert ImageChops.difference(faded, disabled).getbbox() is None, "glow left stale pixels"
                ipc.action("pointer_button", {"button": 272, "pressed": False})
                ipc.action("set_anim_time", {"ms": None})
                time.sleep(1)
                assert_idle(ipc, "disabled effect kept rendering")

                # A stationary interval must not end the effect: moving again
                # relights the glow, a direction change keeps it lit, and
                # reduced motion suppresses it mid-drag.
                (tmp / "rediwm-config.toml").write_text(ON + mixed)
                ipc.reload_config()
                ipc.action("set_anim_time", {"ms": 2500})
                move(win["x"] + 80, win["y"] + 20)
                ipc.action("pointer_button", {"button": 272, "pressed": True})
                for step in range(1, 5):
                    ipc.action("set_anim_time", {"ms": 2500 + step * 20})
                    move(win["x"] + 80 + step * 15, win["y"] + 20)
                    ipc.wait_for_frame()
                moved = ipc.get_windows()[0]
                band = tuple(round(v * scale) for v in (moved["x"] + moved["width"] + 2,
                    moved["y"] + 80, moved["x"] + moved["width"] + 20, moved["y"] + moved["height"] - 30))
                ipc.action("set_anim_time", {"ms": 2600})
                ipc.wait_for_frame()
                relit = shot("move-relit", None)
                ipc.action("set_anim_time", {"ms": 4300})
                ipc.wait_for_frame()
                unlit = shot("move-relit-faded", None)
                assert ImageChops.difference(relit.crop(band), unlit.crop(band)).getextrema()[0][1] > 20, \
                    "glow did not relight after a stationary interval"
                for step in range(1, 5):
                    ipc.action("set_anim_time", {"ms": 6100 + step * 20})
                    move(win["x"] + 140 - step * 15, win["y"] + 20)
                    ipc.wait_for_frame()
                ipc.action("set_anim_time", {"ms": 6200})
                ipc.wait_for_frame()
                reversed_frame = shot("move-reversed", None)
                ipc.action("set_anim_time", {"ms": 8000})
                ipc.wait_for_frame()
                reversed_faded = shot("move-reversed-faded", None)
                assert ImageChops.difference(reversed_frame.crop(box), reversed_faded.crop(box)).getextrema()[0][1] > 20, \
                    "direction change interrupted the glow"
                (tmp / "rediwm-config.toml").write_text(ON + mixed + '[animations]\nreduced_motion = "on"\n')
                ipc.reload_config()
                ipc.wait_for_frame()
                for step in range(1, 5):
                    ipc.action("set_anim_time", {"ms": 8100 + step * 20})
                    move(win["x"] + 80 + step * 15, win["y"] + 20)
                    ipc.wait_for_frame()
                suppressed = shot("move-reduced", None)
                (tmp / "rediwm-config.toml").write_text(BASE + mixed)
                ipc.reload_config()
                ipc.wait_for_frame()
                suppressed_clean = shot("move-reduced-clean", None)
                final = ipc.get_windows()[0]
                band = tuple(round(v * scale) for v in (final["x"] + final["width"] + 2,
                    final["y"] + 80, final["x"] + final["width"] + 20, final["y"] + final["height"] - 30))
                assert ImageChops.difference(suppressed.crop(band), suppressed_clean.crop(band)).getbbox() is None, \
                    "reduced motion kept drawing the move glow"
                ipc.action("pointer_button", {"button": 272, "pressed": False})
                ipc.action("set_anim_time", {"ms": None})
                time.sleep(1)
                assert_idle(ipc, "reduced-motion move glow kept waking")
                win = ipc.get_windows()[0]

                # Re-enable and destroy during a move: no retained window pointers.
                (tmp / "rediwm-config.toml").write_text(ON + mixed)
                ipc.reload_config()
                if mixed:
                    boundary = sorted(ipc.get_outputs(), key=lambda out: out["x"])[1]["x"]
                    ipc.action("move_window_to", {"id": win["id"], "x": boundary - 180, "y": 140})
                    ipc.wait_for("window_geometry_settled", window_id=win["id"])
                    win = ipc.get_windows()[0]
                ipc.action("set_anim_time", {"ms": 6000})
                move(win["x"] + 80, win["y"] + 20)
                ipc.action("pointer_button", {"button": 272, "pressed": True})
                move(win["x"] + 160, win["y"] + 20)
                ipc.wait_for_frame()
                # Let the grab lift settle first: a full-frame comparison is
                # sensitive to its subpixel window resampling. Then move again
                # so the disable below really erases live glow pixels.
                ipc.action("set_anim_time", {"ms": 6700})
                ipc.wait_for_frame()
                move(win["x"] + 170, win["y"] + 20)
                ipc.wait_for_frame()
                # Disable while pixels are still live, then verify complete erasure.
                (tmp / "rediwm-config.toml").write_text(BASE + mixed)
                ipc.reload_config()
                ipc.wait_for_frame()
                live_disabled = shot("live-disabled", None)
                ipc.action("set_anim_time", {"ms": 10000})
                ipc.wait_for_frame()
                assert ImageChops.difference(live_disabled, shot("live-disabled-later", None)).getbbox() is None
                ipc.action("set_anim_time", {"ms": None})
                (tmp / "rediwm-config.toml").write_text(ON + mixed)
                ipc.reload_config()
                ipc.action("pointer_button", {"button": 272, "pressed": False})
                # The release only ends the grab; the next frame starts the drag
                # lift's fall on the real clock. Pinning the clock before that
                # frame leaves the animation "in the future", never settled.
                ipc.wait_for_frame()
                check_resize(ipc, ipc.get_windows()[0], shot, move, tmp, mixed, scale, client)
                check_shell_resize(ipc, move)
                win = ipc.get_windows()[0]
                move(win["x"] + 80, win["y"] + 20)
                ipc.action("pointer_button", {"button": 272, "pressed": True})
                move(win["x"] + 160, win["y"] + 20)
                ipc.wait_for_frame()
                stop_process(client)
                client = None
                wait_for(lambda: not ipc.get_windows(), "window did not disappear")
                ipc.action("pointer_button", {"button": 272, "pressed": False})
                ipc.wait_for_frame()
                if scale == 1 and not mixed:
                    check_motion(ipc, tmp, display, shot, move, BASE)
                    check_crt(ipc, tmp, display, shot)
                    check_ghost_trails(ipc, tmp, display, shot, move)
                assert process.poll() is None
                assert ipc.get_perf()["output_failed_commits"] == 0
                print(f"PASS: move glow, minimize and resize ribbons draw, cancel, reload and return to idle at scale {scale}")
        except Exception:
            log.flush()
            print(Path(log.name).read_text()[-6000:])
            raise
        finally:
            if client and client.poll() is None:
                stop_process(client)
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
