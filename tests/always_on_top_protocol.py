#!/usr/bin/env python3
"""Always on Top through rediwm_titlebar_tabs_v1 version 5, the path of the
Files and Editor menus: requests from the focused window are applied,
requests from a background window are refused, changes made in the
compositor reach the client, and version 4 clients see nothing new."""
from wayland_test_socket import find_wayland_display_name
import os
from pathlib import Path
import subprocess
import tempfile

from desktop_zoom import ROOT, build_client, wait_for
from ipc_client import IPCClient, spawn_compositor, stop_process


def compile_client(tmp):
    build_client(tmp)
    xml = ROOT / "protocol/rediwm-titlebar-tabs-v1.xml"
    for mode, suffix in (("client-header", "client-protocol.h"), ("private-code", "protocol.c")):
        scanned = subprocess.run(["wayland-scanner", mode, str(xml), str(tmp / f"rediwm-titlebar-tabs-v1-{suffix}")],
                                 capture_output=True, text=True)
        # Version 1 entries follow version 2 ones in the XML. Moving them would
        # renumber their opcodes and break clients built against it, so the
        # scanner's warning about that order is expected; anything else shows.
        other = [line for line in scanned.stderr.splitlines()
                 if line.strip() and "since version not increasing" not in line]
        if other or scanned.returncode != 0:
            print("\n".join(other) or scanned.stderr)
        scanned.check_returncode()
    subprocess.run(["cc", "-Wall", "-Wextra", f"-I{tmp}", str(ROOT / "tests/titlebar_tabs_client.c"),
                    str(tmp / "xdg-shell-protocol.c"), str(tmp / "xdg-decoration-protocol.c"),
                    str(tmp / "rediwm-titlebar-tabs-v1-protocol.c"), "-lwayland-client", "-lm",
                    "-o", str(tmp / "tabs-client")], check=True)


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-on-top-protocol-") as directory:
        tmp = Path(directory)
        compile_client(tmp)
        process, log = spawn_compositor(tmp, config_content='[compositor]\nxwayland = false\n[animations]\nenabled = false\n',
            env_extra={"DBUS_SESSION_BUS_ADDRESS": "", "XDG_CACHE_HOME": str(tmp / "cache"),
                       "XDG_CONFIG_HOME": str(tmp / "config"), "XDG_DATA_HOME": str(tmp / "data")})
        clients = []
        try:
            with IPCClient(tmp) as ipc:
                ipc.wait_for("wallpaper_presented", timeout_ms=10000)
                display = wait_for(lambda: find_wayland_display_name(tmp), "display")
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=display)
                env.pop("WAYLAND_DEBUG", None)

                def window(name):
                    return next((w for w in ipc.get_windows() if w["app_id"] == name), None)

                class Peer:
                    def __init__(self, name, version):
                        self.name = name
                        self.path = tmp / f"{name}.log"
                        with self.path.open("w") as out:
                            self.process = subprocess.Popen([str(tmp / "tabs-client"), name, str(version)], env=env,
                                                            stdin=subprocess.PIPE, stdout=out, stderr=out, text=True)
                        clients.append(self.process)
                        wait_for(lambda: "ready\n" in self.text(), f"{name} failed to start")
                        wait_for(lambda: window(name), f"{name} did not map")
                        self.id = window(name)["id"]
                        assert f"bound {version}\n" in self.text(), self.text()

                    def text(self): return self.path.read_text()
                    def states(self): return [line for line in self.text().splitlines() if line.startswith("on_top ")]
                    def send(self, command):
                        old = self.text().count(f"ack {command}\n")
                        self.process.stdin.write(command + "\n")
                        self.process.stdin.flush()
                        wait_for(lambda: self.text().count(f"ack {command}\n") > old,
                                 lambda: f"no ack for {command}: {self.text()[-1500:]}")
                    def expect_states(self, expected):
                        wait_for(lambda: len(self.states()) >= len(expected),
                                 lambda: f"{self.name}: expected {expected}, got {self.states()}")
                        self.send("sync")
                        assert self.states() == expected, (self.name, self.states(), expected)
                    def on_top(self):
                        return bool(window(self.name).get("is_always_on_top"))

                def toggle_from_menu(wid):
                    # Rows (Canvas): Always on Top, Close, Force Close.
                    bar = ipc.get_shell_state()["taskbars"][0]
                    box = next(c["box"] for c in bar["chips"] if c["window_id"] == wid)
                    ipc.move_cursor(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
                    ipc.action('pointer_button', {"button": 273, "pressed": True})
                    ipc.action('pointer_button', {"button": 273, "pressed": False})
                    ipc.wait_for_frame()
                    for code in (108, 28):  # Down selects Always on Top, Enter runs it.
                        ipc.key(code, True)
                        ipc.key(code, False)
                    ipc.wait_for_frame()

                # The state arrives once the strip belongs to the window.
                a = Peer("tabs.a", 5)
                a.expect_states(["on_top 0"])
                assert ipc.get_focused_window()["id"] == a.id

                # The focused window's request is applied and answered.
                a.send("set 1")
                a.expect_states(["on_top 0", "on_top 1"])
                assert a.on_top()

                # A background window's request is refused: no change, no event.
                b = Peer("tabs.b", 5)
                b.expect_states(["on_top 0"])
                assert ipc.get_focused_window()["id"] == b.id
                a.send("set 0")
                a.expect_states(["on_top 0", "on_top 1"])
                assert a.on_top(), "a background window changed its own state"

                # A change made in the compositor (the window menu) reaches the
                # client; other windows hear nothing.
                toggle_from_menu(a.id)
                a.expect_states(["on_top 0", "on_top 1", "on_top 0"])
                assert not a.on_top()
                b.expect_states(["on_top 0"])

                # Refused, then accepted once focused. A request that changes
                # nothing is still answered with the current state.
                a.send("set 1")
                a.expect_states(["on_top 0", "on_top 1", "on_top 0"])
                ipc.focus_window(a.id)
                wait_for(lambda: ipc.get_focused_window()["id"] == a.id, "a did not take focus")
                a.send("set 1")
                a.expect_states(["on_top 0", "on_top 1", "on_top 0", "on_top 1"])
                a.send("set 1")
                a.expect_states(["on_top 0", "on_top 1", "on_top 0", "on_top 1", "on_top 1"])
                assert a.on_top()

                # Version 4 clients keep working and never see the new event,
                # whatever the compositor does to their window.
                old = Peer("tabs.old", 4)
                toggle_from_menu(old.id)
                assert old.on_top()
                old.send("sync")
                assert old.states() == [], old.states()
                assert old.process.poll() is None and process.poll() is None
            print("PASS: titlebar tabs v5 Always on Top: focused, refused, compositor changes, unchanged answer, v4 clients")
        except Exception:
            log.flush()
            for path in tmp.glob("tabs.*.log"):
                print(f"{path.name}:\n{path.read_text(errors='replace')[-3000:]}")
            print((tmp / "compositor.log").read_text()[-3000:])
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(process)
            log.close()


if __name__ == "__main__":
    run()
