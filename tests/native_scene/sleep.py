"""Private login-manager tests. No real login bus, GPU, input device or suspend."""
import json
from pathlib import Path
import select
import socket
import struct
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
        config.write(f'[compositor]\nlock_on_suspend = {"true" if scenario in ("sleep", "dark") else "false"}\n'
                     '[theme]\nlock_bg = "#183756"\n')
    if scenario in ("awake", "dark"):
        # A verified login, whose apps are on the same private bus.
        driver_env.update(REDIWM_SESSION_PRIMARY="1", DBUS_SESSION_BUS_ADDRESS=address)
    if scenario in ("dark", "record"):
        with open(env["REDIWM_CONFIG"], "a") as config:
            config.write('[idle]\nblank_after_seconds = 1\n[keybinds]\n"F9" = "lock_screen"\n')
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
        value = GLib.Variant(signature, tuple(arguments)) if signature else None
        try:
            reply = apps[app].call_sync(name, path, name, member, value, None, Gio.DBusCallFlags.NONE, 3000, None).unpack()
        except GLib.Error as error:
            reply = error.message
    print(json.dumps(reply), flush=True)
"""


class Apps:
    """Connections to the session bus, one for each app."""

    def __init__(self, launch, env, address):
        self.process = launch([sys.executable, "-c", SAVER, address], env=env)

    def ask(self, app, member, signature=None, *arguments, path="/org/freedesktop/ScreenSaver"):
        self.process.stdin.write(json.dumps([app, member, path, signature, arguments]) + "\n")
        self.process.stdin.flush()
        assert select.select([self.process.stdout], [], [], 5)[0], member
        return json.loads(self.process.stdout.readline())

    def wait_for_name(self):
        """It appears a moment after the start."""
        deadline = time.monotonic() + 5
        while self.ask("game", "GetActive") not in ([False], [True]):
            assert time.monotonic() < deadline, "the name has no owner"
            time.sleep(.05)


def check_awake(display, launch, env, child, address):
    """Apps keep the session awake over the session bus."""
    from idle import build_client
    from seat import Observer
    folder = Path(env["HOME"]) / "idle"
    folder.mkdir()
    build_client(folder)
    watcher = Observer(launch([folder / "client"], env=dict(env, WAYLAND_DISPLAY=child)))
    apps = Apps(launch, env, address)
    ask = apps.ask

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

    expect("ready")
    command("watch 100", "watching")
    expect("idled")
    apps.wait_for_name()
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
    ask("game", "leave")
    watcher.process.terminate()
    display.server.terminate()
    while display.server.poll() is None:
        if select.select([display.control], [], [], .1)[0]:
            display.control.recv(128)
    assert display.server.wait() == 0
    print("Native keep-awake passed: two apps, someone else's cookie, a client that leaves, activity and the limit")


def check_dark(display, launch, env, reports, lines, source, commands, monitor, address):
    """The displays go off without input, and come back for it."""
    F9 = 67

    def key(code, pressed):
        source.sendall(struct.pack("=iii", ord("k"), code, pressed))

    def events(seconds):
        """What the display driver was asked, until it is quiet for so long."""
        seen = []
        while select.select([display.control], [], [], seconds)[0]:
            action, value = display.control.recv(128).decode().split()
            if action == "queued":
                display.complete((int(value) - 1) // 2)
            else:
                seen.append((action, int(value)))
        return seen

    def dark(began):
        assert events(1.6) == [("disabled", 0), ("disabled", 1)]
        assert time.monotonic() - began > 1

    def attach():
        """The input devices, for a seat that was just opened."""
        source.sendall(struct.pack("=iii", ord("a"), 0, 0))

    def lit():
        """Every display looked for afresh. Gives the first picture."""
        seen = events(.3)
        attach()
        assert [action for action, _ in seen] == ["released", "enabled", "enabled"], seen
        return [display.pixel(handle, 0, 0) for _, handle in seen[1:]]

    display.event("enabled")
    attach()
    apps = Apps(launch, env, address)
    apps.wait_for_name()
    # An app keeps them on; they get their full time after it.
    cookie, = apps.ask("game", "Inhibit", "(ss)", "a game", "")
    assert events(1.6) == []
    began = time.monotonic()
    apps.ask("game", "UnInhibit", "(u)", cookie)
    dark(began)
    assert apps.ask("game", "GetActive") == [True]
    # A display that comes or goes does not light the others.
    for connected in (b"1", b"2"):
        monitor.sendall(connected)
        assert events(.7) == [], connected
    # The key that wakes them does nothing else, also when it is let go.
    key(F9, 1)
    lit()
    key(F9, 0)
    assert not select.select([reports], [], [], .2)[0], "the first key was a shortcut"
    assert apps.ask("game", "GetActive") == [False]
    # An app that starts to play lights them, too.
    began = time.monotonic()
    key(30, 1)
    key(30, 0)
    dark(began)
    cookie, = apps.ask("game", "Inhibit", "(ss)", "a call", "")
    lit()
    began = time.monotonic()
    apps.ask("game", "UnInhibit", "(u)", cookie)
    dark(began)
    # Another session in front, and back.
    commands.sendall(b"d")
    assert commands.recv(32) == b"paused"
    assert events(1.2) == [("released", 0)]
    commands.sendall(b"e")
    began = time.monotonic()
    assert [action for action, _ in events(.3)] == ["enabled", "enabled"]
    attach()
    dark(began)
    # The computer sleeps while they are off. The lock has nothing to cover, so
    # sleep need not wait for it, and the first picture afterwards is the lock.
    while lines.pending or select.select([lines.fake.stdout], [], [], .1)[0]:
        lines.next()
    lines.signal("PrepareForSleep", True)
    assert reports.recv(32) == b"locked"
    answers = [lines.next(timeout=1), lines.next(timeout=1)]
    assert {"method": "SetLockedHint", "locked": True} in answers and {"inhibitor_released": True} in answers, answers
    lines.signal("PrepareForSleep", False)
    assert events(.5) == []
    began = time.monotonic()
    source.sendall(struct.pack("=iii", ord("m"), 5, 5))
    assert lit() == [0xff183756, 0xff000000], "the desktop was visible"
    dark(began)
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    assert display.event("released") == 0
    print("Native screen off passed: time, apps, first key, hot-plug, session switch, and a lock while off")


def check_recorded(display, launch, env, child, client):
    """A recording needs lit displays, also when nothing moves for long."""
    from seat import Observer
    recorder = Observer(launch([client], env=dict(env, WAYLAND_DISPLAY=child)))

    def quiet(seconds):
        """Only frames, no display that goes off."""
        until = time.monotonic() + seconds
        while (left := until - time.monotonic()) > 0:
            if select.select([display.control], [], [], left)[0]:
                display.event("queued")
                display.complete()

    def ask(command, reply):
        recorder.process.stdin.write(command + "\n")
        recorder.process.stdin.flush()
        quiet(.3)
        recorder.expect(reply)

    quiet(.4)
    recorder.expect("presented")
    ask("window_capture", "ready")
    quiet(1.6)
    began = time.monotonic()
    ask("end_window_capture", "ended window capture")
    while (message := display.control.recv(128).decode().split())[0] == "queued":
        display.complete()
    assert message == ["disabled", "0"] and time.monotonic() - began > .9, message
    assert "stopped" not in recorder.events
    recorder.process.kill()
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    print("Native recording passed: the displays stay on for it, and go off some time after it")
