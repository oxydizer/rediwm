#!/usr/bin/env python3
"""text-input-v3 (what fcitx5 speaks) in RediTerm.

A real input-method peer composes into the terminal: the preedit is drawn at
the caret, the commit is typed into the PTY (never pasted), and a window switch
disables and re-activates the input method instead of silently dropping it.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import time

from PIL import Image, ImageChops

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from input_protocols import compile_client
from xwayland_support import wait_for

ENTER = 28
FG = (238, 221, 188)  # terminal_fg from the test theme below.


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-terminal-ime-") as directory:
        tmp = Path(directory)
        work = tmp / "work"
        work.mkdir()
        env = dict(
            HOME=directory,
            XDG_CONFIG_HOME=str(tmp / "config"),
            XDG_DATA_HOME=str(tmp / "data"),
            XDG_CACHE_HOME=str(tmp / "cache"),
            XDG_STATE_HOME=str(tmp / "state"),
            DBUS_SESSION_BUS_ADDRESS="",
            DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus",
            XDG_RUNTIME_DIR=directory,
            WLR_RENDERER_ALLOW_SOFTWARE="1",
            PATH="/usr/local/bin:/usr/bin:/bin",
            LANG="C",
            LC_ALL="C",
        )
        env.pop("WAYLAND_DISPLAY", None)
        compositor, log = spawn_compositor(
            tmp,
            env_extra=env,
            config_content='[compositor]\nxwayland = false\n[animations]\nenabled = false\n'
                           '[theme]\nterminal_fg = "#eeddbc"\nterminal_bg = "#28192a"\n'
                           'terminal_cursor = "#fccb96"\n',
            binary=os.environ.get("REDIWM_TEST_BINARY"),
        )
        clients = []
        try:
            compile_client(tmp)
            wait_for(lambda: next(tmp.glob("rediwm-*.sock"), None), "the compositor IPC socket did not appear")
            display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
            app_env = dict(env, WAYLAND_DISPLAY=display, REDIWM_CONFIG=str(tmp / "rediwm-config.toml"))
            app_env.pop("REDIWM_SOCKET", None)

            ime_log = tmp / "ime.log"
            ime_out = ime_log.open("w")
            ime = subprocess.Popen([str(tmp / "protocol-client"), "ime"], env=app_env,
                                   stdin=subprocess.PIPE, stdout=ime_out, stderr=ime_out, text=True)
            clients.append(ime)
            ime_out.close()
            wait_for(lambda: "ready\n" in ime_log.read_text(), "the IME peer did not start")

            def ime_text():
                return ime_log.read_text()

            def ime_send(command):
                before = ime_text().count("ack " + command)
                ime.stdin.write(command + "\n")
                ime.stdin.flush()
                wait_for(lambda: ime_text().count("ack " + command) > before,
                         "the IME peer did not acknowledge " + command.split(" ", 1)[0])

            def ime_events(name):
                return sum(1 for line in ime_text().splitlines() if line == name or line.startswith(name + " "))

            ime_send("method")

            with IPCClient(tmp, timeout=20) as ipc:
                binary = os.environ.get("REDIWM_TEST_TERMINAL", str(ROOT / "zig-out/bin/rediwm-terminal"))
                app_log = (tmp / "rediwm-terminal.log").open("w")
                app = subprocess.Popen([binary, "-e", "sh", "-c", "cat > out.txt"], env=app_env, cwd=work,
                                       stdout=app_log, stderr=app_log)
                app_log.close()
                clients.append(app)

                def windows():
                    return [w for w in ipc.get_windows() if w["app_id"] == "rediwm-terminal"]

                win = wait_for(lambda: windows() and windows()[0], "RediTerm did not map")
                ipc.focus_window(win["id"])
                ipc.wait_for("window_geometry_settled", window_id=win["id"])

                # The terminal advertises multiline terminal content (hint 0x200,
                # purpose terminal = 13) and the compositor activates the input
                # method. Without a text-input-v3 client no activate arrives.
                wait_for(lambda: ime_events("activate") > 0, "the input method was not activated")
                wait_for(lambda: "content 512 13" in ime_text(),
                         "RediTerm did not advertise terminal text: " + ime_text()[-800:])

                def shot(name):
                    path = tmp / name
                    ipc.wait_for_frame()
                    ipc.screenshot(path=str(path), window_id=win["id"])
                    return path

                empty = shot("empty.png")
                ime_send("preedit-text abc")
                time.sleep(.3)
                composed = shot("preedit.png")
                titlebar = ipc.get_window_debug(win["id"])["titlebar_height"]
                with Image.open(empty) as before, Image.open(composed) as after:
                    a = before.convert("RGB")
                    b = after.convert("RGB")
                    assert a.size == b.size
                    a = a.crop((0, titlebar, a.width, a.height))
                    b = b.crop((0, titlebar, b.width, b.height))
                    changed = sum(count for count, rgb in ImageChops.difference(a, b).getcolors(a.width * a.height) if rgb != (0, 0, 0))
                    fg = sum(count for count, rgb in b.getcolors(b.width * b.height) if rgb == FG)
                assert 16 < changed < (a.width * a.height) // 2, changed
                assert fg > 0, "the preedit was not drawn in the terminal foreground"

                # The commit is typed into the PTY, not pasted: the shell's `cat`
                # receives the line only after Enter.
                ime_send("commit-text 你好")
                time.sleep(.2)
                ipc.key_down_up(ENTER)
                wait_for(lambda: (work / "out.txt").exists() and
                         (work / "out.txt").read_text() == "你好\n",
                         "the IME commit did not reach the PTY: " +
                         ((work / "out.txt").read_text() if (work / "out.txt").exists() else "<missing>"))
                print("PASS: text-input-v3 preedit and commit in RediTerm")

                # Losing keyboard focus disables the input; regaining it must
                # activate the input method again (enable belongs to enter).
                activations = ime_events("activate")
                deactivations = ime_events("deactivate")
                advertised = ime_text().count("content 512 13")
                calculator_log = (tmp / "rediwm-calculator.log").open("w")
                calculator = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-calculator")], env=app_env,
                                              stdout=calculator_log, stderr=calculator_log)
                calculator_log.close()
                clients.append(calculator)
                other = wait_for(lambda: next((w for w in ipc.get_windows()
                                               if w["app_id"] == "rediwm-calculator"), None),
                                 "the calculator did not map")
                ipc.focus_window(other["id"])
                wait_for(lambda: ime_events("deactivate") > deactivations,
                         "the input method was not deactivated")
                ipc.focus_window(win["id"])
                wait_for(lambda: ime_events("activate") > activations,
                         "the input method was not re-activated after focus returned")
                wait_for(lambda: ime_text().count("content 512 13") > advertised,
                         "the terminal was not advertised again")
                ime_send("commit-text 世界")
                time.sleep(.2)
                ipc.key_down_up(ENTER)
                wait_for(lambda: (work / "out.txt").read_text() == "你好\n世界\n",
                         "the commit after refocus did not reach the PTY")
                print("PASS: the input method is re-activated after a window switch")

                ipc.close_window(win["id"])
                ipc.wait_for("window_closed", window_id=win["id"])
                assert app.wait(timeout=5) == 0
        except Exception:
            for path in (tmp / "ime.log", tmp / "rediwm-terminal.log", tmp / "compositor.log"):
                if path.exists():
                    print(path.name + ":\n" + path.read_text()[-4000:])
            raise
        finally:
            for process in reversed(clients):
                if process.poll() is None:
                    stop_process(process)
            stop_process(compositor)
            log.close()
            for path in (tmp / "compositor.log", tmp / "rediwm-terminal.log", tmp / "ime.log"):
                if path.exists():
                    errors = path.read_text()
                    assert "panic" not in errors and "error(gpa)" not in errors, errors[-6000:]


if __name__ == "__main__":
    os.umask(0o077)
    run()
