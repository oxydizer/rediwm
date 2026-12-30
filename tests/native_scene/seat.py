"""Check protocol delivery at the nested client's committed surface bounds."""
import os
import select
import time


class Observer:
    def __init__(self, process):
        self.process = process
        self.pending = b""
        self.events = []

    def expect(self, prefix):
        deadline = time.monotonic() + 4
        while True:
            if b"\n" not in self.pending:
                timeout = max(0, deadline - time.monotonic())
                assert select.select([self.process.stdout], [], [], timeout)[0], (prefix, self.events)
                chunk = os.read(self.process.stdout.fileno(), 4096)
                assert chunk, (prefix, self.process.poll(), self.events)
                self.pending += chunk
                continue
            raw, self.pending = self.pending.split(b"\n", 1)
            line = raw.decode()
            self.events.append(line)
            if line == prefix or line.startswith(prefix + " "):
                return line

    def drain(self):
        """What there is, without waiting for more than a moment."""
        while b"\n" in self.pending or select.select([self.process.stdout], [], [], .1)[0]:
            if b"\n" not in self.pending:
                chunk = os.read(self.process.stdout.fileno(), 4096)
                assert chunk, self.events[-9:]
                self.pending += chunk
                continue
            line, self.pending = self.pending.split(b"\n", 1)
            self.events.append(line.decode())

    def serial(self, prefix):
        value = int(self.expect(prefix).split()[-1])
        assert value > 0
        return value


def exercise(ipc, identity, bottom, top, launch_overlay):
    # Both SHM surfaces attach at (40,40). Only the top subtracts its
    # first pixel. Check picking through the hole and implicit grab bounds.
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    x, y = box["x"] + 40, box["y"] + 40
    # The bottom client owns a one-pixel subsurface beyond its right edge.
    ipc.move_cursor(x + 5, y)
    bottom.expect("child-enter 0 0")
    after_click = len(bottom.events)
    # Keep the initial overlap order while checking both input regions; the
    # exposed child click is tested after the normal focus-recovery sequence.
    ipc.move_cursor(x, y)
    bottom.expect("enter 0 0")
    ipc.move_cursor(x + 1, y + 1)
    bottom.expect("leave")
    top.expect("enter 1 1")
    ipc.move_cursor(x + 2, y + 1)
    top.expect("motion 2 1")
    ipc.scroll(0, 7)
    top.expect("source 2")  # continuous
    top.expect("axis 0 7")
    top.expect("frame")
    ipc.action("scroll", {"dx": 3, "dy": -5, "finger": True})
    top.expect("source 1")  # finger
    start = len(top.events)
    top.expect("frame")
    assert sorted(top.events[start:-1]) == ["axis 0 -5", "axis 1 3"], top.events[start:]
    ipc.action("scroll", {"dx": 0, "dy": 0, "finger": True})
    top.expect("source 1")
    top.expect("stop 0")
    top.expect("stop 1")
    top.expect("frame")
    assert "focus 0" not in top.events
    ipc.key(30, True)
    bottom.expect("key 30 1")
    ipc.pointer_button(0x110, True)
    bottom.expect("blur")
    top.expect("focus 1")
    press = top.serial("button 272 1")
    ipc.move_cursor(x + 8, y + 1)
    top.expect("motion 8 1")
    ipc.pointer_button(0x110, False)
    assert top.serial("button 272 0") > press
    top.expect("leave")
    ipc.key(30, False)
    top.expect("key 30 0")
    ipc.key(42, True)
    top.expect("mods 1")
    ipc.key_down_up(30)
    down = top.serial("key 30 1")
    assert top.serial("key 30 0") > down
    ipc.key(42, False)
    top.expect("mods 0")
    top.process.terminate()
    top.process.wait(timeout=5)
    bottom.expect("focus 0")
    delivered = [line.split()[:3] for line in bottom.events[after_click:] if line.startswith(("button ", "key ", "axis "))]
    assert delivered == [["key", "30", "1"]], delivered
    ipc.key_down_up(48)
    bottom.expect("key 48 1")
    bottom.expect("key 48 0")
    # Recreate the overlap after the focus-recovery test. The top fixture is
    # visibly different from the red lower window. Give the upper window real
    # keyboard focus, then click only the exposed lower subsurface.
    from desktop_zoom import wait_for
    upper = launch_overlay()

    def pixel(expected):
        ipc.wait_for_frame()
        return ipc.sample_pixels(x + 1, y + 1)["pixels"] == [expected]

    wait_for(lambda: pixel(0xff000101), "new upper window did not cover the lower window")
    ipc.move_cursor(x + 1, y + 1)
    upper.expect("enter 1 1")
    ipc.click()
    bottom.expect("blur")
    # A normal Clint map may have entered before the pointer arrived.
    # Retain the real click and lower-window raise check in either case.
    if "focus 0" not in upper.events:
        upper.expect("focus 0")
    upper.serial("button 272 1")
    upper.serial("button 272 0")
    ipc.move_cursor(x + 5, y)
    bottom.expect("child-enter 0 0")
    upper.expect("leave")
    ipc.pointer_button(0x110, True)
    upper.expect("blur")
    bottom.expect("focus 0")
    press = bottom.serial("button 272 1")
    # The client gets the actual press first; the scene must then move the
    # lower red window above the old hit even while that button is held.
    wait_for(lambda: pixel(0xffff0000), "exposed lower click did not raise its window")
    ipc.pointer_button(0x110, False)
    assert bottom.serial("button 272 0") > press
    ipc.move_cursor(x + 1, y + 1)
    bottom.expect("enter 1 1")
    upper.process.terminate()
    upper.process.wait(timeout=5)
    print("Nested seat passed: regions, drag, scroll, serials, keymap, modifiers, focus recovery and click-to-raise")


