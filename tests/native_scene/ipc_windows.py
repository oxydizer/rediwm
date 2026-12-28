"""Live XDG mappings on the private simulated seat, with Pixman output proof."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from frame_latency import build_probe
from ipc_client import IPCClient, spawn_compositor, stop_process
from ipc_dump_buffer import denied
from launch_placeholder import build_test_client
from seat import Observer
from wlr_protocols import compile_fixture
from xwayland_support import wayland_display_name


red, blue = (255, 0, 0), (0, 0, 255)


class WindowSession:
    def __init__(self, ipc, tmp, proc, clients, env, automation):
        self.ipc = ipc
        self.tmp = tmp
        self.proc = proc
        self.clients = clients
        self.env = env
        self.automation = automation

    def action(self, name, **params):
        return self.ipc.action(name, params)

    def rows(self):
        return {w["id"]: w for w in self.ipc.get_windows()}

    def settled(self, *ids):
        for wid in ids:
            self.ipc.wait_for("window_geometry_settled", window_id=wid)

    def add(self, name, fill, **options):
        with (self.tmp / name).open("w") as output:
            self.clients.append(subprocess.Popen([str(self.tmp / "client"), "--app-id", name, "--title", name],
                env=dict(self.env, REDIWM_TEST_FILL=fill, REDIWM_TEST_COMMANDS="1", **options),
                stdin=subprocess.PIPE, stdout=output))
        self.ipc.wait_for("window_mapped", app_id=name)
        wid = next(w["id"] for w in self.ipc.get_windows() if w["app_id"] == name)
        self.settled(*self.rows())
        return wid

    def command(self, client, message):
        client.stdin.write((message + "\n").encode())
        client.stdin.flush()

    def box(self, wid):
        return self.ipc.get_window_debug(wid)["client_box"]

    def move(self, wid, x, y):
        self.action("move_window_to", id=wid, x=x, y=y)
        self.settled(wid)

    def mode(self, name):
        self.action("set_desktop_mode", mode=name, persist=False)
        self.settled(*self.rows())

    def pixel(self, point, color):
        if not self.automation:
            return
        from PIL import Image
        path = self.tmp / "proof.png"
        self.ipc.screenshot(str(path), output="NATIVE-1")
        with Image.open(path) as image:
            actual = image.convert("RGB").getpixel(point)
            assert actual == color, (point, actual, color)
        path.unlink()

    def front(self, wid, back, color):
        self.ipc.wait_for("window_focused", window_id=wid)
        self.settled(wid, back)
        state = self.rows()
        assert state[wid]["is_focused"] and not state[wid]["is_minimized"], state
        assert state[back]["is_minimized"] and not state[back]["is_focused"], state
        assert state[wid]["tab_group_front"] == state[back]["tab_group_front"] == wid
        assert {state[wid]["tab_group_index"], state[back]["tab_group_index"]} == {0, 1}
        assert self.box(wid) == self.box(back)
        point = (state[wid]["x"] + 40, state[wid]["y"] + 40)
        assert self.ipc.hit_test(*point)["window_id"] == wid
        assert not self.ipc.get_window_debug(back)["outputs"]
        self.pixel(point, color)

    def pairs(self):
        caps = set(self.ipc.get_capabilities())
        assert {"tab_group_join", "tab_group_leave", "undo", "set_window_zoom"} <= caps
        assert ("screenshot" in caps) == self.automation
        descriptions = {entry["name"]: entry for entry in self.ipc.query("describe_ipc")["commands"]}
        assert set(descriptions) == caps
        assert "move or resize" in descriptions["undo"]["description"]
        assert "Pixman" in descriptions["set_window_zoom"]["description"]
        first = self.add("red-client", "ffff0000", REDIWM_TEST_RESIZE="1")
        second = self.add("blue-client", "ff0000ff")
        self.move(first, 80, 80)
        self.move(second, 600, 100)
        self.ipc.focus_window(second)
        self.settled(first, second)
        denied(lambda: self.action("tab_group_join", id=first, into=first), "NotJoinable")
        denied(lambda: self.action("tab_group_join", id=first, into=9999), "UnknownWindow")
        denied(lambda: self.action("tab_group_leave", id=9999), "UnknownWindow")
        denied(lambda: self.action("tab_group_leave", id=first), "NotInTabGroup")
        denied(lambda: self.action("set_window_zoom", id=9999, percent=70), "UnknownWindow")
        denied(lambda: self.action("set_window_zoom", id=first, percent=70), "Unsupported")
        self.action("tab_group_join", id=second, into=first, index=0)
        self.front(first, second, red)
        self.action("tab_group_join", id=second, into=first, index=100)
        assert self.rows()[second]["tab_group_index"] == 1
        self.action("tab_group_join", id=second, into=first, index=0)
        assert self.rows()[second]["tab_group_index"] == 0
        assert self.ipc.hit_test(640, 140).get("window_id") != second
        denied(lambda: self.action("set_window_size", id=first, width=500, height=290), "Unsupported")
        self.move(first, 150, 120)
        self.ipc.focus_window(second)
        self.front(second, first, blue)
        assert self.box(second)["x"] == 150
        self.action("minimize_window", id=second)
        self.settled(first, second)
        assert all(w["is_minimized"] and not w["is_focused"] for w in self.rows().values())
        self.action("restore_window", id=first)
        self.front(first, second, red)
        if self.automation:
            self.ipc.click_widget(f"taskbar/window/{second}")
            self.front(second, first, blue)
            self.ipc.focus_window(first)
            self.front(first, second, red)
        self.action("move_to_workspace", id=first, workspace=2)
        self.front(first, second, red)
        assert {w["workspace_id"] for w in self.rows().values()} == {2}
        self.action("move_to_workspace", id=first, workspace=1)
        self.front(first, second, red)
        self.action("tab_group_leave", id=second)
        self.settled(first, second)
        assert all("tab_group_front" not in w and not w["is_minimized"] for w in self.rows().values())
        self.move(second, 650, 120)
        self.pixel((690, 160), blue)
        self.pixel((190, 160), red)
        self.action("undo")
        assert self.box(first) == self.box(second)
        denied(lambda: self.action("undo"), "NothingToUndo")
        assert self.ipc.get_focused_window()["id"] == first
        self.move(second, 650, 120)
        before = self.box(first)
        peer_before = self.box(second)
        self.command(self.clients[0], "hold")
        wait_for(lambda: "holding" in (self.tmp / "red-client").read_text(), "hold configure")
        self.action("set_window_size", id=first, width=510, height=320)
        denied(lambda: self.action("undo"), "Busy")
        self.command(self.clients[0], "release")
        self.settled(first)
        assert self.box(first)["width"] == 510
        denied(lambda: self.action("tab_group_join", id=second, into=first), "NotJoinable")
        self.action("undo")
        self.settled(first)
        assert self.box(first) == before
        assert self.box(second) == peer_before
        assert all("tab_group_front" not in w and not w["is_minimized"] for w in self.rows().values())
        assert self.ipc.hit_test(before["x"] + before["width"] + 5, before["y"] + 60).get("window_id") != first
        if self.automation:
            # The client starts a top-left resize from its visible geometry.
            x, y = before["x"] + 4, before["y"] + 4
            self.proc.inject_input("p", x, y)
            self.proc.inject_input("b", 272, 1)
            wait_for(lambda: self.ipc.get_window_debug(first)["is_resizing"], "XDG resize grab")
            self.proc.inject_input("p", x + 30, y + 20)
            wait_for(lambda: self.box(first)["width"] == before["width"] - 30, "interactive resize")
            self.proc.inject_input("b", 272, 0)
            self.settled(first)
            self.action("undo")
            self.settled(first)
            assert self.box(first) == before
        self.action("tab_group_join", id=second, into=first)
        self.ipc.close_window(first)
        self.ipc.wait_for("window_closed", window_id=first)
        self.ipc.wait_for("window_focused", window_id=second)
        self.settled(second)
        assert "tab_group_front" not in self.rows()[second] and self.box(second) == before
        self.pixel((190, 160), blue)
        denied(lambda: self.action("tab_group_leave", id=first), "UnknownWindow")
        return second

    def lifecycle(self, second, peer):
        third = self.add("third-client", "ffff0000")
        self.action("tab_group_join", id=third, into=second)
        self.front(second, third, blue)
        self.command(self.clients[-1], "unmap")
        self.ipc.wait_for("window_closed", window_id=third)
        assert "tab_group_front" not in self.rows()[second]
        self.command(self.clients[-1], "remap")
        self.ipc.wait_for("window_mapped", app_id="third-client")
        remapped = next(w["id"] for w in self.rows().values() if w["app_id"] == "third-client")
        assert third != remapped
        self.settled(second, remapped)
        denied(lambda: self.action("tab_group_join", id=third, into=second), "UnknownWindow")
        self.action("tab_group_join", id=remapped, into=second)
        # Two independent implementations, including a fixed-buffer
        # peer which refuses to commit the requested resize.
        self.clients.append(subprocess.Popen([str(peer), "--force-size", "400", "260"], env=self.env,
                                        stdout=subprocess.DEVNULL))
        self.ipc.wait_for("window_mapped", app_id="test.placeholder")
        green = next(w["id"] for w in self.rows().values() if w["app_id"] == "test.placeholder")
        self.settled(second, green, remapped)
        denied(lambda: self.action("tab_group_join", id=green, into=second), "TabGroupFull")
        self.ipc.close_window(remapped)
        self.ipc.wait_for("window_closed", window_id=remapped)
        assert "tab_group_front" not in self.rows()[second]
        self.action("set_window_size", id=green, width=420, height=270)
        self.settled(green)
        denied(lambda: self.action("undo"), "NothingToUndo")
        self.action("tab_group_join", id=green, into=second)
        self.ipc.focus_window(green)
        self.front(green, second, (0, 255, 0))
        self.action("tab_group_leave", id=green)
        assert all("tab_group_front" not in w and not w["is_minimized"] for w in self.rows().values())
        self.move(green, 600, 150)
        self.clients[-1].terminate()
        self.ipc.wait_for("window_closed", window_id=green)
        denied(lambda: self.action("undo"), "NothingToUndo")

    def ordinary_canvas(self, wid):
        self.mode("canvas")
        self.move(wid, 100, 100)
        before = self.box(wid)
        self.move(wid, 180, 130)
        self.action("undo")
        assert self.box(wid) == before
        self.action("set_window_zoom", id=wid, percent=85)
        assert self.rows()[wid]["zoom_percent"] == 85
        self.action("set_window_zoom", id=wid, percent=100)
        assert self.rows()[wid]["zoom_percent"] == 100

    def interactive_move(self):
        probe = build_probe(self.tmp)
        client = subprocess.Popen([str(probe), "paced-drag", "20", str(self.tmp / "frames")],
                                  env=self.env, stdin=subprocess.PIPE)
        self.clients.append(client)
        self.ipc.wait_for("window_mapped", app_id="frame-probe")
        wid = next(w["id"] for w in self.rows().values() if w["app_id"] == "frame-probe")
        self.ipc.focus_window(wid)
        self.settled(wid)
        self.move(wid, 200, 100)
        before = self.box(wid)
        # The probe starts its XDG move when pressed anywhere on its surface.
        x = before["x"] + before["width"] // 2
        y = before["y"] + before["height"] // 2
        assert self.ipc.hit_test(x, y)["window_id"] == wid
        self.proc.inject_input("p", x, y)
        self.proc.inject_input("b", 272, 1)
        self.proc.inject_input("p", x + 42, y + 36)
        wait_for(lambda: self.box(wid)["x"] == before["x"] + 42, "interactive move")
        self.proc.inject_input("b", 272, 0)
        self.settled(wid)
        self.action("undo")
        self.settled(wid)
        assert self.box(wid) == before
        client.stdin.close()
        self.ipc.wait_for("window_closed", window_id=wid)
        assert client.wait(timeout=5) == 0

    def canvas(self, second):
        fourth = self.add("fourth-client", "ffff0000")
        assert fourth != second
        self.action("tab_group_join", id=fourth, into=second)
        self.mode("scrolling")
        assert all("tab_group_front" not in w and not w["is_minimized"] for w in self.rows().values())
        denied(lambda: self.action("tab_group_join", id=second, into=fourth), "NotJoinable")
        denied(lambda: self.action("undo"), "Unsupported")
        denied(lambda: self.action("set_window_zoom", id=second, percent=70), "Unsupported")
        self.mode("canvas")
        self.move(fourth, 650, 100)
        self.move(second, 100, 100)
        before = self.box(second)
        self.ipc.focus_window(second)
        self.settled(second, fourth)
        denied(lambda: self.action("set_window_zoom", id=second, percent=71), "InvalidRequest")
        # Keep the same client-local point under the pointer.
        client_log = self.tmp / "blue-client"
        start = len(client_log.read_text())
        self.proc.inject_input("p", before["x"] + 50, before["y"] + 50)
        wait_for(lambda: "50.000 50.000" in client_log.read_text()[start:], "pointer anchor")
        self.action("set_window_zoom", id=second, percent=70)
        zoomed = self.box(second)
        assert zoomed == dict(before, x=115, y=115), zoomed
        assert self.ipc.get_window_debug(second)["zoom_percent"] == self.rows()[second]["zoom_percent"] == 70
        assert self.rows()[fourth]["zoom_percent"] == 100 and self.box(fourth)["x"] == 650
        assert self.ipc.get_focused_window()["id"] == second
        assert self.ipc.hit_test(zoomed["x"] + round(.7 * zoomed["width"]) + 1, 160).get("window_id") != second
        self.pixel((290, 241), blue)
        self.pixel((199, 178), (0, 255, 0))
        self.pixel((690, 140), red)
        # The camera can clip a scaled window. Validate the source crop on
        # both axes instead of stretching the remainder into the destination.
        self.action("set_camera", x=145, y=145)
        self.pixel((54, 33), (0, 255, 0))
        self.pixel((145, 96), blue)
        self.action("reset_camera")
        self.action("set_zoom", percent=85)
        cam = self.ipc.query("get_camera")
        point = (round((115 + 120 * .7 - cam["x"]) * .85), round((115 + 90 * .7 - cam["y"]) * .85))
        self.pixel(point, (0, 255, 0))
        hit = self.ipc.hit_test(*point)
        assert hit["window_id"] == second and abs(hit["local_x"] - 20) < 3 and abs(hit["local_y"] - 10) < 3, hit
        start = len(client_log.read_text())
        self.proc.inject_input("p", *point)
        self.proc.inject_input("b", 272, 1)
        self.proc.inject_input("b", 272, 0)
        def received():
            text = client_log.read_text()[start:]
            return "button 272 1" in text and any(abs(float(x)-20) < 3 and abs(float(y)-10) < 3
                for x, y in re.findall(r"enter child ([\d.]+) ([\d.]+)", text))
        wait_for(received, "missing child-local Wayland pointer and click")
        self.action("reset_camera")
        self.action("set_window_zoom", id=second, percent=100)
        assert self.rows()[second]["zoom_percent"] == 100
        denied(lambda: self.action("set_window_zoom", id=second, percent=120), "InvalidRequest")
        denied(lambda: self.action("set_window_zoom", id=second, percent=65), "InvalidRequest")
        self.action("set_window_zoom", id=second, percent=55)
        assert self.rows()[second]["zoom_percent"] == 55
        # At 55% this root is fully left of the viewport even though 40%
        # of its unscaled box still overlaps. Focus must reveal actual pixels.
        self.ipc.focus_window(fourth)
        small = self.box(second)
        self.action("set_camera", x=small["x"] + round(small["width"] * .6), y=0)
        assert not self.ipc.get_window_debug(second)["outputs"]
        self.ipc.focus_window(second)
        self.ipc.wait_for("window_focused", window_id=second)
        self.settled(second, fourth)
        assert self.ipc.get_window_debug(second)["outputs"] == ["NATIVE-1"]
        self.mode("classic")
        assert self.rows()[second]["zoom_percent"] == 100
        self.move(second, 135, 95)
        self.action("switch_workspace", workspace=2)
        self.action("switch_workspace", workspace=1)
        self.settled(second, fourth)
        denied(lambda: self.action("undo"), "NothingToUndo")
        return fourth

    def authorization(self, second, fourth):
        self.move(second, 110, 90)
        lock_dir = self.tmp / "lock"
        lock_dir.mkdir()
        compile_fixture(lock_dir)
        locker = subprocess.Popen([str(lock_dir / "fixture"), "lock"], env=self.env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.clients.append(locker)
        Observer(locker).expect("locked")
        def refused(reason):
            denied(lambda: self.action("undo"), reason)
            denied(lambda: self.action("tab_group_join", id=second, into=fourth), reason)
            denied(lambda: self.action("tab_group_leave", id=second), reason)
            denied(lambda: self.action("set_window_zoom", id=second, percent=70), reason)
        refused("SessionLocked")
        locker.stdin.write(b"unlock\n")
        locker.stdin.flush()
        assert locker.wait(timeout=5) == 0
        self.settled(second)
        denied(lambda: self.action("undo"), "NothingToUndo")
        self.move(second, 120, 90)
        self.proc.fixture_seat.settimeout(5)
        self.proc.fixture_seat.sendall(b"d")
        assert self.proc.fixture_seat.recv(32) == b"paused"
        refused("Busy")
        enabled = self.proc.fixture_displays.count("enabled")
        self.proc.fixture_seat.sendall(b"e")
        wait_for(lambda: self.proc.fixture_displays.count("enabled") > enabled, "seat resume")
        self.settled(second)
        denied(lambda: self.action("undo"), "NothingToUndo")


def run(automation):
    with tempfile.TemporaryDirectory(prefix="clint-windows-") as directory:
        tmp = Path(directory)
        config = '[compositor]\nxwayland = false\ndesktop_mode = "classic"\ninactive_dim = false\n'
        # Window steps can differ from the camera table. Keep identity usable
        # when omitted and reject configured magnification in this subset.
        config += "zoom_steps = [1.2, 0.85, 0.70, 0.65, 0.55]\n"
        proc, log = spawn_compositor(tmp, renderer="pixman", outputs="1", config_content=config,
                                     env_extra={"REDIWM_IPC_AUTOMATION": str(int(automation))})
        clients = []
        try:
            build_client(tmp)
            peer = build_test_client(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            env.pop("WAYLAND_SOCKET", None)
            with IPCClient(tmp, timeout=15) as ipc:
                test = WindowSession(ipc, tmp, proc, clients, env, automation)
                second = test.pairs()
                test.lifecycle(second, peer)
                if automation:
                    test.interactive_move()
                    fourth = test.canvas(second)
                    test.authorization(second, fourth)
                else:
                    test.ordinary_canvas(second)
        except BaseException:
            print((tmp / "compositor.log").read_text(errors="replace")[-2500:])
            raise
        finally:
            for client in clients:
                stop_process(client)
            stop_process(proc)
            log.close()
        assert proc.returncode == 0, proc.returncode


if __name__ == "__main__":
    run(False)
    run(True)
    print("PASS: simulated KMS XDG pairs, geometry undo, Canvas window zoom, lock and seat revocation")
