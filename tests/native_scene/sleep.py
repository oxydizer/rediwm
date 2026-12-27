"""Private login-manager tests. No real login bus, GPU, input device or suspend."""
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import sys
import time

from ipc_client import stop_process
from power import FAKE_POWER_TOOL, FakeLines, start_fake


def power_tools(root):
    """The only directory in Clint's path: no real power tool can be found."""
    tools = root / "tools"
    tools.mkdir()
    for name in ("systemctl", "loginctl"):
        command = tools / name
        command.write_text(f"#!{Path(sys.executable).resolve()}\n" + FAKE_POWER_TOOL)
        command.chmod(0o755)
        # It has to run, and be the one that is found, before Clint starts.
        assert shutil.which(name, path=str(tools)) == str(command)
        subprocess.run([name, "custody"], env=dict(PATH=str(tools), FAKE_POWER_TOOL_DIR=str(root)), check=True, timeout=10)
        calls = root / f"{name}-calls.jsonl"
        assert json.loads(calls.read_text()) == ["custody"]
        calls.unlink()
    for name in ("shutdown", "poweroff", "reboot", "halt", "init", "busctl", "gdbus"):
        assert shutil.which(name, path=str(tools)) is None
    return tools


def prepare(root, launch, env, driver_env, stack, descriptors, scenario):
    # Both ends address the same private daemon. Do not pass an inherited
    # system or user bus into the fake service or the managed desktop.
    address = f"unix:path={root}/bus"
    # Its own configuration: no file of the system, and no service to start.
    bus = root / "bus.conf"
    bus.write_text("""<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>%s</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own="*"/>
  </policy>
</busconfig>
""" % address)
    daemon = launch(["dbus-daemon", f"--config-file={bus}", "--nofork", "--nopidfile", "--print-address=1"], env=env)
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
    if scenario in ("poweroff", "unproven"):
        # The fixture has no REDIWM_SESSION_PRIMARY: another graphical session
        # of the user is the primary login. Or the supervisor could not verify
        # this one at all.
        if scenario == "unproven":
            del driver_env["REDIWM_LOGIN_SESSION"]
        driver_env.update(PATH=str(power_tools(root)), FAKE_POWER_TOOL_DIR=str(root))
        with open(env["REDIWM_CONFIG"], "a") as config:
            config.write('[keybinds]\n"F12" = "toggle_power_menu"\n')
    return FakeLines(mock), reports


def check_poweroff(display, lines, source, root, commands, verified):
    """Restart and Power Off work in a verified login that is not the primary
    one. In one that is not verified, Clint does not even ask."""
    def send(kind, *values):
        source.sendall(struct.pack("=iii", ord(kind), *values))

    def settle():
        time.sleep(.3)
        display.drain_heads()

    def choose(y):
        send("k", 88, 1)
        send("k", 88, 0)
        if verified:
            assert {lines.next()["method"] for _ in range(3)} == {"CanPowerOff", "CanReboot", "CanSuspend"}
        settle()
        # The display is narrow: the buttons are below each other.
        send("p", 160, y)
        send("b", 0x110, 1)
        send("b", 0x110, 0)
        settle()

    calls = lambda: [json.loads(line) for file in root.glob("*-calls.jsonl") for line in file.read_text().splitlines()]
    if verified:
        assert lines.next() == {"method": "GetSession", "id": "1"}
        assert lines.next() == {"method": "SetLockedHint", "locked": False}
    display.drain_heads()
    send("a", 0, 0)
    settle()
    for y, action in ((127, "reboot"), (201, "poweroff")):
        before = calls()
        choose(y)
        if not verified:
            time.sleep(1)
            assert not calls() and not select.select([lines.fake.stdout], [], [], 0)[0], calls()
            send("k", 1, 1)
            send("k", 1, 0)
            settle()
            continue
        deadline = time.monotonic() + 5
        while calls() == before and time.monotonic() < deadline:
            settle()
        assert calls() == [*before, [action]], (action, calls())
    if verified:
        # Another session comes to the front with the menu open.
        before = calls()
        send("k", 88, 1)
        send("k", 88, 0)
        settle()
        while select.select([lines.fake.stdout], [], [], .1)[0]:
            lines.next()
        commands.sendall(b"d")
        assert commands.recv(32) == b"paused"
        for _ in range(3):
            assert display.control.recv(128).decode().split()[0] in ("disabled", "released")
        time.sleep(.5)
        assert calls() == before, "a power action while another session was in front"
        commands.sendall(b"e")
        display.event("enabled")
        display.event("enabled")
        send("a", 0, 0)
        send("k", 1, 1)
        send("k", 1, 0)
        settle()
        while select.select([lines.fake.stdout], [], [], .1)[0]:
            lines.next()
        choose(127)
        deadline = time.monotonic() + 5
        while calls() == before and time.monotonic() < deadline:
            settle()
        assert calls() == [*before, ["reboot"]], calls()
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    print("Native power menu passed: " + ("Restart and Power Off reach the login manager's tool" if verified else "nothing in a login that is not verified"))


def check(display, scenario, lines, reports, source, root, commands):
    display.event("enabled")  # second controller
    if scenario in ("poweroff", "unproven"):
        return check_poweroff(display, lines, source, root, commands, scenario == "poweroff")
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
