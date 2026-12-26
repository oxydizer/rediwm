"""Private login-manager tests. No real login bus, GPU, input device or suspend."""
import json
from pathlib import Path
import select
import socket
import sys
import time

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
    with open(env["REDIWM_CONFIG"], "a") as config:
        config.write(f'[compositor]\nlock_on_suspend = {"true" if scenario == "sleep" else "false"}\n'
                     '[theme]\nlock_bg = "#183756"\n')
    if scenario == "deaf":
        # A session bus that does not say who leaves.
        folder = root / "deaf"
        folder.mkdir()
        (folder / "bus.conf").write_text(f"""<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>unix:path={root}/deaf/bus</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/>
<deny send_interface="org.freedesktop.DBus" send_member="AddMatch"/></policy></busconfig>""")
        other = launch(["dbus-daemon", f"--config-file={folder}/bus.conf", "--nofork", "--nopidfile", "--print-address=1"], env=env)
        assert select.select([other.stdout], [], [], 5)[0] and other.stdout.readline()
        driver_env.update(REDIWM_SESSION_PRIMARY="1", DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/deaf/bus")
    if scenario == "awake":
        # A verified login, whose apps are on the same private bus.
        driver_env.update(REDIWM_SESSION_PRIMARY="1", DBUS_SESSION_BUS_ADDRESS=address)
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


SAVER = r"""
import json, sys
from gi.repository import Gio, GLib
address, name = sys.argv[1], "org.freedesktop.ScreenSaver"
flags = Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION
apps = {}
for line in sys.stdin:
    app, member, path, signature, arguments = json.loads(line)
    if member == "leave":
        apps.pop(app).close_sync(None)
        reply = ()
    else:
        if app not in apps:
            apps[app] = Gio.DBusConnection.new_for_address_sync(address, flags, None, None)
        bus = "org.freedesktop.DBus"
        ask = lambda method, sig, args: apps[app].call_sync(bus, "/org/freedesktop/DBus", bus, method, GLib.Variant(sig, args), None, Gio.DBusCallFlags.NONE, 3000, None).unpack()
        if member == "take":
            print(json.dumps(ask("RequestName", "(su)", (name, 6))), flush=True)
            continue
        if member == "owner":
            print(json.dumps(ask("GetNameOwner", "(s)", (name,))), flush=True)
            continue
        if member == "everyone":
            print(json.dumps([n for n in apps[app].call_sync(bus, "/org/freedesktop/DBus", bus, "ListNames", None, None, Gio.DBusCallFlags.NONE, 3000, None).unpack()[0]
                              if n[0] == ":" and n != apps[app].get_unique_name()]), flush=True)
            continue
        to, _, member = member.rpartition(" ")
        value = GLib.Variant(signature, tuple(arguments)) if signature else None
        try:
            reply = apps[app].call_sync(to or name, path, name, member, value, None, Gio.DBusCallFlags.NONE, 3000, None).unpack()
        except GLib.Error as error:
            reply = error.message
    print(json.dumps(reply), flush=True)
"""


def check_awake(display, launch, env, child, address):
    """Apps keep the session awake over the session bus."""
    from idle import build_client
    from seat import Observer
    folder = Path(env["HOME"]) / "idle"
    folder.mkdir()
    build_client(folder)
    watcher = Observer(launch([folder / "client"], env=dict(env, WAYLAND_DISPLAY=child)))
    apps = launch([sys.executable, "-c", SAVER, address], env=env)

    def draw():
        while select.select([display.control], [], [], .05)[0]:
            display.complete((display.event("queued") - 1) // 2)

    def expect(line):
        deadline = time.monotonic() + 5
        while not watcher.pending and not select.select([watcher.process.stdout], [], [], 0)[0]:
            assert time.monotonic() < deadline, line
            draw()
        watcher.expect(line)

    def command(action, reply):
        watcher.process.stdin.write(action + "\n")
        watcher.process.stdin.flush()
        expect(reply)

    def quiet():
        draw()
        assert not watcher.pending and not select.select([watcher.process.stdout], [], [], .5)[0], watcher.events

    def ask(app, member, signature=None, *arguments, path="/org/freedesktop/ScreenSaver"):
        apps.stdin.write(json.dumps([app, member, path, signature, arguments]) + "\n")
        apps.stdin.flush()
        assert select.select([apps.stdout], [], [], 5)[0], member
        return json.loads(apps.stdout.readline())

    expect("ready")
    command("watch 100", "watching")
    expect("idled")
    # The name appears a moment after the start.
    deadline = time.monotonic() + 5
    while ask("game", "GetActive") != [False]:
        assert time.monotonic() < deadline, "the name has no owner"
        time.sleep(.05)
    cookie, = ask("game", "Inhibit", "(ss)", "a game", "a gamepad is no input")
    assert cookie
    expect("resumed")
    quiet()
    # Someone else's cookie does nothing. Two apps, and the last one counts.
    assert ask("video", "UnInhibit", "(u)", cookie) == []
    quiet()
    assert ask("video", "Inhibit", "(ss)", "a video", "", path="/ScreenSaver")[0] not in (0, cookie)
    assert ask("game", "UnInhibit", "(u)", cookie) == []
    quiet()
    # It leaves, or crashes, without a word.
    ask("video", "leave")
    expect("idled")
    assert ask("game", "SimulateUserActivity") == []
    expect("resumed")
    expect("idled")
    # One app cannot ask without end.
    assert all(ask("game", "Inhibit", "(ss)", "a", "b") for _ in range(256))
    assert "Too many" in ask("game", "Inhibit", "(ss)", "a", "b")
    # Another program takes the name over: nobody can take back what they asked
    # for here, so it is void. A call to the old address changes nothing.
    old, = ask("game", "owner")
    expect("resumed")
    assert ask("other", "take") == [1]
    expect("idled")
    answer = ask("game", old + " Inhibit", "(ss)", "a", "b")
    assert "Not the screen saver" in answer, answer
    quiet()
    watcher.process.terminate()
    display.server.terminate()
    while display.server.poll() is None:
        if select.select([display.control], [], [], .1)[0]:
            display.control.recv(128)
    assert display.server.wait() == 0
    print("Native keep-awake passed: two apps, someone else's cookie, a client that leaves, activity, the limit and a lost name")


def check_deaf(display, launch, env, address):
    """Without news of departing clients, Clint does not take requests."""
    apps = launch([sys.executable, "-c", SAVER, address], env=env)

    def ask(member, *rest):
        apps.stdin.write(json.dumps(["game", member, "/org/freedesktop/ScreenSaver", *(rest or (None, []))]) + "\n")
        apps.stdin.flush()
        assert select.select([apps.stdout], [], [], 5)[0], member
        return json.loads(apps.stdout.readline())

    time.sleep(1)
    everyone = ask("everyone")
    assert everyone, "Clint is not on the bus"
    answers = [ask(name + " Inhibit", "(ss)", ["a", "b"]) for name in everyone]
    assert any("Not the screen saver" in answer for answer in answers) and not any(isinstance(answer, list) for answer in answers), answers
    assert isinstance(ask("Inhibit", "(ss)", ["a", "b"]), str), "the name has an owner"
    display.drain_heads()
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    print("Native keep-awake passed: nothing is promised without news of departing clients")
