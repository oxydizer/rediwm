#!/usr/bin/env python3
"""Relative pointer motion, pointer lock/confinement and pointer warps with real Wayland peers."""
import os
from pathlib import Path
import subprocess
import tempfile
import time

from desktop_zoom import ROOT, build_client
from xwayland import start_compositor, ipc_connect, request, wait_for, wayland_display_name


def compile_client(tmp):
    build_client(tmp)
    system = Path(subprocess.check_output(
        ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
    protocols = {
        "pointer-constraints-unstable-v1": system / "unstable/pointer-constraints/pointer-constraints-unstable-v1.xml",
        "relative-pointer-unstable-v1": system / "unstable/relative-pointer/relative-pointer-unstable-v1.xml",
        "pointer-warp-v1": system / "staging/pointer-warp/pointer-warp-v1.xml",
    }
    sources = [tmp / "xdg-shell-protocol.c", tmp / "xdg-decoration-protocol.c"]
    for name, path in protocols.items():
        for mode, suffix in (("client-header", "client-protocol.h"), ("private-code", "protocol.c")):
            subprocess.run(["wayland-scanner", mode, str(path), str(tmp / f"{name}-{suffix}")], check=True)
        sources.append(tmp / f"{name}-protocol.c")
    subprocess.run(["cc", "-Wall", "-Wextra", f"-I{tmp}",
                    str(ROOT / "tests/pointer_constraints_client.c"), *map(str, sources),
                    "-lwayland-client", "-lm", "-o", str(tmp / "constraints-client")], check=True)


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-pointer-constraints-") as directory:
        tmp = Path(directory)
        compile_client(tmp)
        compositor, log = start_compositor(tmp, '[compositor]\nxwayland = false\n[keybinds]\n"F9" = "set_depth 2"\n"F8" = "set_depth 0"\n'
                                          '[[window_rules]]\napp_id = "rediwm.pip"\nalways_on_top = true\nfocus = false\n')
        clients = []
        sock = reader = None
        try:
            sock, reader = ipc_connect(tmp)
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            env.pop("DISPLAY", None)
            env.pop("WAYLAND_DEBUG", None)

            def req(value): return request(sock, reader, value)
            def action(name, params=None): return req({"version": 1, "command": name, "params": params or {}})
            def windows(): return req({'version': 1, 'command': 'windows'})["Windows"]
            def window(name): return next((w for w in windows() if w["app_id"] == name), None)
            def focus(name): action('focus_window', {"id": window(name)["id"]})
            def cursor():
                state = req({'version': 1, 'command': 'get_input_state'})["InputState"]
                return state["pointer_x"], state["pointer_y"]
            def move(x, y): action('move_cursor', {"x": round(x), "y": round(y)})
            def nudge(dx, dy): action('move_cursor_relative', {"dx": dx, "dy": dy})

            class Peer:
                def __init__(self, name):
                    self.name = name
                    self.path = tmp / f"{name}.log"
                    with self.path.open("w") as out:
                        self.process = subprocess.Popen([str(tmp / "constraints-client"), name], env=env,
                                                        stdin=subprocess.PIPE, stdout=out, stderr=out, text=True)
                    clients.append(self.process)
                    wait_for(lambda: "ready\n" in self.text(), f"{name} failed to start")
                    wait_for(lambda: window(name), f"{name} did not map")

                def text(self): return self.path.read_text()
                def count(self, text):
                    # Whole lines: "unlocked" must not count as "locked".
                    if text.endswith("\n"): return self.text().splitlines().count(text[:-1])
                    return self.text().count(text)
                def send(self, command):
                    old = self.count(f"ack {command}\n")
                    self.process.stdin.write(command + "\n")
                    self.process.stdin.flush()
                    wait_for(lambda: self.count(f"ack {command}\n") > old,
                             lambda: f"no ack for {command}: {self.text()[-1500:]}")

                def expect_count(self, text, count):
                    wait_for(lambda: self.count(text) >= count,
                             lambda: f"expected {count}x {text!r}: {self.text()[-1500:]}")
                    self.send("sync")
                    assert self.count(text) == count, f"expected exactly {count}x {text!r}: {self.text()[-1500:]}"

                def last_motion(self):
                    self.send("sync")
                    line = [l for l in self.text().splitlines() if l.startswith("motion ")][-1]
                    return tuple(float(v) for v in line.split()[1:])

            game = Peer("rediwm.game")
            for interface in ("zwp_pointer_constraints_v1", "zwp_relative_pointer_manager_v1", "wp_pointer_warp_v1"):
                assert f"global {interface} 1\n" in game.text(), game.text()
            other = Peer("rediwm.other")
            focus("rediwm.game")

            def origin():
                # The fixture has a child subsurface at (100,80)-(160,120);
                # every probe below stays clear of it.
                w = window("rediwm.game")
                x, y = w["x"] + 20, w["y"] + 20
                hit = req({"version": 1, "command": 'hit_test', "params": {"x": x, "y": y}})["HitTest"]
                assert hit["window_id"] == w["id"], hit
                return x - hit["local_x"], y - hit["local_y"]

            ox, oy = origin()
            move(ox + 20, oy + 20)
            game.send("relative")
            nudge(7, -3)
            game.expect_count("relative 7.000 -3.000 7.000 -3.000\n", 1)
            print("PASS: globals and relative motion")

            # A warp moves the cursor to a point on the client's own surface
            # and reports plain motion there, never a relative delta.
            relatives = game.count("relative ")
            game.send("warp main 30 40")
            assert cursor() == (ox + 30, oy + 40), (cursor(), (ox, oy))
            assert game.last_motion() == (30, 40), game.last_motion()
            # Any surface of the focused tree: the child sits at (100,80).
            game.send("warp child 10 5")
            assert cursor() == (ox + 110, oy + 85), (cursor(), (ox, oy))
            game.send("warp main 30 40")
            assert cursor() == (ox + 30, oy + 40), cursor()
            assert game.count("relative ") == relatives, "a warp sent relative motion"
            for refused in ("warp main 50 50 1", "warp main -1 10", "warp main 10 100000"):
                game.send(refused)
                assert cursor() == (ox + 30, oy + 40), (refused, cursor())
            # Only the client under the pointer may move it.
            focus("rediwm.other")
            other.send("warp main 20 20")
            assert cursor() == (ox + 30, oy + 40), ("unfocused warp", cursor())
            focus("rediwm.game")
            move(ox + 20, oy + 20)
            print("PASS: pointer warp to the focused surface tree; bad serial, outside and unfocused refused")

            # A lock freezes the cursor and wl_pointer motion but keeps
            # relative deltas flowing: this is mouse-look.
            game.send("lock persistent")
            game.expect_count("locked\n", 1)
            held = cursor()
            motions = game.count("motion ")
            nudge(40, 25)
            game.expect_count("relative 40.000 25.000 40.000 25.000\n", 1)
            assert cursor() == held, (cursor(), held)
            assert game.count("motion ") == motions, "locked pointer still sent wl_pointer.motion"
            game.send("warp main 30 40")
            assert cursor() == held, ("warp moved a locked pointer", cursor(), held)

            # Losing keyboard focus releases it; a persistent lock returns
            # with focus while the pointer is still over the surface.
            focus("rediwm.other")
            game.expect_count("unlocked\n", 1)
            focus("rediwm.game")
            game.expect_count("locked\n", 2)
            # Shell panels keep seat focus but must free the cursor to be
            # usable: the first motion after the start menu opens escapes.
            action('open_start_menu')
            held = cursor()
            nudge(3, 3)
            game.expect_count("unlocked\n", 2)
            assert cursor() == (held[0] + 3, held[1] + 3), "start menu left the cursor locked"
            action('close_panel', {"panel": "start_menu"})
            time.sleep(.6)  # a closing menu still takes hits
            action('wait_for_frame', {})
            focus("rediwm.game")
            nudge(0, 0)
            game.expect_count("locked\n", 3)

            # Releasing a hinted lock puts the cursor where the client drew it.
            game.send("hint 30.5 40.25")
            game.send("unlock")
            x, y = cursor()
            assert abs(x - (ox + 30.5)) < 0.01 and abs(y - (oy + 40.25)) < 0.01, ((x, y), (ox, oy))
            nudge(5, 5)
            assert cursor() == (x + 5, y + 5), "cursor stayed locked after the lock was destroyed"
            print("PASS: lock freezes the cursor, focus/shell escapes, re-activation and cursor hint")

            # Oneshot constraints die on deactivation and never come back.
            game.send("lock oneshot")
            game.expect_count("locked\n", 4)
            focus("rediwm.other")
            game.expect_count("unlocked\n", 3)
            focus("rediwm.game")
            nudge(1, 1)
            game.expect_count("locked\n", 4)
            game.send("unlock")
            print("PASS: oneshot lock is not re-activated")

            def check_confinement(depth):
                ox, oy = origin()
                move(ox + 20, oy + 20)
                confined = game.count("confined\n")
                game.send("confine persistent 50 50 200 100")
                game.send("sync")
                assert game.count("confined\n") == confined, "confinement activated with the pointer outside its region"
                move(ox + 60, oy + 60)
                game.expect_count("confined\n", confined + 1)
                nudge(400, 400)
                mx, my = game.last_motion()
                assert 249 <= mx < 250 and 149 <= my < 150, (depth, mx, my)
                nudge(-400, -400)
                mx, my = game.last_motion()
                assert mx == 50 and my == 50, (depth, mx, my)
                game.send("unconfine")
                move(ox + 20, oy + 20)
                mx, my = game.last_motion()
                assert mx < 50 and my < 50, (depth, mx, my)

            check_confinement(0)
            # Window zoom changes surface units per layout pixel.
            action('key_press', {"key": "F9"})
            wait_for(lambda: window("rediwm.game")["zoom_percent"] == 70, "window did not zoom")
            time.sleep(.6)
            action('wait_for_frame', {})
            check_confinement(2)
            action('key_press', {"key": "F8"})
            time.sleep(.6)
            action('wait_for_frame', {})
            print("PASS: confinement clamps motion to its region at 100% and 70% window zoom")

            # An Always on Top window (a picture-in-picture) opening and moving
            # under the hidden, locked cursor must not take the pointer, the
            # keyboard or the lock; a pointer refresh (window zoom settling)
            # must not either. The usual escapes keep working.
            def input_state(): return req({'version': 1, 'command': 'get_input_state'})["InputState"]
            ox, oy = origin()
            move(ox + 20, oy + 20)
            locked, unlocked = game.count("locked\n"), game.count("unlocked\n")
            game.send("lock persistent")
            game.expect_count("locked\n", locked + 1)
            held = cursor()
            game_id = window("rediwm.game")["id"]
            pip = Peer("rediwm.pip")
            pip_id = window("rediwm.pip")["id"]
            assert window("rediwm.pip").get("is_always_on_top") is True, window("rediwm.pip")
            action('move_window_to', {"id": pip_id, "x": round(held[0]) - 40, "y": round(held[1]) - 40})
            time.sleep(.6)
            action('wait_for_frame', {})
            hit = req({"version": 1, "command": 'hit_test', "params": {"x": round(held[0]), "y": round(held[1])}})["HitTest"]
            assert hit.get("window_id") == pip_id, ("the PiP is not on top under the cursor", hit)
            action('set_window_zoom', {"id": pip_id, "percent": 85})  # settles with a pointer refresh
            time.sleep(.6)
            action('wait_for_frame', {})
            state = input_state()
            assert state["keyboard_focused_window_id"] == game_id, state
            assert state["pointer_focused_window_id"] == game_id, state
            game.send("sync")
            assert game.count("unlocked\n") == unlocked, "the PiP released the game's lock"
            nudge(9, 4)
            game.expect_count("relative 9.000 4.000 9.000 4.000\n", 1)
            assert cursor() == held, (cursor(), held)
            # Shell escape still frees the cursor; the client can still unlock.
            action('open_start_menu')
            nudge(3, 3)
            game.expect_count("unlocked\n", unlocked + 1)
            action('close_panel', {"panel": "start_menu"})
            time.sleep(.6)
            game.send("unlock")
            pip.process.terminate(); pip.process.wait(timeout=5)
            wait_for(lambda: window("rediwm.pip") is None, "PiP window did not go away")
            focus("rediwm.game")
            print("PASS: an Always on Top window under a locked cursor keeps focus, lock and relative motion with the game")

            # A client dying while locked must release the cursor.
            ox, oy = origin()
            move(ox + 20, oy + 20)
            locked = game.count("locked\n")
            game.send("lock persistent")
            game.expect_count("locked\n", locked + 1)
            game.process.kill(); game.process.wait(timeout=5)
            wait_for(lambda: window("rediwm.game") is None, "game window did not go away")
            before = cursor()
            nudge(10, 10)
            assert cursor() == (before[0] + 10, before[1] + 10), "cursor stayed locked after the client died"
            assert compositor.poll() is None
            print("PASS: client exit while locked")
        except BaseException:
            for path in tmp.glob("*.log"):
                print(f"{path.name}:\n{path.read_text(errors='replace')[-6000:]}")
            raise
        finally:
            for process in reversed(clients):
                if process.poll() is None:
                    process.terminate()
                    try: process.wait(timeout=5)
                    except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=5)
            if reader: reader.close()
            if sock: sock.close()
            compositor.terminate(); compositor.wait(timeout=5); log.close()


if __name__ == "__main__":
    run()
