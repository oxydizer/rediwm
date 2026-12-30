#!/usr/bin/env python3
"""Clint's read-only wallpaper state in an ordinary session: the choice, the
file shown for it, loading and failure. Its own small pictures on a private
simulated display, no host session."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client, wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

CONFIG = '[ipc]\nautomation = false\n[compositor]\nxwayland = false\nwallpaper = "{}"\n'


def run():
    with tempfile.TemporaryDirectory(prefix="clint-wallpaper-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        own = tmp / "data/rediwm/wallpapers"
        own.mkdir(parents=True)

        def picture(path, size, color):
            Image.new("RGB", size, color).save(path)
            return str(path)

        default = picture(own / "default.png", (64, 40), "navy")
        named = picture(own / "named.png", (120, 80), "teal")
        chosen = picture(tmp / "chosen.png", (200, 100), "maroon")
        twin = str(shutil.copy(chosen, tmp / "twin.png"))
        broken = tmp / "broken.png"
        broken.write_bytes(b"no picture")
        absent = str(tmp / "absent.png")
        held, later = tmp / "held.png", tmp / "later.png"
        for path in (held, later):  # opening one waits for its other end
            os.mkfifo(path)
        compositor, log = spawn_compositor(tmp, renderer="pixman", config_content=CONFIG.format(chosen),
                                           env_extra={"REDIWM_IPC_AUTOMATION": "0", "XDG_DATA_HOME": str(tmp / "data")})
        fixture = Path(tempfile.mkdtemp(prefix="wallpaper-lock-"))
        try:
            with IPCClient(tmp, timeout=15) as ipc:
                state = lambda: ipc.query("get_wallpaper")
                config = Path(ipc.query("get_config_status")["config_path"])
                base = config.read_text()

                def choose(value):
                    config.write_text(base.replace(f'"{chosen}"', f'"{value}"'))

                def refused(command, params=None):
                    try:
                        ipc.action(command, params) if params else ipc.query(command)
                    except IPCError as error:
                        return str(error)
                    raise AssertionError(f"{command} was taken")

                def says(configured, resolved, displayed, size, failed=False):
                    want = {"configured": configured, "resolved_path": resolved, "displayed_path": displayed,
                            "loading": False, "failed": failed, "width": size[0], "height": size[1]}
                    seen = []

                    def settled():
                        seen.append(state())
                        # An older load never answers for the new choice.
                        if seen[-1]["configured"] == configured and seen[-1] != want:
                            assert seen[-1]["loading"] and seen[-1]["resolved_path"] is None, (seen[-1], want)
                        return seen[-1] == want

                    wait_for(settled, f"{want}, not {state()}")

                says(chosen, chosen, chosen, (200, 100))
                choose("named.png")
                says("named.png", named, named, (120, 80))
                # The same picture in another file is still another wallpaper.
                choose(chosen)
                says(chosen, chosen, chosen, (200, 100))
                choose(twin)
                says(twin, twin, twin, (200, 100))
                choose("")
                says("", default, default, (64, 40))
                # What cannot be shown: the default instead, and it says so.
                choose(absent)
                says(absent, absent, default, (64, 40), failed=True)
                choose(broken)
                says(str(broken), str(broken), default, (64, 40), failed=True)
                choose(chosen)
                says(chosen, chosen, chosen, (200, 100))
                # While it loads, the picture before stays, and says so.
                choose(held)
                wait_for(lambda: state()["configured"] == str(held), "the choice")
                waiting = {"configured": str(held), "resolved_path": None, "displayed_path": chosen, "loading": True,
                           "failed": False, "width": 200, "height": 100}
                time.sleep(0.2)
                assert state() == waiting, state()
                # Another choice meanwhile: the first one's end is not its own.
                choose(later)
                wait_for(lambda: state()["configured"] == str(later), "the next choice")
                waiting["configured"] = str(later)
                assert state() == waiting, state()
                held.open("wb").close()
                wait_for(lambda: state()["displayed_path"] == default, "the first one's default")
                waiting.update(displayed_path=default, width=64, height=40)
                time.sleep(0.2)
                assert state() == waiting, state()
                later.open("wb").close()
                says(str(later), str(later), default, (64, 40), failed=True)
                choose(chosen)
                says(chosen, chosen, chosen, (200, 100))
                # Several choices at once: only the last one counts.
                for value in ("named.png", absent, twin):
                    choose(value)
                    time.sleep(0.02)
                says(twin, twin, twin, (200, 100))
                # The file is gone, the picture shown is not.
                Path(twin).unlink()
                assert state()["displayed_path"] == twin and not state()["failed"]

                assert ipc.query("capabilities").count("get_wallpaper") == 1
                assert refused("set_wallpaper", {"path": named, "persist": False}) == "Unsupported"

                compile_fixture(fixture)
                env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
                lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                assert lock.stdout.readline() == "locked\n"
                assert refused("get_wallpaper") == "SessionLocked"
                lock.stdin.write("unlock\n")
                lock.stdin.flush()
                assert lock.wait(timeout=5) == 0
                assert state()["configured"] == twin
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(fixture)
            stop_process(compositor)
            log.close()
    print("PASS: wallpaper state, read only")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
