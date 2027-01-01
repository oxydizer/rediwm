"""Simulate KMS with a socketpair. Optional GPU tests use only a render node."""
from contextlib import ExitStack
import argparse
import hashlib
import os
from pathlib import Path
import select
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import time

from fixture_placement import scanout
import orientation
import settings_app
from seat import Observer, exercise_constraints
from desktop import disable_clock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from presentation_time import build_client, parse_presented

OUT = HERE.parents[1] / "zig-out"
TEXT_COLOR = 0xff2299ee
SCALED_COLOR = 0xff44cc22
PITCH = 320 * 4 + 64
SEGMENT = 1 << 20


def fixture_device_key(prefix, label, serial):
    # Build the backend's length-framed key independently of the compositor.
    digest = hashlib.sha256(prefix + struct.pack("<III", 3, 0x1234, 0x5678))
    for field in (label, b"serial", serial, b"00"):
        digest.update(struct.pack("<Q", len(field)) + field)
    return prefix.decode() + digest.hexdigest()


class Scanout:
    def __init__(self, control, storage, server, scenario):
        self.control = control
        self.storage = storage
        self.server = server
        self.scenario = scenario
        self.sequence = 0
        self.submitted = {}

    def event(self, expected):
        message = self.control.recv(128).decode()
        assert message.startswith(expected + " "), (self.scenario, expected, message, self.server.poll())
        value = int(message.split()[1])
        if expected in ("enabled", "queued"):
            # The fixture allocates two consecutive handles per controller.
            assert 1 <= value <= 4
            self.submitted[(value - 1) // 2] = value
        return value

    def complete(self, head=0):
        self.sequence += 1
        seconds, ns = divmod(time.monotonic_ns(), 1_000_000_000)
        self.control.sendall(struct.pack("=IIII", self.sequence, seconds, ns // 1000, head))
        return seconds, ns // 1000 * 1000

    def image(self, index):
        return os.pread(self.storage.fileno(), PITCH * 240, (index - 1) * SEGMENT)

    def pixel(self, index, x, y):
        return struct.unpack_from("=I", self.image(index), y * PITCH + x * 4)[0]

    def settle(self, index):
        while select.select([self.control], [], [], .25)[0]:
            index = self.event("queued")
            self.complete()
        return index

    def drain_heads(self):
        while select.select([self.control], [], [], .2)[0]:
            handle = self.event("queued")
            self.complete((handle - 1) // 2)

    def check_dual(self, launch, env, driver, monitor, source, arrow_color):
        self.event("enabled")

        def queued():
            return self.event("queued"), self.event("queued")

        drain = self.drain_heads
        drain()
        if self.scenario == "lock":
            return self.check_dual_lock(launch, env, driver, queued, drain)
        if self.scenario in ("hotplug", "stacked"):
            # A client that starts fullscreen must obtain the secondary
            # output's density before allocating its first buffer.
            initial = Observer(launch([OUT / "native-scene/client", "initial-fullscreen"], env=env))
            initial.expect("initial fullscreen density 192")
            assert initial.process.wait(timeout=5) == 0
            trailing = initial.pending.decode() + initial.process.stdout.read()
            events = initial.events + trailing.splitlines()
            assert not any(line.startswith("output-enter") for line in events), events
            drain()
        client = Observer(launch([OUT / "native-scene/client", "dual", "native.fixture.seam", "SHM sample"], env=env))
        client.expect("mapped")
        modes = [line for line in client.events if line.startswith("mode ")]
        configured = self.scenario == "settings"
        primary, secondary = ("NATIVE-3", "NATIVE-1") if configured else ("NATIVE-1", "NATIVE-2")
        rate = 90000 if configured else 60000
        stacked = self.scenario == "stacked"
        first = (-48, 36) if stacked else (-160, -32) if configured else (0, 0)
        second = (first[0], first[1] - 120) if stacked else (first[0] + 320, first[1])
        assert modes == [f"mode {primary} {first[0]} 320 240 {rate}", f"mode {secondary} {second[0]} 256 192 75000"], modes
        for name, (x, y) in ((primary, first), (secondary, second)):
            for event in ("position", "geometry"):
                assert f"{event} {name} {x} {y}" in client.events, client.events
        mixed = self.scenario in ("hotplug", "stacked")
        logical = "160 120" if mixed else "256 192"
        assert f"logical {primary} 320 240" in client.events, client.events
        assert f"logical {secondary} {logical}" in client.events, client.events
        assert f"scale {secondary} {2 if mixed else 1}" in client.events, client.events
        assert f"density {192 if mixed else 120}" in client.events, client.events
        entered = {line for line in client.events if line.startswith("output-enter")}
        assert entered == {f"output-enter {primary}", f"output-enter {secondary}"}, client.events
        # A 4x3 buffer straddles the seam. Verify distinct source columns
        # in each controller's independent scanout, including row pitch.
        left, right = queued()
        primary_sample = (2, 0) if stacked else (319, 2)
        assert self.pixel(left, *primary_sample) == 0xff000101
        if stacked:
            # A single logical row at the lower edge of the upper
            # monitor is two pixels tall at 1.6x.
            assert self.pixel(right, 2, 190) == 0xff000000
            assert self.pixel(right, 7, 191) == 0xff000003
        elif mixed:
            # The two source columns on the denser monitor occupy three
            # physical pixels. Its logical y=1 starts at physical y=2.
            assert self.pixel(right, 0, 2) == 0xff000002
            assert self.pixel(right, 2, 5) == 0xff000203
            assert self.pixel(right, 3, 5) != 0xff000203
        else:
            assert self.pixel(right, 0, 2) == 0xff000102
        self.complete(1)
        assert not select.select([client.process.stdout], [], [], .1)[0], "frame before both flips"
        self.complete(0)
        drain()
        client.expect("both presented")
        client.process.stdin.write("s")
        client.process.stdin.flush()
        client.expect(f"configure {logical} fullscreen")
        client.expect(f"output-leave {primary}")
        left, right = queued()
        assert self.pixel(left, *primary_sample) != 0xff000101
        if mixed:
            # Compare every physical sample, skipping only DRM pitch padding.
            frame = self.image(right)
            for row in range(192):
                pixels = struct.unpack_from("=256I", frame, row * PITCH)
                pair = (0xff081828, 0xffd0e0f0)
                assert pixels == (pair[::-1] if row % 2 else pair) * 128, (row, pixels[:6])
        else:
            assert self.pixel(right, 255, 191) == 0xff000203
        self.complete(0)
        self.complete(1)
        drain()
        if monitor is not None:
            self.check_hotplug(client, launch, env, driver, monitor, source, arrow_color, queued, drain)
        # Request a real primary presentation. The secondary may not
        # change the taskbar at all, e.g. after fullscreen relocation.
        primary_probe = Observer(launch([driver.parent / "client", "2", "--fullscreen-output", primary], env=env))
        primary_probe.expect("global 2")
        drain()
        primary_probe.expect("ready")
        primary_probe.process.stdin.write("present\n")
        primary_probe.process.stdin.flush()
        left = self.event("queued")
        assert left in (1, 2)
        # Feedback for the faster secondary must not wait for, or take
        # its timestamp from, the primary's still outstanding flip.
        probe = Observer(launch([driver.parent / "client", "2", "--fullscreen-output", secondary], env=env))
        probe.expect("global 2")
        right = self.event("queued")
        assert right in (3, 4)
        outstanding = self.image(left)
        stamp = self.complete(1)
        report = parse_presented(probe.expect("presented initial"))
        assert report["output"] == secondary and report["refresh"] == 1_000_000_000 // 75, report
        assert (report["sec"], report["nsec"]) == stamp and report["seq"] == self.sequence, report
        probe.expect("ready")
        # Hold the primary in flight across callback-only commits and
        # painted updates on the other monitor. Neither of its buffers
        # is available until its own completion event arrives.
        for command in ("frame", "present", "frame", "present"):
            probe.process.stdin.write(command + "\n")
            probe.process.stdin.flush()
            next_buffer = self.event("queued")
            assert {right, next_buffer} == {3, 4}, (right, next_buffer)
            right = next_buffer
            stamp = self.complete(1)
            if command == "present":
                report = parse_presented(probe.expect("presented single"))
                assert report["output"] == secondary and report["seq"] == self.sequence, report
                assert (report["sec"], report["nsec"]) == stamp, report
            probe.expect("done")
            assert self.image(left) == outstanding
        stamp = self.complete(0)
        report = parse_presented(primary_probe.expect("presented single"))
        assert report["output"] == primary and (report["sec"], report["nsec"]) == stamp
        primary_probe.expect("done")
        # The secondary's repaints have no pixels to repair on the primary.
        assert not select.select([self.control], [], [], .2)[0], "redundant catch-up flip"
        # Repeat while both controllers are free. A mandatory presentation
        # of identical pixels still needs the secondary's timestamp.
        primary_buffers = [self.image(index) for index in (1, 2)]
        secondary_before = self.image(right)
        probe.process.stdin.write("unchanged\n")
        probe.process.stdin.flush()
        refreshed = self.event("queued")
        assert {right, refreshed} == {3, 4}
        assert self.image(refreshed) == secondary_before
        stamp = self.complete(1)
        report = parse_presented(probe.expect("presented unchanged"))
        assert report["output"] == secondary and (report["sec"], report["nsec"]) == stamp
        probe.expect("done")
        assert not select.select([self.control], [], [], .2)[0], "unchanged primary flipped"
        assert primary_buffers == [self.image(index) for index in (1, 2)]
        self.server.terminate()
        assert self.server.wait(timeout=6) == 0
        assert {self.event("disabled"), self.event("disabled")} == {0, 1}
        assert self.event("released") == 0

    def check_menu(self, source, root):
        """Page flips are the clock of the shell's animations."""
        def queued(wait):
            if not select.select([self.control], [], [], wait)[0]:
                return None
            return self.event("queued")

        def tap(code):
            for down in (1, 0):
                source.sendall(struct.pack("=iii", ord("k"), code, down))

        def play(rate):
            """Show every frame `1 / rate` s after it was queued."""
            shown = []
            while (index := queued(.5)) is not None:
                shown.append((time.monotonic(), hashlib.sha256(self.image(index)).digest()))
                time.sleep(1 / rate)
                self.complete()
            return shown

        source.sendall(struct.pack("=iii", ord("a"), 0, 0))
        play(60)
        counts = {}
        for rate in (30, 60, 144):
            tap(1)
            play(60)
            for code in (125, 57):
                source.sendall(struct.pack("=iii", ord("k"), code, 1))
            for code in (57, 125):
                source.sendall(struct.pack("=iii", ord("k"), code, 0))
            frames = play(rate)
            # Start's text caret blinks on; the slide is over in half a second.
            slide = [picture for at, picture in frames if at - frames[0][0] < .3]
            counts[rate] = len(dict.fromkeys(slide))
        assert counts[30] >= 5 and counts[60] > 1.5 * counts[30] and counts[144] > 1.4 * counts[60], counts
        print(f"distinct slide pictures in 300 ms by refresh rate: {counts}")

    def check_dual_lock(self, launch, env, driver, queued, drain):
        locker = Observer(launch([driver.parent / "security/fixture", "lock"], env=env))
        queued()
        self.complete(1)
        assert not select.select([locker.process.stdout], [], [], .15)[0], "lock before primary flip"
        self.complete(0)
        locker.expect("locked")
        drain()
        locker.process.stdin.write("exit\n")
        locker.process.stdin.flush()
        assert locker.process.wait(timeout=5) == 0
        left, right = queued()
        for index, w, h in ((left, 320, 240), (right, 256, 192)):
            # A disappearing client leaves fully opaque blanking
            # across every active row, excluding scanout pitch padding.
            pixels = self.image(index)
            assert all(pixels[row * PITCH:row * PITCH + w * 4] == b"\x00\x00\x00\xff" * w
                       for row in range(h)), "abandoned lock did not cover both heads"
        self.complete(0)
        self.complete(1)
        drain()
        self.server.terminate()
        assert self.server.wait(timeout=5) == 0
        assert {self.event("disabled"), self.event("disabled")} == {0, 1}
        assert self.event("released") == 0

    def check_hotplug(self, client, launch, env, driver, monitor, source, arrow_color, queued, drain):
        # Move from the logical desktop center to the center of
        # the fullscreen surface. Its local logical point must map
        # to the physical cursor pixel on the scaled head.
        source.sendall(struct.pack("=iii", ord("a"), 0, 0))
        client.expect("focus 0")
        drain()
        boxes = {name: (int(w), int(h)) for name, w, h in
                 (line.split()[1:] for line in client.events if line.startswith("logical "))}
        positions = {name: (int(x), int(y)) for name, x, y in
                     (line.split()[1:] for line in client.events if line.startswith("position "))}
        left = min(x for x, y in positions.values())
        top = min(y for x, y in positions.values())
        right = max(x + boxes[name][0] for name, (x, y) in positions.items())
        bottom = max(y + boxes[name][1] for name, (x, y) in positions.items())
        second_w, second_h = boxes["NATIVE-2"]
        second_x, second_y = positions["NATIVE-2"]
        dx = second_x + second_w // 2 - (right + left) // 2
        dy = second_y + second_h // 2 - (bottom + top) // 2
        source.sendall(struct.pack("=iii", ord("m"), dx, dy))
        client.expect(f"enter {second_w // 2} {second_h // 2}")
        _, right = queued()
        # The theme has a picture for this scale; nothing is stretched.
        assert self.pixel(right, 256 // 2, 192 // 2) == SCALED_COLOR, hex(self.pixel(right, 256 // 2, 192 // 2))
        self.complete(1)
        self.complete(0)
        drain()
        # Check absolute coordinates through the same fullscreen scene.
        # A touch on the raw pointer-only client temporarily moves the
        # pointer, then releases it back at the previous absolute point.
        def absolute(kind, x, y):
            # The physical absolute pointer still spans the layout, but a
            # touchscreen's normalized coordinates span its selected output.
            raw_x, raw_y = (x, y) if kind == "d" else (second_x - left + x, second_y - top + y)
            source.sendall(struct.pack("=iii", ord(kind), raw_x, raw_y))
            client.expect(f"motion {x} {y}")
        absolute("p", second_w // 4, second_h // 4)
        absolute("d", second_w // 3, second_h // 3)
        client.expect("button 272 1")
        source.sendall(struct.pack("=iii", ord("u"), 0, 0))
        client.expect("button 272 0")
        client.expect(f"motion {second_w // 4} {second_h // 4}")
        drain()
        source.sendall(struct.pack("=iii", ord("r"), 0, 0))
        client.expect("blur")
        drain()
        # Address the panel by the actual named output and check that
        # its margin is measured from that connector's logical origin.
        left = self.submitted[0]
        panel = launch([driver.parent / "layer-client", "5", "NATIVE-2"], env=env)
        right = self.event("queued")
        assert right in (3, 4), "panel damaged the other output"
        panel_pixel = self.pixel(right, 8, 5)
        assert panel_pixel == 0xff203040 and self.pixel(left, 8, 5) != panel_pixel, hex(panel_pixel)
        assert self.pixel(right, 7, 5) != panel_pixel and self.pixel(right, 8, 4) != panel_pixel
        self.complete(1)
        assert not select.select([self.control], [], [], .2)[0], "panel repainted an idle display"
        # A notification without a connector change must not tear down
        # scanout. Then remove the fullscreen head, all heads, and
        # reconnect both without replacing the client or display.
        monitor.sendall(b"2")
        assert not select.select([self.control], [], [], .25)[0]
        monitor.sendall(b"1")
        assert {self.event("disabled"), self.event("disabled")} == {0, 1}
        assert self.event("released") == 0
        self.event("enabled")
        client.expect("removed NATIVE-2")
        assert panel.wait(timeout=5) == 0, "panel did not receive closed on unplug"
        client.expect("configure 320 240 fullscreen")
        client.expect("output-enter NATIVE-1")
        assert "density 120" in client.events[client.events.index("density 192") + 1:], client.events
        front = self.settle(1)
        assert self.pixel(front, 319, 239) == 0xff081828
        # The persisted touchscreen points at the disconnected secondary.
        # The ordinary absolute pointer must still work, but touch cannot
        # fall through to the now-fullscreen primary window.
        source.sendall(struct.pack("=iii", ord("a"), 0, 0))
        client.expect("focus 0")
        for x in (20, 21):
            source.sendall(struct.pack("=iii", ord("p"), x, 21))
        client.expect("motion 21 21")
        start = len(client.events)
        source.sendall(struct.pack("=iii", ord("d"), 50, 50))
        source.sendall(struct.pack("=iii", ord("u"), 0, 0))
        source.sendall(struct.pack("=iii", ord("p"), 22, 21))
        client.expect("motion 22 21")
        assert not any(line.startswith(("button ", "motion 50 ")) for line in client.events[start:]), client.events[start:]
        source.sendall(struct.pack("=iii", ord("r"), 0, 0))
        client.expect("blur")
        drain()
        monitor.sendall(b"0")
        assert self.event("disabled") == self.event("released") == 0
        client.expect("removed NATIVE-1")
        assert not select.select([self.control], [], [], .2)[0]
        monitor.sendall(b"2")
        self.event("enabled")
        self.event("enabled")
        client.expect(f"mode NATIVE-1 {positions['NATIVE-1'][0]} 320 240 60000")
        client.expect(f"mode NATIVE-2 {second_x} 256 192 75000")
        drain()

    def check_capture(self, launch, env, driver, front, source, arrow_color):
        def send(peer, command):
            peer.process.stdin.write(command + "\n")
            peer.process.stdin.flush()

        front = self.settle(front)
        client = Observer(launch([driver.parent / "capture/client"], env=env))
        self.event("queued")
        self.complete()
        self.settle(front)
        client.expect("presented")
        # Device addition positions the one-pixel fixture arrow at the
        # output center, inside the 200x150 red client at the origin.
        source.sendall(struct.pack("=iii", ord("a"), 0, 0))
        front = self.event("queued")
        self.complete()
        front = self.settle(front)
        center = (320 // 2, 240 // 2)
        assert self.pixel(front, *center) == arrow_color

        def check_pixel(command, expected, size):
            send(client, command)
            self.event("queued")
            self.complete()
            self.settle(front)
            client.expect("ready " + size)
            sample = f"{center[0]} {center[1]}"
            send(client, "sample " + sample)
            channels = " ".join(map(str, struct.pack("<I", expected)))
            client.expect(f"pixel {sample} {channels}")

        for command, color, size in (("capture", 0xffff0000, "320 240 1"),
                                     ("capture cursor", arrow_color, "320 240 1"),
                                     ("window_capture", 0xffff0000, "200 150 0")):
            check_pixel(command, color, size)
            send(client, "end_window_capture")
            client.expect("ended window capture")
            self.settle(front)
        check_pixel("window_capture cursor", arrow_color, "200 150 0")

        # Another window's cursor must not leak into a window-only stream.
        cover = Observer(launch([driver.parent / "capture/client"],
                                env=dict(env, CAPTURE_APP_ID="capture.cover", CAPTURE_GREEN="1")))
        self.event("queued")
        self.complete()
        self.settle(front)
        cover.expect("presented")
        check_pixel("next_frame", 0xffff0000, "200 150 0")

        # Keep the capture's flip outstanding, engage a client lock, then
        # complete that old flip. It must neither copy nor confirm coverage.
        send(client, "next_frame")
        client.expect("requested frame")
        self.event("queued")
        locker = Observer(launch([driver.parent / "security/fixture", "lock"], env=env))
        client.expect("failed 2")
        if "stopped" not in client.events:
            client.expect("stopped")
        self.complete()
        self.event("queued")
        assert not select.select([locker.process.stdout], [], [], .15)[0]
        self.complete()
        locker.expect("locked")
        self.settle(front)

    def check_input(self, client, source, commands, front, arrow_color):
        def inject(kind, first=0, second=0):
            source.sendall(struct.pack("=iii", ord(kind), first, second))

        client.expect("mapped")
        inject("a")
        client.expect("keymap")
        client.expect("focus 0")
        # The pointer starts at output center. Pick the raw 4x3 SHM
        # surface at (40,40), one pixel in from its upper left.
        _, width, height = next(line.split() for line in client.events if line.startswith("mode "))
        inject("m", 41 - int(width) // 2, 41 - int(height) // 2)
        client.expect("enter 1 1")
        front = self.settle(front)
        assert self.pixel(front, 41, 41) & 0xffffff == arrow_color & 0xffffff, hex(self.pixel(front, 41, 41))
        # The text shape comes from the theme, by its old X11 name. An old
        # serial changes nothing, and leaving the window takes it away.
        def click(code):
            inject("b", code, 1)
            client.expect(f"button {code} 1")
            inject("b", code, 0)
            client.expect(f"button {code} 0")
        for code in (0x118, 0x119):
            click(code)
            front = self.settle(front)
            assert self.pixel(front, 41, 41) == TEXT_COLOR, (code, hex(self.pixel(front, 41, 41)))
        inject("m", 100, 100)
        client.expect("leave")
        front = self.settle(front)
        assert self.pixel(front, 141, 141) == arrow_color, hex(self.pixel(front, 141, 141))
        inject("m", -100, -100)
        client.expect("enter 1 1")
        front = self.settle(front)
        assert self.pixel(front, 41, 41) == arrow_color
        # Move within the known solid-red SHM rectangle. Cycle through
        # both scanout slots without repainting the client's content.
        x = 41
        for step in (1, 1, -1, -1):
            inject("m", step, 0)
            x += step
            client.expect(f"motion {x - 40} 1")
            previous = front
            front = self.event("queued")
            assert front != previous
            for sample in range(40, 44):
                expected = arrow_color if sample == x else 0xffff0000
                assert self.pixel(front, sample, 41) == expected, (x, sample)
            self.complete()
        inject("b", 0x110, 1)
        client.expect("button 272 1")
        inject("b", 0x110, 0)
        client.expect("button 272 0")
        inject("k", 42, 1)
        client.expect("mods 1")
        inject("k", 30, 1)
        client.expect("key 30 1")
        inject("k", 30, 0)
        client.expect("key 30 0")
        inject("k", 42, 0)
        client.expect("mods 0")
        # The v5 peer gets one whole detent from two half steps.
        inject("w", 5, 60)
        client.expect("axis 0 5")
        assert "discrete 0 1" not in client.events
        inject("w", 5, 60)
        client.expect("discrete 0 1")
        client.expect("axis 0 5")
        # Ctrl+Alt+F3 asks for the third console, and only the seat hears of it.
        for code in (29, 56):
            inject("k", code, 1)
            client.expect(f"key {code} 1")
        inject("k", 61, 1)
        assert commands.recv(32) == b"vt 3"
        # The switch does not come, and F4 goes down before F3 is up. Each is
        # asked for once, and neither is heard of, in whatever order they end.
        inject("k", 62, 1)
        assert commands.recv(32) == b"vt 4"
        for code in (61, 62, 56, 29):
            inject("k", code, 0)
        client.expect("key 29 0")
        assert not any(event.startswith(("key 61", "key 62")) for event in client.events), client.events
        assert not select.select([commands], [], [], .1)[0]
        # Without them it is an ordinary key.
        for pressed in (1, 0):
            inject("k", 61, pressed)
            client.expect(f"key 61 {pressed}")
        inject("k", 42, 1)
        client.expect("mods 1")
        self.settle(front)
        # Another session has the card already, and Clint finds out by a frame
        # that is refused, before it is told.
        commands.sendall(b"r")
        inject("m", 3, 3)
        assert self.event("denied") == 0
        inject("m", 3, 3)
        assert not select.select([self.control], [], [], .15)[0], "tried again"
        commands.sendall(b"d")
        assert self.event("disabled") == self.event("released") == 0
        assert commands.recv(32) == b"paused"
        client.expect("blur")
        commands.sendall(b"e")
        front = self.event("enabled")
        self.settle(front)
        inject("a")
        client.expect("focus 0")
        client.expect("mods 0")
        inject("r")
        client.expect("blur")
        inject("a")
        client.expect("focus 0")
        self.settle(front)

    def check_scanout(self, front, launch, env, commands, driver):
        # Finish the worker's initial wallpaper before holding a flip.
        front = self.settle(front)
        visible = self.image(front)
        first = Observer(launch([OUT / "native-scene/client", "base", "native.fixture.base", "SHM sample"], env=env))
        first.expect("mapped")
        queued = self.event("queued")
        assert front != queued and self.pixel(queued, 2, 1) == 0xff000203, (front, queued, hex(self.pixel(queued, 2, 1)))
        pending = self.image(queued)
        first.process.stdin.write("f")
        first.process.stdin.flush()
        overlay = Observer(launch([OUT / "native-scene/client", "overlay", "native.fixture.overlay", "SHM sample"], env=env))
        overlay.expect("mapped")
        overlay.process.stdin.write("f")
        overlay.process.stdin.flush()
        # Both buffers are busy. The clients still roundtrip and release,
        # but a frame callback cannot overtake the held presentation.
        assert not select.select([self.control, first.process.stdout], [], [], .15)[0]
        # Queue a separate update away from the translucent overlap.
        # It must not replace the earlier damage while scanout is busy.
        inset = Observer(launch([OUT / "native-scene/client", "inset"], env=env))
        inset.expect("mapped")
        assert not select.select([self.control, first.process.stdout], [], [], .1)[0]
        assert visible == self.image(front) and pending == self.image(queued)
        if commands is not None:
            commands.sendall(b"d")
            assert self.event("disabled") == self.event("released") == 0
            assert commands.recv(32) == b"paused"
            assert not select.select([self.control, first.process.stdout], [], [], .15)[0]
            commands.sendall(b"e")
            resumed = self.event("enabled")
            assert self.pixel(resumed, 4, 3) == 0xff800000
            front = self.event("queued")
            assert front != resumed
            pending = self.image(resumed)
            queued = resumed
        else:
            self.complete()
            assert self.event("queued") == front
            # The queued overlay must not delay the earlier callback.
            first.expect("paced")
        assert not select.select([overlay.process.stdout], [], [], .1)[0]
        assert self.pixel(front, 4, 3) == 0xff800000 and self.image(queued) == pending
        assert self.pixel(front, 40, 40) == self.pixel(front, 45, 40) == 0xffff0000
        self.complete()
        if commands is not None:
            first.expect("paced")
        overlay.expect("paced")
        first.process.stdin.write("t")
        first.process.stdin.flush()
        for _ in range(6):
            front = self.event("queued")
            assert self.pixel(front, 4, 3) == 0xff800000
            assert self.pixel(front, 40, 40) == self.pixel(front, 45, 40) == 0xffff0000
            self.complete()
        first.expect("paced")
        assert not select.select([self.control], [], [], .15)[0], "idle output kept flipping"
        probe = Observer(launch([driver.parent / "client", "2"], env=env))
        probe.expect("global 2")
        self.event("queued")
        assert not select.select([probe.process.stdout], [], [], .1)[0], "early presentation"
        stamp = self.complete()
        report = parse_presented(probe.expect("presented initial"))
        assert (report["sec"], report["nsec"]) == stamp and report["seq"] == self.sequence, report
        assert report["refresh"] == 1_000_000_000 // 60 and report["flags"] == 1, report
        probe.expect("ready")
        probe.process.stdin.close()
        assert probe.process.wait(timeout=5) == 0
        self.event("queued")  # Exercise teardown with an outstanding flip.


def check_editor(display, source, launch, env, editor, root):
    # A real app receives the simulated libinput device through the managed
    # seat. Use protocol focus as the readiness signal and the saved file
    # as the assertion, independent of any compositor inspection endpoint.
    path = root / "test.txt"
    path.write_bytes(b"")
    trace = root / "editor.log"

    def deliver(code, pressed):
        source.sendall(struct.pack("=iii", ord("k"), code, int(pressed)))

    def wait_until(condition, description):
        deadline = time.monotonic() + 6
        while not condition():
            assert time.monotonic() < deadline, (description, process.poll(), trace.read_text()[-700:])
            if select.select([display.control], [], [], .05)[0]:
                display.event("queued")
                display.complete()

    with trace.open("w") as log:
        process = launch([editor, path], env=dict(env, WAYLAND_DEBUG="client"), stderr=log)
        wait_until(lambda: any("wl_keyboard" in line and ".enter(" in line
                               for line in trace.read_text().splitlines()), "Editor keyboard focus")
        def title(modified):
            marker = "* " if modified else ""
            titles = [line for line in trace.read_text().splitlines() if ".set_title(" in line]
            return titles and f'.set_title("{marker}{path.name}' in titles[-1]

        wait_until(lambda: title(False), "Editor loaded the document")
        shift, letter, control, save, close = 42, 48, 29, 31, 17
        for modifier, code in ((shift, letter), (control, save), (control, close)):
            deliver(modifier, True)
            deliver(code, True)
            deliver(code, False)
            deliver(modifier, False)
            if code == letter:
                wait_until(lambda: title(True), "Editor marked the document modified")
            if code == save:
                # The worker writes the file before the UI consumes the
                # completion. Until then Editor intentionally ignores Ctrl+W.
                wait_until(lambda: path.read_bytes() == b"B" and title(False), "Editor finished saving shifted text")
        wait_until(lambda: process.poll() is not None, "Editor exit")
        assert process.returncode == 0
        print("Native KMS Editor passed: managed keyboard, Shift+B, Ctrl+S and Ctrl+W")


def run(binary, directory, scenario, driver, editor):
    with ExitStack() as stack:
        root = directory / scenario
        refused = scenario.startswith("refused-")
        app = refused or scenario.startswith("settings-")
        root.mkdir(mode=0o700)
        (root / "Desktop").mkdir()
        control, device = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        stack.enter_context(control)
        stack.enter_context(device)
        control.settimeout(6)
        storage = stack.enter_context(tempfile.TemporaryFile(dir=root))
        storage.truncate(4 * (settings_app.SEGMENT if app else SEGMENT))
        child = "native-kms"
        env = dict(PATH=os.environ["PATH"], HOME=str(root), XDG_RUNTIME_DIR=str(root),
                   XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
                   XDG_STATE_HOME=str(root / "state"), XDG_CACHE_HOME=str(root / "cache"),
                   DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-bus", REDIWM_DESKTOP_BUILTINS="0",
                   TMPDIR=str(root), WAYLAND_DISPLAY=child)

        disable_clock(root, env)
        with Path(env["REDIWM_CONFIG"]).open("a") as settings:
            # These compare plain colors, also while no window has the focus.
            if scenario.startswith("rotation-"):
                settings.write("inactive_dim = false\n")
            scanout(settings, scenario)
        # All geometry-oriented fixtures use flat motion for exact pixel
        # placement. Exercise the configurable curve in its own lane.
        if scenario != "input":
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                if scenario == "acceleration":
                    settings.write('[input]\naccel_profile = "bezier"\n'
                                   'accel_p1 = [0.33333333, 0.33333333]\n'
                                   'accel_p2 = [0.66666667, 0.66666667]\naccel_max_speed = 8.0\n')
                else:
                    settings.write('[input]\naccel_profile = "flat"\n')
        rotation = scenario.startswith("rotation-")
        if rotation:
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                settings.write('[[outputs]]\nname = "NATIVE-1"\ntransform = "' + scenario.removeprefix("rotation-") + '"\n')
        if scenario == "input":
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                key = fixture_device_key(b"pointer-v1:", b"Fixture touchpad", b"fixture-touchpad-1")
                settings.write('[input]\naccel_profile = "flat"\npointer_speed_touchpad = 0.35\nleft_handed = false\n'
                               'natural_scroll = true\ntap_to_click = true\ntap_drag = true\n'
                               'disable_while_typing_touchpad = true\n'
                               f'[[input_device]]\nid = "{key}"\npointer_speed = -0.45\n'
                               'left_handed = true\nnatural_scroll = false\ntap_to_click = false\n'
                               'tap_drag = false\ndisable_while_typing = false\n'
                               '[[sandbox_allow]]\napp_id = "org.example.Clipboard"\n'
                               'engine = "org.rediwm.test"\nallow = ["clipboard"]\n')
        if scenario == "settings":
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                settings.write('[[outputs]]\nname = "NATIVE-2"\nenabled = false\n'
                               '[[outputs]]\nname = "NATIVE-3"\nprimary = true\nx = -160\ny = -32\n'
                               'width = 320\nheight = 240\nrefresh_mhz = 90000\n'
                               '[[outputs]]\nname = "NATIVE-1"\nwidth = 123\nheight = 456\n')
        if scenario == "stacked":
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                settings.write('[[outputs]]\nname = "NATIVE-1"\nx = -48\ny = 36\n'
                               '[[outputs]]\nname = "NATIVE-2"\nx = -48\ny = -84\nscale = 1.6\n')
        if scenario == "hotplug":
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                settings.write('[[outputs]]\nname = "NATIVE-2"\nscale = 1.6\n')

        if scenario.startswith("settings-"):
            settings_app.prepare(directory, env)
            binary = settings_app.stage(root, binary)
        if refused:
            settings_app.prepare_refused(directory, env, scenario)

        if scenario in ("hotplug", "stacked"):
            key = fixture_device_key(b"touch-v1:", b"Fixture touchscreen", b"fixture-touchscreen-1")
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                settings.write(f'[[input_device]]\nid = "{key}"\noutput = "NATIVE-2"\n')

        def launch(command, **options):
            process = stack.enter_context(subprocess.Popen(command, stdin=subprocess.PIPE,
                                                          stdout=subprocess.PIPE, text=True, **options))
            stack.callback(lambda: process.kill() if process.poll() is None else None)
            return process

        commands = monitor = source = arrow_color = None
        descriptors = [device.fileno(), storage.fileno()]
        backend = ["--drm-fd", str(device.fileno())]
        driver_env = dict(env, LD_PRELOAD=str(driver), REDIWM_TEST_KMS_CASE=scenario,
                          REDIWM_TEST_SCANOUT_FD=str(storage.fileno()), REDIWM_TEST_NO_AUDIO="1")
        if scenario == "settings-app":
            settings_app.laptop(root, driver, driver_env)
        # Only these two lanes exercise the native login-manager and sleep
        # inhibitor protocol. Keep their real private mock service active.
        if scenario not in ("sleep", "login", "poweroff", "unproven", "startup", "keylight", "awake", "deaf"):
            driver_env["REDIWM_TEST_NO_LOGIN_MANAGER"] = "1"
        if scenario == "settings-app":
            for name, file in settings_app.REFUSALS.items():
                driver_env[name] = str(root / file)
        if rotation or scenario in ("input", "acceleration", "hotplug", "stacked", "capture", "plane"):
            from theme_packs import cursor_bytes
            icons = root / "icons"
            theme = icons / "default/cursors"
            theme.mkdir(parents=True)
            arrow_color = 0xffdd7755
            (theme / "default").write_bytes(cursor_bytes([(size, 1, 1, 0, 0, struct.pack("<I", color)) for size, color in
                                                          ((32, arrow_color), (51, SCALED_COLOR))]))  # 32 at 1.6
            (theme / "xterm").write_bytes(cursor_bytes([(32, 1, 1, 0, 0, struct.pack("<I", TEXT_COLOR))]))
            (theme / "pointer").write_bytes(cursor_bytes([(32, 1, 1, 0, 0, struct.pack("<I", 0xff00ffff))]))
            driver_env["XCURSOR_PATH"] = str(icons)
        if rotation or scenario in ("seat", "seat-active", "seat-unowned", "input", "acceleration", "hotplug", "stacked", "capture", "menu", "sleep", "login", "poweroff", "unproven", "startup", "keylight", "awake", "deaf", "plane", "settings-app") or app:
            monitor, notifications = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            stack.enter_context(monitor)
            stack.enter_context(notifications)
            descriptors.append(notifications.fileno())
            driver_env["REDIWM_TEST_MONITOR_FD"] = str(notifications.fileno())
            source, events = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            stack.enter_context(source)
            stack.enter_context(events)
            descriptors.append(events.fileno())
            driver_env["REDIWM_TEST_INPUT_FD"] = str(events.fileno())
            commands, broker = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            stack.enter_context(commands)
            stack.enter_context(broker)
            commands.settimeout(6)
            descriptors.append(broker.fileno())
            # An unrecognized backend also prevents fallback to a live
            # seat if the noninstalled interposer cannot be loaded.
            driver_env.update(LIBSEAT_BACKEND="fixture", REDIWM_TEST_SEAT_FD=str(broker.fileno()),
                              REDIWM_TEST_DRM_FD=str(device.fileno()))
            backend = ["--seat-card", "/dev/dri/fixture-only"]
        if scenario in ("sleep", "login", "poweroff", "unproven", "startup", "keylight", "awake", "deaf"):
            import sleep
            lines, reports = sleep.prepare(root, launch, env, driver_env, stack, descriptors, scenario)
        if scenario.startswith("hdr"):
            with Path(env["REDIWM_CONFIG"]).open("a") as settings:
                settings.write('[[outputs]]\nname = "NATIVE-1"\nhdr = "on"\nsdr_white = 240\n')
        if scenario in ("gpu", "bypass", "plane") or scenario.startswith("hdr"):
            node = str(args.gpu.resolve(strict=True))
            assert node.startswith("/dev/dri/renderD")
            driver_env.update(REDIWM_TEST_GPU_NODE=node, REDIWM_RENDER_DRM_DEVICE=node)
        supervised = scenario in ("sleep", "login", "poweroff", "unproven", "startup", "keylight", "awake", "deaf")
        # The X server is a choice of the command line, not of the config alone.
        x11 = ["--xwayland"] if scenario == "settings-app" and os.environ.get("REDIWM_TEST_CLINT_XWAYLAND") else []
        command = [binary] if supervised else [binary, *x11, *backend, child]
        options = {}
        if scenario == "startup":
            driver_env.update(REDIWM_STARTUP_TIMING="1", REDIWM_LOGIN_STARTED_NS=str(time.monotonic_ns() - 500_000_000))
            told, pipe = os.pipe()
            stack.callback(os.close, told)
            stack.callback(os.close, pipe)
            descriptors.append(pipe)
            driver_env["REDIWM_DM_READY_FD"] = str(pipe)
            options["stderr"] = stack.enter_context((root / "session.log").open("w"))
        server = launch(command, env=driver_env, pass_fds=descriptors, **options)
        device.close()

        display = Scanout(control, storage, server, scenario)
        if scenario in ("active", "seat-unowned", "allocation", "modeset", "refused-all"):
            assert server.wait(timeout=6) == 1 and not server.stdout.read()
            if scenario == "refused-all":
                while (action := control.recv(128).decode().split()[0]) != "released":
                    assert action in ("refused", "disabled"), action
                return
            if scenario not in ("active", "seat-unowned"):
                assert display.event("released") == 0
            assert not (root / child).exists()
            return

        if scenario == "startup":
            sleep.check_startup(display, commands, reports, root / "session.log", told)
            return
        if supervised:
            from supervised import acknowledge
            child = acknowledge(server, reports)
        else:
            if scenario == "settings-app":
                # Xwayland takes a while, and the displays go on meanwhile.
                displays = settings_app.Displays(control)
                displays.start()
            Observer(server).expect("ready native-kms")
        if scenario == "settings-seat":
            settings_app.check_seat(env, server, control, source, commands, monitor)
            assert not (root / child).exists()
            return
        if scenario == "settings-app":
            settings_app.check(root, env, binary, server, displays, storage, source, commands, launch, driver.parent / "security/fixture", monitor)
            assert not (root / child).exists()
            return
        if refused:
            settings_app.check_refused(env, binary, server, control, source, commands, monitor, launch, scenario)
            assert not (root / child).exists()
            return
        front = display.event("enabled")
        if scenario == "deaf":
            sleep.check_deaf(display, launch, env, driver_env["DBUS_SESSION_BUS_ADDRESS"])
            return
        if scenario == "awake":
            sleep.check_awake(display, launch, env, child, driver_env["DBUS_SESSION_BUS_ADDRESS"])
            return
        if supervised:
            sleep.check(display, scenario, lines, reports, source, root, commands, Path(env["REDIWM_CONFIG"]))
            assert not (root / child).exists()
            return
        if scenario in ("dual", "settings", "hotplug", "stacked", "lock"):
            display.check_dual(launch, env, driver, monitor, source, arrow_color)
            assert not (root / child).exists()
            return
        if scenario == "menu":
            display.check_menu(source, root)
            server.terminate()
            assert server.wait(timeout=6) == 0
            return
        if rotation:
            orientation.check(display, launch, env, OUT / "native-scene/client", source, front, arrow_color)
        elif scenario == "input":
            client = Observer(launch([OUT / "native-scene/client", "inset"], env=env))
            display.check_input(client, source, commands, front, arrow_color)
            client.process.terminate()
            client.process.wait(timeout=5)
            pointer = Observer(launch([driver.parent / "pointer/constraints-client"], env=env))
            pointer.expect("ready")
            _, width, height = pointer.expect("configure").split()
            pointer.expect("enter main")
            exercise_constraints(pointer, int(width) // 10, int(height) // 10,
                                 lambda dx, dy: source.sendall(struct.pack("=iii", ord("m"), dx, dy)))
            pointer.process.stdin.close()
            assert pointer.process.wait(timeout=5) == 0
            if editor:
                check_editor(display, source, launch, env, editor, root)
            # CVB operates without focus or serials. Exercise actual protocol
            # peers in this private KMS session, including scoped sandbox clients.
            def broker(name, app):
                path = root / name
                peer = Observer(launch([driver.parent / "security/fixture", "security-context",
                                        str(path), "org.rediwm.test", app], env=env))
                peer.expect("listening")
                return path, peer.process
            denied, denied_broker = broker("clipboard-denied.sock", "org.example.Denied")
            allowed, allowed_broker = broker("clipboard-allowed.sock", "org.example.Clipboard")
            control = Observer(launch([driver.parent / "security/data-control", "basic",
                                       str(denied), str(allowed)], env=env))
            control.expect("data-control-PASS:")
            assert control.process.wait(timeout=5) == 0
            for peer in (denied_broker, allowed_broker):
                peer.stdin.write("exit\n")
                peer.stdin.flush()
                assert peer.wait(timeout=5) == 0
            display.settle(front)
            server.terminate()
            assert server.wait(timeout=6) == 0
        elif scenario == "acceleration":
            # The simulated linear Bezier profile reaches unit gain at
            # magnitude eight. Two counts yield half a logical pixel.
            source.sendall(struct.pack("=iii", ord("a"), 0, 0))
            front = display.event("queued")
            display.complete()
            front = display.settle(front)
            pointer = Observer(launch([driver.parent / "pointer/constraints-client"], env=env))
            pointer.expect("ready")
            pointer.expect("configure")
            pointer.expect("enter main")

            def command(value):
                start = len(pointer.events)
                pointer.process.stdin.write(value + "\n")
                pointer.process.stdin.flush()
                pointer.expect("ack " + value)
                return pointer.events[start:]

            command("relative")
            command("warp main 40 40")
            source.sendall(struct.pack("=iii", ord("m"), 2, 0))
            pointer.expect("relative 0.500 0.000 2.000 0.000")
            pointer.expect("motion 40.500 40.000")
            source.sendall(struct.pack("=iii", ord("m"), 8, 0))
            pointer.expect("relative 8.000 0.000 8.000 0.000")
            pointer.expect("motion 48.500 40.000")
            # Absolute coordinates must not be multiplied by a curve.
            source.sendall(struct.pack("=iii", ord("p"), 90, 70))
            front = display.settle(front)
            assert display.pixel(front, 90, 70) == arrow_color
            # Locked relative input retains the original unaccelerated
            # count and adjusted delta without moving the cursor.
            events = command("lock persistent")
            if "locked" not in events:
                pointer.expect("locked")
            start = len(pointer.events)
            source.sendall(struct.pack("=iii", ord("m"), 2, 0))
            pointer.expect("relative 0.500 0.000 2.000 0.000")
            command("sync")
            assert not any(line.startswith("motion ") for line in pointer.events[start:])
            command("unlock")
            pointer.process.stdin.close()
            assert pointer.process.wait(timeout=5) == 0
            display.settle(front)
            server.terminate()
            assert server.wait(timeout=6) == 0
        elif scenario == "plane":
            display.settle(front)
            # The fake seat starts at the center of its single 320x240 mode.
            # Cursor plane motion must not require a primary-plane flip.
            for command, dx in (("a", 0), ("m", 4)):
                source.sendall(struct.pack("=iii", ord(command), dx, 0))
                assert display.event("cursor") == 120 * 320 + 160 + dx
                assert not select.select([control], [], [], .1)[0], "cursor motion queued a page flip"
            server.terminate()
            assert server.wait(timeout=6) == 0
        elif scenario == "bypass":
            import hdr_scanout
            hdr_scanout.fullscreen(display, launch, env, driver, front)
            server.terminate()
            assert server.wait(timeout=6) == 0
        elif scenario.startswith("hdr"):
            import hdr_scanout
            hdr_scanout.check(display, launch, env, driver, front, scenario == "hdr")
            server.terminate()
            assert server.wait(timeout=6) == 0
        elif scenario == "capture":
            display.check_capture(launch, env, driver, front, source, arrow_color)
            server.terminate()
            assert server.wait(timeout=6) == 0
        elif scenario == "flip":
            # The worker wakes the real desktop even if its initial
            # wallpaper already reached scanout before this process ran.
            (root / "Desktop" / "change.txt").write_text("redraw")
            assert server.wait(timeout=6) == 1
        else:
            display.check_scanout(front, launch, env, commands, driver)
            server.terminate()
            assert server.wait(timeout=6) == 0
        assert display.event("disabled") == display.event("released") == 0
        assert not (root / child).exists()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--editor", type=Path)
    parser.add_argument("--power", action="store_true")
    parser.add_argument("--takeover-only", action="store_true", help="Run managed active scanout and ownership refusal cases")
    parser.add_argument("--mixed-scale-only", action="store_true", help="Run the two simulated mixed-scale layouts")
    parser.add_argument("--input-only", action="store_true", help="Run the simulated input preference and input delivery lane")
    parser.add_argument("--settings-only", action="store_true", help="Drive rediwm-settings, installed beside each binary, against simulated displays and pointers")
    parser.add_argument("--refused-login-only", action="store_true", help="Run the saved-mode refusal and VT recovery case only")
    parser.add_argument("--rotations-only", action="store_true", help="Run all simulated output orientation and touch mapping cases")
    parser.add_argument("--gpu", type=Path, help="Allocate scanout on a render node in the simulated KMS fixture")
    parser.add_argument("binaries", nargs="+", type=Path)
    args = parser.parse_args()
    if sum(bool(flag) for flag in (args.mixed_scale_only, args.input_only, args.gpu, args.power, args.takeover_only, args.settings_only, args.refused_login_only)) > 1:
        parser.error("Select one qualification mode")
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        if not args.input_only:
            build_client(tmp, scanout=bool(args.gpu))
            from layer_lifecycle import build_layer_client
            build_layer_client(tmp)
        from pointer_constraints import compile_client
        pointer_dir = tmp / "pointer"
        pointer_dir.mkdir()
        compile_client(pointer_dir)
        from security import compile_data_control
        from wlr_protocols import compile_fixture
        security_dir = tmp / "security"
        security_dir.mkdir()
        compile_fixture(security_dir)
        compile_data_control(security_dir)
        if not args.input_only:
            from capture_fixture import build_client as build_capture
            capture_dir = tmp / "capture"
            capture_dir.mkdir()
            build_capture(capture_dir, shm_only=True)
        driver = tmp / "kms_fixture.so"
        flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "libdrm", "libinput", "libseat"], text=True))
        if subprocess.run(["pkg-config", "--atleast-version=1.33.0", "libinput"]).returncode == 0:
            flags.append("-DREDIWM_LIBINPUT_133")
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", *flags,
                        HERE / "kms_fixture.c", HERE / "input_fixture.c", HERE / ("hdr_fixture.c" if args.gpu else "gamma_fixture.c"),
                        "-o", driver, "-ldl", "-lgbm"], check=True)
        for name in args.binaries:
            binary = Path(name).resolve(strict=True)
            suite = tmp / binary.parent.parent.name
            suite.mkdir()
            if args.gpu:
                for scenario in ("plane", "gpu", "hdr", "hdr-refused", "hdr-rollback", "bypass"):
                    run(binary, suite, scenario, driver, None)
                print(f"{binary}: GPU-backed delayed page flips and pixel checks passed")
                continue
            if args.takeover_only:
                for scenario in ("active", "seat-unowned", "seat-active"):
                    run(binary, suite, scenario, driver, None)
                print(f"{binary}: inherited active scanout refused; managed seat without master refused; active managed takeover and pause/resume passed")
                continue
            if args.power:
                for scenario in ("sleep", "login", "poweroff", "unproven", "startup", "keylight", "awake", "deaf"):
                    run(binary, suite, scenario, driver, None)
                continue
            if args.refused_login_only:
                run(binary, suite, "refused-login", driver, None)
                print(f"{binary}: saved-mode refusal and VT recovery passed")
                continue
            if args.settings_only:
                run(binary, suite, "settings-app", driver, None)
                run(binary, suite, "settings-seat", driver, None)
                for scenario in ("refused-login", "refused-display", "refused-disabled", "refused-last", "refused-all"):
                    run(binary, suite, scenario, driver, None)
                print(f"{binary}: a refused display mode ended neither the login nor the session")
                print(f"{binary}: rediwm-settings drove displays, pointers, workspaces and live configuration")
                continue
            if args.input_only:
                for scenario in ("input", "acceleration"):
                    run(binary, suite, scenario, driver, args.editor)
                print(f"{binary}: simulated input preferences, acceleration and input delivery passed")
                continue
            if args.mixed_scale_only:
                for scenario in ("hotplug", "stacked"):
                    run(binary, suite, scenario, driver, args.editor)
                print(f"{binary}: simulated mixed-scale layouts and fullscreen density passed")
                continue
            for transform in orientation.REFERENCE:
                run(binary, suite, "rotation-" + transform, driver, None)
            print(f"{binary}: all output rotations, reflections, cursor pixels and input passed")
            if args.rotations_only:
                continue
            for scenario in ("active", "seat-unowned", "allocation", "modeset", "scanout", "flip", "seat", "seat-active", "input", "acceleration", "dual", "settings", "hotplug", "stacked", "lock", "capture", "menu"):
                run(binary, suite, scenario, driver, args.editor)
            print(f"{binary}: simulated modeset, delayed flips, busy buffers, pause, resume, input, display settings, mixed density, hotplug and unwind passed")
