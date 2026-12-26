"""Private login-manager tests. No real login bus, GPU, input device or suspend."""
import os
import select
import socket
import time
from pathlib import Path

from ipc_client import stop_process
from power import FakeLines, start_fake


def prepare(root, launch, env, driver_env, stack, descriptors, scenario):
    # Both ends address the same private daemon. Do not pass an inherited
    # system or user bus into the fake service or the managed desktop.
    address = f"unix:path={root}/login-bus"
    daemon = launch(["dbus-daemon", "--session", "--nofork", "--nopidfile",
                     f"--address={address}", "--print-address=1"], env=env)
    assert select.select([daemon.stdout], [], [], 5)[0] and daemon.stdout.readline().startswith(address)
    driver_env.update(DBUS_SYSTEM_BUS_ADDRESS=address, REDIWM_LOGIN_SESSION="1")
    mock = start_fake(dict(env, DBUS_SESSION_BUS_ADDRESS=address))
    stack.callback(stop_process, mock)
    reports, endpoint = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    stack.enter_context(reports)
    stack.enter_context(endpoint)
    reports.settimeout(5)
    descriptors.append(endpoint.fileno())
    # Lock reports are sent only over a supervised session. Use the same
    # private parent socket and explicit target as rediwm-native-session.
    driver_env.update(REDIWM_SESSION_FD=str(endpoint.fileno()),
                      REDIWM_NATIVE_CARD="/dev/dri/by-path/fixture-only-card")
    driver_env.pop("WAYLAND_DISPLAY")
    wallpaper = Path(__file__).resolve().parents[2] / "assets/wallpapers/wallpaper-gold.png"
    with open(env["REDIWM_CONFIG"], "a") as config:
        config.write('[compositor]\n')
        if scenario == "startup":
            config.write(f'wallpaper = "{wallpaper}"\n')
        config.write(f'lock_on_suspend = {"true" if scenario == "sleep" else "false"}\n'
                     '[theme]\nlock_bg = "#183756"\n')
    return FakeLines(mock), reports


def check(display, scenario, lines, reports):
    display.event("enabled")  # second controller
    inhibit = {"method": "Inhibit", "what": "sleep", "mode": "delay"}
    if scenario == "sleep":
        assert lines.next() == inhibit
    assert lines.next() == {"method": "GetSession", "id": "1"}
    assert lines.next() == {"method": "SetLockedHint", "locked": False}

    display.drain_heads()
    session = dict(path="/org/freedesktop/login1/session/_31", interface="org.freedesktop.login1.Session")
    lines.signal("Lock", None, path="/org/freedesktop/login1/session/_32", interface=session["interface"])
    assert not select.select([reports], [], [], .1)[0], "another login locked the desktop"
    if scenario == "sleep":
        lines.signal("PrepareForSleep", True)
    else:
        lines.signal("Lock", None, **session)
    assert reports.recv(32) == b"locked"
    assert lines.next() == {"method": "SetLockedHint", "locked": True}
    left, right = display.event("queued"), display.event("queued")
    assert display.pixel(left, 0, 0) == 0xff183756
    assert display.pixel(right, 0, 0) == 0xff000000
    display.complete(1)
    assert not lines.pending and not select.select([lines.fake.stdout], [], [], .15)[0], "released before both flips"
    display.complete(0)
    if scenario == "sleep":
        assert lines.next(timeout=1) == {"inhibitor_released": True}
        lines.signal("PrepareForSleep", False)
        assert lines.next() == inhibit
    lines.signal("Unlock", None, **session)
    assert not select.select([reports], [], [], .15)[0], "remote Unlock released the local guard"
    display.drain_heads()
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    assert {display.event("disabled"), display.event("disabled")} == {0, 1}
    assert display.event("released") == 0
    print(f"Native {scenario} passed: session isolation, LockedHint, dual-head coverage and ignored Unlock")


def startup_steps(log):
    """What the session log says, as (step, ms since the sign-in)."""
    lines = [line.split("clint-startup ")[1].split() for line in log.read_text().splitlines() if "clint-startup " in line]
    return [(step, int(login.removeprefix("login_ms="))) for step, _, login in lines]


def check_startup(display, commands, reports, log, told):
    """The greeter is in front until this session asks rediwm-dm for its VT."""
    from supervised import acknowledge

    def reached(step):
        deadline = time.monotonic() + 10
        while step not in dict(startup_steps(log)):
            assert time.monotonic() < deadline and display.server.poll() is None, (step, log.read_text()[-2000:])
            time.sleep(.02)

    def message(timeout):
        return os.read(told, 8) if select.select([told], [], [], timeout)[0] else b""

    assert message(6) == b"V", "asked for its VT"
    reached("seat_open")
    assert not message(.3), "no first frame while the greeter is in front"
    assert [step for step, _ in startup_steps(log)] == ["seat_open"], "nothing is drawn before the seat is active"
    commands.sendall(b"e")
    display.event("enabled")
    assert message(6) == b"R", "the first frame is on screen"
    acknowledge(display.server, reports)
    display.drain_heads()
    reached("wallpaper")
    display.drain_heads()
    # Back from another session: not a login, so nothing is counted again.
    commands.sendall(b"d")
    assert commands.recv(32) == b"paused"
    commands.sendall(b"e")
    assert not message(.3), "told rediwm-dm twice"
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    steps, times = zip(*startup_steps(log))
    assert sorted(steps) == sorted(["seat_open", "seat_active", "first_frame", "session_ready", "wallpaper"]), steps
    assert steps[:3] == ("seat_open", "seat_active", "first_frame") and list(times) == sorted(times) and times[0] >= 500
    print("Native startup passed: each step of a login once, in order")
