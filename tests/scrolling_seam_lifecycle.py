#!/usr/bin/env python3
"""What can happen to two tiles while the handle between them is held.

A window closes, is minimized or maximized, answers with another size, or its
display goes away. Runs against Classic, or Clint with REDIWM_TEST_BACKEND=clint.
"""
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(1, str(Path(__file__).resolve().parent / "native_scene"))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCError
from scrolling_seam_curves import CLINT, CLIENT, base_config, shown

MOTION_OFF = "[animations]\nenabled = false\n"


class Pair:
    """Two tiles beside one another, and the pointer that holds their handle."""

    def __init__(self, s, output=None, slack=3, **env):
        self.s, self.ipc = s, s.ipc
        self.output = output or s.ipc.get_outputs()[0]
        Pair.made = getattr(Pair, "made", 0) + 1
        self.names = [f"pair-{Pair.made}-{side}" for side in "ab"]
        self.ids = []
        for name in self.names:
            self.move(self.output["x"] + 100, self.output["y"] + 200)
            self.ids.append(s.launch(name, stdin=subprocess.PIPE, REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_FILL=CLIENT,
                                     REDIWM_TEST_COMMANDS="1", **env))
            s.settle_all()
        wait_for(lambda: 3 <= self.gap() <= slack, f"two tiles with a gutter: {self.frames()}")

    def move(self, x, y):
        self.ipc.move_cursor(x - self.output["x"], y - self.output["y"], output=self.output["name"])

    def tell(self, which, command):
        stream = self.s.clients[self.names[which]].stdin
        stream.write(command.encode() + b"\n")
        stream.flush()

    def frames(self):
        return [self.s.frame(window) for window in self.ids]

    def gap(self):
        (ax, _, aw, _), (bx, *_) = self.frames()
        return bx - ax - aw

    def cursor(self):
        return self.ipc.get_input_state()["cursor_name"]

    def hold(self, by):
        _, (x, y, _, height) = self.frames()
        self.at = x - 2, y + height // 2
        self.move(*self.at)
        assert self.cursor() == "grab", (self.frames(), self.cursor())
        self.ipc.pointer_button(272, True)
        self.pull(by)
        assert self.cursor() == "grabbing", self.cursor()

    def pull(self, by):
        self.move(self.at[0] + by, self.at[1])

    def drop(self):
        try:
            self.ipc.pointer_button(272, False)
        except IPCError as error:
            # What ended the drag has ended the simulated press as well.
            assert str(error) in ("Unavailable", "ButtonNotHeld"), error
        self.s.settle_all()
        shown(self.ipc)

    def close(self):
        for name in self.names:
            if name in self.s.clients:
                self.s.close(name)
        wait_for(lambda: not {w["id"] for w in self.ipc.get_windows()} & set(self.ids), "both closed")


def fits(ipc, window):
    """The client's pixels fill its frame, and the frame is where its tile is."""
    state = ipc.get_window_debug(window)
    client, frame, rim = state["client_box"], state["chrome_box"], state["frame_border"]
    return (round(client["x"] - frame["x"]), round(client["width"])) == (rim, round(frame["width"] - 2 * rim))


def free(s):
    state = s.ipc.get_input_state()
    assert state["cursor_name"] != "grabbing" and not state["held_buttons"] and state["cursor_mode"] == "passthrough", state


def works(pair):
    """An ordinary drag, with one undo for all of it, and the focus kept."""
    s, ipc = pair.s, pair.ipc
    focused = ipc.get_input_state()["keyboard_focused_window_id"]
    (ax, ay, aw, ah), (bx, by, bw, bh) = before = pair.frames()
    pair.hold(20)
    pair.pull(-50)
    pair.pull(40)
    wanted = [(ax, ay, aw + 40, ah), (bx + 40, by, bw - 40, bh)]
    wait_for(lambda: pair.frames() == wanted, f"both follow: {wanted} {pair.frames()}")
    assert ipc.get_input_state()["keyboard_focused_window_id"] == focused
    pair.drop()
    assert pair.frames() == wanted, (wanted, pair.frames())
    wait_for(lambda: all(fits(ipc, window) for window in pair.ids), "the clients take the sizes")
    ipc.action("undo", {})
    wait_for(lambda: pair.frames() == before, f"undo: {before} {pair.frames()}")
    s.settle_all()


