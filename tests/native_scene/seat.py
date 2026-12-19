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

    def serial(self, prefix):
        value = int(self.expect(prefix).split()[-1])
        assert value > 0
        return value


def exercise(ipc, identity, bottom, top):
    # Both SHM surfaces attach at (40,40). Only the top subtracts its
    # first pixel. Check picking through the hole and implicit grab bounds.
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    x, y = box["x"] + 40, box["y"] + 40
    # The bottom client owns a one-pixel subsurface beyond its right edge.
    ipc.move_cursor(x + 5, y)
    bottom.expect("child-enter 0 0")
    ipc.click()
    bottom.expect("button 272 1")
    bottom.expect("button 272 0")
    assert not any(line.startswith("key ") for line in bottom.events)
    after_click = len(bottom.events)
    ipc.move_cursor(x, y)
    bottom.expect("enter 0 0")
    ipc.move_cursor(x + 1, y + 1)
    bottom.expect("leave")
    top.expect("enter 1 1")
    ipc.move_cursor(x + 2, y + 1)
    top.expect("motion 2 1")
    ipc.scroll(0, 7)
    top.expect("axis 0 7")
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
    print("Nested seat passed: regions, drag, scroll, serials, keymap, modifiers and focus recovery")