def exercise_grabs(ipc, identity, window, root, launch, display, child, work=None):
    from desktop_zoom import wait_for

    ipc.wait_for("window_geometry_settled", window_id=identity)
    parent = ipc.get_window_debug(identity)["client_box"]
    # This raw test surface attaches at (40,40). Its first pixel is the
    # geometry origin. Check the pixels against the live parent client box.
    left, top = parent["x"] + 40, parent["y"] + 40
    primary, secondary = 0x110, 0x111

    def green(x, y):
        ipc.wait_for_frame()
        return ipc.sample_pixels(x, y)["pixels"][0] == 0xff00ff00

    def press(button):
        ipc.move_cursor(left + 1, top + 1)
        ipc.pointer_button(button, True)
        window.expect(f"button {button} 1")
        window.expect("leave")

    wait_for(lambda: green(left, top), "interactive surface missing")
    assert not green(left - 2, top - 1)
    ipc.move_cursor(left + 1, top + 1)
    window.expect("cursor frame")
    wait_for(lambda: ipc.get_input_state()["cursor_source"] == "surface", "parent missing cursor image")
    # The 4x3 cursor's hotspot is its bottom right pixel. Its top left
    # lies outside the green client and must only appear in cursor capture.
    from PIL import Image
    screenshot = root / "cursor.png"
    # IPC screenshots draw a stock arrow. Request the actual cursor from
    # the private parent's screencopy protocol, never the host display.
    capture = launch(["grim", "-c", screenshot], WAYLAND_DISPLAY=display)
    assert capture.wait(timeout=5) == 0
    with Image.open(screenshot) as image:
        actual = image.convert("RGB").getpixel((left - 2, top - 1))
        assert actual == (0, 255, 0), actual
    ipc.click(0x114)
    wait_for(lambda: ipc.get_input_state()["cursor_name"] == "text", "shape did not reach the parent")
    # A reactive popup overhangs the top left, slides onto the work
    # area on maximize, then returns to its original parent-relative box.
    area = work or {"x": 0, "y": 0, "w": parent["width"], "h": parent["height"]}
    assert f"bounds {round(area['w'])} {round(area['h'])}" in window.events, window.events
    assert f"minimize {int(work is not None)}" in window.events, window.events
    middle = 0x112
    ipc.click(0x113)
    window.expect("popup configured -2 -2")
    wait_for(lambda: green(left - 2, top - 2), "grabbed popup missing")
    ipc.click(middle)
    window.expect("popup configured 0 0")
    ipc.click(middle)
    window.expect("popup configured -2 -2")
    ipc.move_cursor(parent["x"] + parent["width"] // 2, parent["y"] + parent["height"] // 2)
    ipc.click(primary)
    window.expect("popup dismissed")
    wait_for(lambda: not green(left - 2, top - 2), "outside click left the grab visible")
    press(primary)
    old = left, top
    left += parent["width"] // 5
    top += parent["height"] // 5
    ipc.move_cursor(left + 1, top + 1)
    wait_for(lambda: green(left, top) and not green(*old), "client move did not follow pointer")
    ipc.pointer_button(primary, False)
    window.expect("enter 1 1")

    press(primary)
    ipc.move_cursor(left + 16, top + 16)
    wait_for(lambda: green(left + 15, top + 15), "second move missing")
    ipc.key_down_up(1)  # Escape restores the starting position.
    ipc.pointer_button(primary, False)
    wait_for(lambda: green(left, top), "Escape did not restore the moved window")

    # Grow from the top left past the client's maximum. The opposite
    # corner stays fixed while the viewport follows the acknowledged size.
    press(secondary)
    window.expect("configure 4 3 resizing")
    ipc.move_cursor(left - 20, top - 20)
    window.expect("configure 18 14 resizing")
    ipc.pointer_button(secondary, False)
    window.expect("configure 18 14 settled")
    right, bottom = left + 4, top + 3
    wait_for(lambda: green(right - 18, bottom - 14) and green(right - 1, bottom - 1)
             and not green(right, bottom - 1) and not green(right - 1, bottom),
             "resize did not preserve the fixed edges")
    if work is not None:
        from desktop import exercise_window_menu
        exercise_window_menu(ipc, identity, window, right - 18, bottom - 14)
    # The client's middle-button handler toggles maximize. Its floating
    # position and committed size must both survive the round trip.
    ipc.move_cursor(right - 2, bottom - 2)
    ipc.click(middle)
    window.expect(f"configure {round(area['w'])} {round(area['h'])} maximized")
    far_x = parent["x"] + round(area["x"] + area["w"]) - 2
    far_y = parent["y"] + round(area["y"] + area["h"]) - 2
    wait_for(lambda: green(far_x, far_y), "maximize did not cover the output")
    exercise_layers(ipc, window, root, launch, child, parent, area)
    ipc.click(middle)
    window.expect("configure 18 14 settled")
    wait_for(lambda: not green(far_x, far_y) and green(right - 18, bottom - 14),
             "unmaximize did not restore floating geometry")
    # The previous resize fixture deliberately limits the client to 18x14.
    # A real drop beyond that maximum must NOT tile or show a preview.
    edge = parent["x"] + parent["width"] - 1
    middle_y = parent["y"] + parent["height"] // 2
    left, top = right - 18, bottom - 14
    press(primary)
    ipc.move_cursor(edge, middle_y)
    wait_for(lambda: green(edge, middle_y) and not green(left, top),
             "size-limited drag unexpectedly previewed a snap")
    ipc.pointer_button(primary, False)
    wait_for(lambda: green(edge, middle_y) and not green(far_x, far_y),
             "size-limited release incorrectly tiled the window")
    # Bring the tiny visible edge back to the previous floating position.
    ipc.move_cursor(edge, middle_y)
    ipc.pointer_button(primary, True)
    window.expect(f"button {primary} 1")
    window.expect("leave")
    ipc.move_cursor(left + 1, top + 1)
    ipc.pointer_button(primary, False)
    wait_for(lambda: green(left, top), "floating window did not move back")
    # Clear the artificial resize limit through the real XDG client; do not
    # weaken compositor size validation to make the test fit.
    ipc.move_cursor(left + 1, top + 1)
    ipc.click(0x117)
    window.expect("limits cleared")

    def tinted(x, y):
        ipc.wait_for_frame()
        pixel = ipc.sample_pixels(x, y)["pixels"][0]
        # The production preview overlays 0x40183b35 on opaque green.
        # GLES/Pixman blending may differ by one least-significant unit.
        return (pixel >> 24 == 255 and
                all(abs(((pixel >> shift) & 255) - value) <= 1
                    for shift, value in ((16, 24), (8, 250), (0, 53))))

    # Now the same real edge grab must show the preview, cancel on Escape,
    # and commit only on release. Pixel checks also prove retirement.
    for cancel in (True, False):
        press(primary)
        ipc.move_cursor(edge, middle_y)
        wait_for(lambda: tinted(edge, middle_y) and not green(left, top),
                 "drag did not show the compositor snap preview")
        if cancel:
            ipc.key_down_up(1)
        ipc.pointer_button(primary, False)
        if cancel:
            wait_for(lambda: green(left, top) and not tinted(edge, middle_y)
                     and not green(edge, middle_y),
                     "Escape failed to restore floating geometry and retire preview")
    half = round(area["w"]) // 2
    window.expect(f"configure {round(area['w']) - half} {round(area['h'])} settled")
    split = parent["x"] + round(area["x"]) + half
    wait_for(lambda: green(split, middle_y) and not green(split - 1, middle_y)
             and green(far_x, far_y) and not tinted(edge, middle_y),
             "right edge did not tile the usable half or retire preview")
    window.process.terminate()
    window.process.wait(timeout=5)
    print("Native grabs passed: move, Escape, constrained top-left resize and final configure")


def exercise_constraints(peer, x, y, move, position=None):
    from desktop_zoom import wait_for

    def command(value, event=None):
        start = len(peer.events)
        peer.process.stdin.write(value + "\n")
        peer.process.stdin.flush()
        peer.expect("ack " + value)
        if event and not any(line.startswith(event) for line in peer.events[start:]):
            peer.expect(event)

    def nudge(dx, dy):
        start = len(peer.events)
        expected = f"relative {dx:.3f} {dy:.3f} {dx:.3f} {dy:.3f}"
        move(dx, dy)
        peer.expect(expected)
        command("sync")
        assert [line for line in peer.events[start:] if line.startswith("relative ")] == [expected]

    command("relative")
    nudge(7, -3)
    command(f"warp main {x} {y}")
    if position:
        wait_for(lambda: position() == (x, y), "client warp did not reach the parent")
    command("lock persistent", "locked")
    start = len(peer.events)
    nudge(40, 25)
    assert not any(line.startswith(("motion ", "enter ", "leave", "unlocked")) for line in peer.events[start:])
    if position:
        assert position() == (x, y), position()
    command(f"hint {x + 1} {y + 1}")
    command("unlock")
    if position:
        wait_for(lambda: position() == (x + 1, y + 1), "unlock did not apply its committed hint")
    command(f"confine oneshot {x} {y} 12 10", "confined")
    nudge(35, 30)
    command("sync")
    px, py = position() if position else tuple(float(v) for v in next(
        line for line in reversed(peer.events) if line.startswith("motion ")).split()[1:])
    assert x <= px <= x + 12 and y <= py <= y + 10, (px, py)
    command("unconfine")
    nudge(20, 20)
    if position:
        wait_for(lambda: position()[0] > x + 12, "confinement survived destruction")
    else:
        command("sync")
        last = next(line for line in reversed(peer.events) if line.startswith("motion "))
        assert float(last.split()[1]) > x + 12, last

def exercise_layers(ipc, window, root, launch, child, parent, area):
    from desktop_zoom import wait_for
    from layer_lifecycle import build_layer_client
    directory = root / "layers"
    directory.mkdir()
    binary = build_layer_client(directory)

    def panel(version):
        return launch([binary, str(version)], WAYLAND_DISPLAY=child)

    def expect(left=0, top=0):
        window.expect(f"configure {round(area['w']) - left} {round(area['h']) - top} maximized")

    def command(value):
        corner.stdin.write(value + "\n")
        corner.stdin.flush()

    # The solid panel requests 60x40 with top/left margins 3/5 and a
    # 40-unit exclusive zone. Verify both its pixels and the window reflow.
    x = parent["x"] + round(area["x"])
    y = parent["y"] + round(area["y"])

    def painted():
        ipc.wait_for_frame()
        return ipc.sample_pixels(x + 5, y + 3)["pixels"] == [0xff203040]

    corner = panel(5)
    expect(top=43)
    wait_for(painted, "corner panel did not map at its requested margins")
    legacy = panel(4)
    expect(top=86)
    command("left")
    expect(left=45, top=43)
    command("unmap")
    expect(top=43)
    wait_for(lambda: not painted(), "unmapped corner panel remained visible")
    command("left")
    expect(left=45, top=43)
    legacy.terminate()
    legacy.wait(timeout=5)
    expect(left=45)
    command("exclusive")
    window.expect("blur")
    command("none")
    window.expect("focus 0")
    corner.terminate()
    corner.wait(timeout=5)
    expect()
    wait_for(lambda: not painted(), "destroyed panel remained visible")
    print("Native layers passed: explicit and inferred edges, focus, unmap, remap and restoration")
