#!/usr/bin/env python3
"""ICCCM's WM_STATE when an X11 window is shown. Wine takes the first
NormalState for a passing one when it had started the window minimized, as
Warframe's, and asks for nothing, fullscreen included, before it is told again.
Needs Xwayland.
"""
from pathlib import Path
import tempfile

from ipc_client import IPCClient
from xwayland_support import build_client, start_compositor, start_x11_client, wait_for

NORMAL, ICONIC = "wm-state 1", "wm-state 3"


class Client:
    def __init__(self, tmp, display, name, *commands):
        self.log = tmp / f"{name}.log"
        self.name = name
        self.process = start_x11_client(tmp, display, self.log, "--no-map", "--title", name)
        self.tell(*commands)

    def tell(self, *commands):
        for command in commands:
            self.process.stdin.write(command + "\n")
        self.process.stdin.flush()

    def said(self):
        return self.log.read_text().splitlines()

    def states(self):
        return [line for line in self.said() if line.startswith("wm-state ")]

    def stop(self):
        self.process.kill()
        self.process.wait()


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-x11-map-state-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        compositor, log = start_compositor(tmp, "[compositor]\nxwayland = true\n")
        clients = []
        try:
            wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "IPC socket did not appear")
            with IPCClient(tmp) as ipc:
                def window(name):
                    return next((w for w in ipc.get_windows() if w["title"] == name), None)

                def fullscreen(name):
                    return (w := window(name)) is not None and ipc.get_window_debug(w["id"])["fullscreen"]

                def client(name, *commands):
                    clients.append(Client(tmp, display, name, *commands))
                    return clients[-1]

                display = ipc.query("get_runtime_info")["xwayland_display"]

                # Like Wine: it goes fullscreen when it is told a second time.
                game = client("game", "fullscreen-after 2", "map")
                wait_for(lambda: fullscreen("game"), lambda: f"fullscreen: {window('game')}, {game.said()}")
                assert game.said().count("fullscreen-requested") == 1 and set(game.states()) == {NORMAL}, game.said()
                print("PASS: told again when it is shown, a client like Wine's is fullscreen")

                plain = client("plain", "map")
                shown = wait_for(lambda: window("plain"), "shown")
                wait_for(lambda: len(plain.states()) >= 2, lambda: f"told again: {plain.said()}")
                assert set(plain.states()) == {NORMAL} and not fullscreen("plain"), (plain.said(), window("plain"))
                ipc.action("minimize_window", {"id": shown["id"]})
                wait_for(lambda: plain.states()[-1] == ICONIC, lambda: f"minimized: {plain.said()}")
                # Mapped again it is shown, whatever it was before.
                plain.tell("unmap")
                wait_for(lambda: window("plain") is None, "withdrawn")
                plain.tell("map")
                wait_for(lambda: (w := window("plain")) and not w["is_minimized"] and plain.states()[-1] == NORMAL,
                         lambda: f"mapped again: {window('plain')}, {plain.said()}")
                print("PASS: the state is the one that the window has: normal, minimized, mapped again")

                bare = client("bare", "override 1", "map")
                wait_for(lambda: "mapped" in bare.said(), "an override-redirect window is mapped")
                last = client("last", "map")
                wait_for(lambda: len(last.states()) >= 2, "a later window is told")
                assert not bare.states(), bare.said()
                print("PASS: an override-redirect window is told nothing")
        finally:
            for each in clients:
                each.stop()
            compositor.terminate()
            compositor.wait(timeout=5)
            log.close()


if __name__ == "__main__":
    main()