def leaves(s, how, which):
    """One of the two stops being a tile in the middle of the drag."""
    pair = Pair(s)
    ipc = s.ipc
    total = sum(frame[2] for frame in pair.frames())
    pair.hold(70)
    wait_for(lambda: pair.frames()[0][2] != pair.frames()[1][2], "it moved")
    gone, stays = pair.ids[which], pair.ids[1 - which]
    if how == "close":
        s.close(pair.names[which])
        wait_for(lambda: all(w["id"] != gone for w in ipc.get_windows()), "it closed")
    else:
        # The client asks: shortcuts and IPC wait for the pointer on Clint.
        pair.tell(which, how)
        wait_for(lambda: s.window(gone)[f"is_{how}d"], f"it is {how}d")
    # The pointer goes on, and must move nothing any more.
    pair.pull(120)
    shown(ipc)
    held = s.frame(stays)
    pair.pull(-90)
    shown(ipc)
    assert s.frame(stays)[2] == held[2], (how, which, "a lone tile followed the pointer", held, s.frame(stays))
    pair.drop()
    free(s)
    wait_for(lambda: fits(ipc, stays), f"{how} {which}: {ipc.get_window_debug(stays)}")
    assert 200 < s.frame(stays)[2] < total, (how, s.frame(stays))
    if how == "close":
        return pair.close()
    if how == "maximize":
        frame, output = s.frame(gone), pair.output
        assert frame[2] >= output["logical_width"] - 2 and fits(ipc, gone), (frame, output)
    ipc.action("restore_window", {"id": gone})
    wait_for(lambda: not s.window(gone)[f"is_{how}d"], "it is back")
    s.settle_all()
    wait_for(lambda: pair.gap() == 3 and sum(frame[2] for frame in pair.frames()) == total and all(fits(ipc, window) for window in pair.ids), f"{how}: a pair again {pair.frames()}")
    ipc.focus_window(pair.ids[0])
    s.settle_all()
    works(pair)
    pair.close()


def cells(s):
    """Clients that take only sizes of whole cells: their frames lead while the
    handle is held, and follow what they chose once they have answered."""
    pair = Pair(s, slack=3 + 37, REDIWM_TEST_SIZE_STEP="37")
    ipc = s.ipc
    pair.hold(37)
    if CLINT:  # Classic's follow with every answer.
        wait_for(lambda: pair.gap() == 3, f"the gutter stays: {pair.frames()}")
        aw = pair.frames()[0][2]
        pair.pull(61)
        wait_for(lambda: pair.frames()[0][2] == aw + 24 and pair.gap() == 3, f"while they answer: {pair.frames()}")
    pair.drop()
    free(s)
    for window in pair.ids:
        wait_for(lambda: fits(ipc, window) and ipc.get_window_debug(window)["client_box"]["width"] % 37 == 0,
                 f"it has the size its client chose: {ipc.get_window_debug(window)}")
    # The handle is where the gutter is, not beside what the clients leave.
    (ax, ay, aw, ah), (bx, *_) = pair.frames()
    held = 0
    for x in range(ax + aw, bx):
        pair.move(x, ay + ah // 2)
        held += pair.cursor() == "grab"
    assert held == 3, (pair.frames(), held)
    pair.close()


def two_displays(s, unplug):
    """A seam on each display. The second display goes while its own is held."""
    ipc = s.ipc
    first, second = sorted(ipc.get_outputs(), key=lambda row: row["x"])
    left, right = Pair(s, first), Pair(s, second)
    for pair, other in ((left, right), (right, left)):
        still = other.frames()
        works(pair)
        assert other.frames() == still, "the other display's strip moved"
    right.hold(60)
    wait_for(lambda: right.frames()[0][2] - right.frames()[1][2] > 100, f"it moved: {right.frames()}")
    unplug(second["name"])
    wait_for(lambda: len(ipc.get_outputs()) == 1, "one display is left")
    # The simulated pointer was on it.
    left.move(first["x"] + 60, first["y"] + 60)
    right.output = first
    right.drop()
    free(s)
    for window in left.ids + right.ids:
        wait_for(lambda: fits(ipc, window), f"it fits its frame: {ipc.get_window_debug(window)}")
        assert s.window(window)["placement"] == "automatic", s.window(window)
    ipc.focus_window(left.ids[0])
    s.settle_all()
    works(left)


def run(name, scenarios, extra=MOTION_OFF, outputs=1, env_extra=None):
    from scrolling import Session
    with tempfile.TemporaryDirectory(prefix="rediwm-seam-life-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        s = Session(tmp, base_config() + extra, outputs=outputs, env_extra=env_extra(tmp) if env_extra else None)
        try:
            for scenario in scenarios:
                scenario(s)
        except Exception:
            s.dump_log()
            raise
        finally:
            s.stop()
    print(f"PASS: seam lifecycle, {name}", flush=True)


def main(only):
    def wanted(name):
        return not only or name in only

    for how in ("close", "minimize", "maximize"):
        if wanted(how):
            run(how, [lambda s, side=side: leaves(s, how, side) for side in (0, 1)])
    if wanted("cells"):
        run("cells", [cells])
    if wanted("motion"):
        run("motion", [lambda s: works(Pair(s))], extra="")
    if wanted("reduced"):
        run("reduced motion", [lambda s: works(Pair(s))], extra='[animations]\nreduced_motion = "on"\n')
    if wanted("displays"):
        if CLINT:
            run("displays", [lambda s: two_displays(s, lambda _: s.process.monitor.sendall(b"1"))], outputs=2)
        else:
            from output_reconnect import hotplug, hotplug_environment
            run("displays", [lambda s: two_displays(s, lambda name: hotplug(s.tmp / "hotplug", "unplug " + name))],
                outputs=2, env_extra=hotplug_environment)


if __name__ == "__main__":
    main(sys.argv[1:])
