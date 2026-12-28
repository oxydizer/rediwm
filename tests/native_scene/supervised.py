"""Crash only the compositor launched by the private nested supervisor."""
import json
import os
import signal
from desktop_zoom import wait_for
from fixture_placement import place
from seat import Observer


def acknowledge(server, reports):
    ready = json.loads(reports.recv(16384))
    child = f"native-session-{server.pid}"
    assert ready["WAYLAND_DISPLAY"] == child, ready
    reports.sendall(b"ready")
    return child


def ready_socket(process, root, state, pid=None):
    log = state / "rediwm-native/session.log"
    messages = log.read_text() if log.exists() else ""
    assert process.poll() is None, messages[-1200:]
    for line in reversed(messages.splitlines()):
        if "native session ready on " not in line:
            continue
        name = line.split()[-1]
        if pid is not None and name != f"native-session-{pid}":
            continue
        if name.startswith("native-session-") and (root / name).is_socket():
            return name


def exercise(root, launch, desktop, parent, ipc, app, out):
    supervisor = desktop.with_name("rediwm-native-session")
    config = root / "native-session.toml"
    config.write_text('[theme]\nlock_bg = "#142b55"\n[keybinds]\n"ctrl+alt+l" = "lock_screen"\n')
    with config.open("a") as settings:
        place(settings, "sample", 40, 40)
    state = root / "private-session"
    process = launch([supervisor, parent], REDIWM_CONFIG=str(config), XDG_STATE_HOME=str(state),
                     DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-user-bus")
    log = state / "rediwm-native/session.log"

    def generation(previous=None):
        def ready():
            for window in ipc.get_windows():
                if window["app_id"] != app or window["id"] == previous:
                    continue
                name = ready_socket(process, root, state, window["pid"])
                if name:
                    return window, name
        window, name = wait_for(ready, "supervisor never acknowledged the native desktop", timeout=12)
        ipc.wait_for("window_geometry_settled", window_id=window["id"])
        return window, name

    def pixel(window):
        # Compare the same content location as the inset SHM client.
        area = ipc.get_window_debug(window["id"])["client_box"]
        ipc.wait_for_frame()
        return ipc.sample_pixels(area["x"] + 40, area["y"] + 40)["pixels"][0]

    try:
        first, socket = generation()
        client = Observer(launch([out / "client", "inset"], WAYLAND_DISPLAY=socket))
        client.expect("mapped")
        wait_for(lambda: pixel(first) == 0xffff0000, "initial application did not paint")
        ipc.key(29, True)
        ipc.key(56, True)
        ipc.key_down_up(38)
        ipc.key(56, False)
        ipc.key(29, False)
        wait_for(lambda: pixel(first) == 0xff142b55, "local lock did not cover the application")
        # Pin the PID identified by both the private parent and the
        # supervisor's acknowledged socket. Recheck it before termination.
        handle = os.pidfd_open(first["pid"])
        try:
            assert first["pid"] > 1 and process.poll() is None and (root / socket).is_socket()
            assert any(item["id"] == first["id"] and item["pid"] == first["pid"]
                       for item in ipc.get_windows())
            signal.pidfd_send_signal(handle, signal.SIGABRT)
        finally:
            os.close(handle)
        second, recovered = generation(first["id"])
        assert second["pid"] != first["pid"] and socket != recovered
        assert pixel(second) == 0xff142b55
        covered = Observer(launch([out / "client", "inset"], WAYLAND_DISPLAY=recovered))
        covered.expect("mapped")
        assert pixel(second) == 0xff142b55, "a new client covered the recovery guard"
        ipc.close_window(second["id"])
        assert process.wait(timeout=10) == 0
        assert log.read_text().count("after compositor crash") == 1
        assert not (root / recovered).exists()
    except Exception:
        if log.exists():
            print(log.read_text()[-1600:])
        raise
    print("Native supervisor passed: readiness, locked crash, guarded restart, new socket and teardown")
