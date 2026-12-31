#!/usr/bin/env python3
"""Clint's read-only night light, capture and camera state in an ordinary
session, against what two private simulated displays and a capture client of
its own really do. No host session, no real screen content."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from capture_fixture import build_client
from desktop_zoom import wait_for
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from wayland_test_socket import wayland_display_name
from wlr_protocols import compile_fixture

CONFIG = """[ipc]
automation = false
[compositor]
xwayland = false
[night_light]
enabled = true
schedule = "always"
temperature = 3400
[[outputs]]
name = "NATIVE-2"
night_light = false
"""


def refused(ipc, command):
    try:
        ipc.query(command)
    except IPCError as error:
        return str(error)
    raise AssertionError(f"{command} was answered")


def check_night_light(ipc, displays):
    config = Path(ipc.query("get_config_status")["config_path"])
    base = config.read_text()

    def rows():
        found = ipc.query("get_night_light")
        return found, {row["name"]: row for row in found["outputs"]}

    def becomes(first, second, **overall):
        def seen():
            now, by_name = rows()
            return ({key: now[key] for key in overall} == overall and
                    [(by_name[name]["status"], by_name[name]["temperature"], by_name[name]["night_light"]) for name in ("NATIVE-1", "NATIVE-2")] == [first, second])
        wait_for(seen, f"{first} {second} {overall}, not {rows()[0]}")

    def tables():
        return sum(event == "gamma" for event, _ in list(displays.events))

    becomes(("applied", 3400, True), ("neutral", 6500, False), enabled=True, schedule="always", phase="night",
            temperature=3400, clock_overridden=False)
    now, by_name = rows()
    assert now.get("next_change_unix") is None and set(by_name) == {"NATIVE-1", "NATIVE-2"}, now
    assert by_name["NATIVE-1"]["gamma_size"] == 256 and by_name["NATIVE-1"]["gamma"] == 1, now
    before = tables()
    assert before == 1, "only the first display has a table"
    for _ in range(5):
        rows()
    # This driver takes a table with a change of the mode only: not applied yet.
    config.write_text(base.replace("3400", "3000"))
    becomes(("pending", 3000, True), ("neutral", 6500, False), temperature=3000)
    config.write_text(base.replace("3400", "3400\n# again"))
    becomes(("applied", 3400, True), ("neutral", 6500, False), temperature=3400)
    assert tables() == before, "asking set a table"
    config.write_text(base.replace("enabled = true", "enabled = false"))
    becomes(("pending", 6500, True), ("neutral", 6500, False), enabled=False, phase="off", temperature=6500)
    config.write_text(base)
    becomes(("applied", 3400, True), ("neutral", 6500, False), enabled=True)
    config.write_text(base.replace("night_light = false", "night_light = false\nenabled = false"))
    wait_for(lambda: rows()[1]["NATIVE-2"]["status"] == "disabled", f"the second display is off: {rows()[0]}")
    assert rows()[1]["NATIVE-2"]["gamma_size"] == 0
    wait_for(lambda: rows()[1]["NATIVE-1"]["status"] == "applied", "the first display has its colors again")


def check_capture(ipc, tmp, env):
    """With the first display alone: the client takes no second one."""
    empty = {"supported": True, "active_sessions": 0, "sessions": []}

    def state():
        return {key: value for key, value in ipc.query("get_capture_state").items() if value is not None}

    assert state() == empty, state()
    with (tmp / "client.log").open("w") as output:
        client = subprocess.Popen([str(tmp / "client")], stdin=subprocess.PIPE, stdout=output, stderr=output, text=True, env=env)
    try:
        def tell(command):
            client.stdin.write(command + "\n")
            client.stdin.flush()

        window = wait_for(lambda: next((row for row in ipc.get_windows() if row["app_id"] == "rediwm.capture-fixture"), None), "the client maps")
        assert state() == empty, state()
        tell("capture")
        wait_for(lambda: state()["active_sessions"] == 1, "a capture of a display")
        session, = state()["sessions"]
        assert session.get("window_id") is None and session["output"] == "NATIVE-1", session
        indicator = wait_for(lambda: state().get("indicator"), "the taskbar shows it")
        bar, box = ipc.get_shell_state()["taskbars"][0]["box"], indicator["box"]
        assert indicator["output"] == "NATIVE-1" and box["width"] > 0 and box["height"] > 0, indicator
        assert bar["x"] <= box["x"] and box["x"] + box["width"] <= bar["x"] + bar["width"], (indicator, bar)
        assert bar["y"] <= box["y"] and box["y"] + box["height"] <= bar["y"] + bar["height"], (indicator, bar)
        tell("window_capture")
        wait_for(lambda: any(row.get("window_id") == window["id"] for row in state()["sessions"]), f"a capture of a window: {state()}")
        row = next(row for row in state()["sessions"] if row.get("window_id"))
        assert row.get("output") is None and set(row) <= {"output", "window_id"}, row
        assert state()["active_sessions"] == len(state()["sessions"]), state()
    finally:
        client.kill()
        client.wait()
    wait_for(lambda: state() == empty, "nothing is captured")


def run():
    with tempfile.TemporaryDirectory(prefix="clint-state-") as directory:
        tmp = Path(directory)
        build_client(tmp, shm_only=True)
        fixture = Path(tempfile.mkdtemp(prefix="state-lock-"))
        compositor, log = spawn_compositor(tmp, renderer="pixman", outputs="2", config_content=CONFIG, env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        try:
            env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp), WAYLAND_DISPLAY=wayland_display_name(tmp))
            with IPCClient(tmp, timeout=15) as ipc:
                queries = ("get_night_light", "get_capture_state", "get_camera")
                assert all(ipc.query("capabilities").count(name) == 1 for name in queries)
                # This two-output Classic layout has no camera range.
                camera = ipc.query("get_camera")
                assert camera == ipc.get_state()["camera"] == {"x": 0, "y": 0, "max_x": 0, "max_y": 0, "zoom_percent": 100}, camera
                check_night_light(ipc, compositor.fixture_displays)
                check_capture(ipc, tmp, env)

                compile_fixture(fixture)
                lock = subprocess.Popen([str(fixture / "fixture"), "lock"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                assert lock.stdout.readline() == "locked\n"
                assert [refused(ipc, name) for name in queries] == ["SessionLocked"] * 3
                lock.stdin.write("unlock\n")
                lock.stdin.flush()
                assert lock.wait(timeout=5) == 0
                assert ipc.query("get_night_light")["enabled"]
        except BaseException:
            log.flush()
            sys.stderr.write(Path(log.name).read_text()[-3000:])
            raise
        finally:
            shutil.rmtree(fixture)
            stop_process(compositor)
            log.close()
    print("PASS: night light, capture and camera state, read only")


if __name__ == "__main__":
    os.environ.setdefault("REDIWM_TEST_BACKEND", "clint")
    run()
