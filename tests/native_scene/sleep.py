"""Private login-manager tests. No real login bus, GPU, input device or suspend."""
import json
import select
import socket
import struct
import time

from ipc_client import stop_process
from power import FAKE_POWER_TOOL, FakeLines, start_fake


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
    with open(env["REDIWM_CONFIG"], "a") as config:
        config.write(f'[compositor]\nlock_on_suspend = {"true" if scenario == "sleep" else "false"}\n'
                     '[theme]\nlock_bg = "#183756"\n')
    if scenario == "poweroff":
        # A login the supervisor could not verify, for example since its entry
        # has another name. The tools come first in the path, so that nothing
        # here can reach the real ones.
        del driver_env["REDIWM_LOGIN_SESSION"]
        tools = root / "tools"
        tools.mkdir()
        for name in ("systemctl", "loginctl"):
            command = tools / name
            command.write_text("#!/usr/bin/python3\n" + FAKE_POWER_TOOL)
            command.chmod(0o755)
        driver_env.update(PATH=f"{tools}:{env['PATH']}", FAKE_POWER_TOOL_DIR=str(root))
        with open(env["REDIWM_CONFIG"], "a") as config:
            config.write('[keybinds]\n"F12" = "toggle_power_menu"\n')
    return FakeLines(mock), reports


def check_poweroff(display, lines, source, root):
    """The buttons of the power menu, in a login that is not the primary one."""
    def send(kind, *values):
        source.sendall(struct.pack("=iii", ord(kind), *values))

    def settle():
        time.sleep(.3)
        display.drain_heads()

    def choose(y):
        send("k", 88, 1)
        send("k", 88, 0)
        assert {lines.next()["method"] for _ in range(3)} == {"CanPowerOff", "CanReboot", "CanSuspend"}
        settle()
        # The display is narrow: the buttons are below each other.
        send("p", 160, y)
        send("b", 0x110, 1)
        send("b", 0x110, 0)
        settle()

    calls = lambda: [json.loads(line) for file in root.glob("*-calls.jsonl") for line in file.read_text().splitlines()]
    display.drain_heads()
    send("a", 0, 0)
    settle()
    for y, action in ((127, "reboot"), (201, "poweroff")):
        before = calls()
        choose(y)
        deadline = time.monotonic() + 5
        while calls() == before and time.monotonic() < deadline:
            settle()
        assert calls() == [*before, [action]], (action, calls())
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    print("Native power menu passed: Restart and Power Off reach the login manager's tool")


def check(display, scenario, lines, reports, source, root):
    display.event("enabled")  # second controller
    if scenario == "poweroff":
        return check_poweroff(display, lines, source, root)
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
