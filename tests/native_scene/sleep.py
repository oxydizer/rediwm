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
        config.write(f'[compositor]\nlock_on_suspend = {"true" if scenario in ("sleep", "dark", "stuck") else "false"}\n'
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
    if scenario in ("awake", "dark"):
        # A verified login, whose apps are on the same private bus.
        driver_env.update(REDIWM_SESSION_PRIMARY="1", DBUS_SESSION_BUS_ADDRESS=address)
    if scenario in ("dark", "record", "stuck", "lid"):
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


def check_dark(display, launch, env, reports, lines, source, commands, monitor, address, config):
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
        assert time.monotonic() - began > .9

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
    # Nobody touches anything after the login.
    dark(time.monotonic())
    key(30, 1)
    lit()
    key(30, 0)
    apps = Apps(launch, env, address)
    apps.wait_for_name()

    def frame():
        """One is on its way when the time is over, and the driver takes long."""
        source.sendall(struct.pack("=iii", ord("m"), 3, 3))
        heads = []
        while select.select([display.control], [], [], .2)[0]:
            heads.append((display.event("queued") - 1) // 2)
        assert heads
        time.sleep(1.2)
        return heads

    # A longer time is saved at that moment: it counts.
    heads = frame()
    saved = config.read_text()
    config.write_text(saved.replace("blank_after_seconds = 1", "blank_after_seconds = 60"))
    time.sleep(.7)
    for head in heads:
        display.complete(head)
    assert events(1.5) == [], "the old time counted"
    config.write_text(saved)
    dark(time.monotonic() - 1)
    key(30, 1)
    lit()
    key(30, 0)
    # Input at that moment, or an app: they stay on, for the full time.
    for wanted in ("input", "app"):
        heads = frame()
        began = time.monotonic()
        if wanted == "input":
            key(30, 1)
            key(30, 0)
        else:
            cookie, = apps.ask("game", "Inhibit", "(ss)", "a game", "")
            time.sleep(.1)
        for head in heads:
            display.complete(head)
        if wanted == "input":
            dark(began)
            key(30, 1)
            lit()
            key(30, 0)
        else:
            assert events(1.4) == []
            apps.ask("game", "UnInhibit", "(u)", cookie)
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
    # The keys that wake them do nothing else, also when they are let go. Nor
    # does a click, a turn of the wheel or a finger that comes with them.
    for code in (F9, 58, 56):
        key(code, 1)
    source.sendall(struct.pack("=iii", ord("b"), 0x110, 1))
    lit()
    for code in (56, 58, F9):
        key(code, 0)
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


def check_recorded(display, launch, env, child, client, source):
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
    # It begins at the last moment, while a frame is on its way.
    source.sendall(struct.pack("=iii", ord("a"), 0, 0))
    quiet(.3)
    source.sendall(struct.pack("=iii", ord("m"), 3, 3))
    display.event("queued")
    time.sleep(1.2)
    recorder.process.stdin.write("window_capture\n")
    recorder.process.stdin.flush()
    time.sleep(.05)
    display.complete()
    quiet(1.6)
    recorder.expect("ready")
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


def check_stuck(display, lines, reports):
    """A display that cannot be switched off still shows the desktop. The
    session ends, and nobody hears that a lock covers it."""
    while (message := display.control.recv(128).decode().split())[0] == "queued":
        display.complete()
    assert message == ["stuck", "0"], message
    assert display.server.wait(timeout=6) == 1
    while lines.pending or select.select([lines.fake.stdout], [], [], .2)[0]:
        assert lines.next() != {"method": "SetLockedHint", "locked": True}
    assert not select.select([reports], [], [], 0)[0] or reports.recv(32) == b""
    print("Native screen off passed: a display that stays on ends the session")


def check_lid(display, reports, source, commands, log):
    """Clint notes the lid. Opening it is activity; nothing else follows."""
    def send(kind, *values):
        source.sendall(struct.pack("=iii", ord(kind), *values))

    def noted():
        return [line.split("info(lid): ")[1] for line in log.read_text().splitlines() if "info(lid): " in line]

    def events(seconds):
        seen = []
        while select.select([display.control], [], [], seconds)[0]:
            action, _ = display.control.recv(128).decode().split()
            if action == "queued":
                display.complete()
            else:
                seen.append(action)
        return seen

    LID, OTHER, TABLET, KEYS = range(4)
    lid = lambda closed, which=LID: send("l", closed, which)

    def wake():
        send("k", 30, 1)
        assert events(.3) == ["released", "enabled"]

    # Closed already at the login: not activity, so the display goes off in time.
    began = time.monotonic()
    for device, on in ((KEYS, 0), (TABLET, 0), (LID, 1)):
        send("a", device, on)
    assert events(1.4) == ["disabled"] and time.monotonic() - began < 3
    assert noted() == ["was closed already"]
    # Seen while the display is off, too. A switch that is no lid is not one.
    lid(1, TABLET)
    lid(0, TABLET)
    assert events(.3) == [] and len(noted()) == 1
    lid(0)
    assert events(.3) == ["released", "enabled"]
    assert noted() == ["was closed already", "opened"]
    # The user closes it: noted at once, and the time goes on.
    time.sleep(.6)
    lid(1)
    assert events(.9)[:1] == ["disabled"] and noted()[2:] == ["closed"]
    # A key wakes the display, which opens the devices afresh. The lid is as
    # before, so nothing new is noted.
    wake()
    assert events(.2) == [] and len(noted()) == 3, noted()
    # Found closed, but then opened and closed so fast that both come together:
    # someone closed it, and only that is noted.
    send("q", 0, LID)
    time.sleep(.1)
    assert noted()[3:] == ["closed"], noted()
    # Opened while the display is on: the full time from here.
    time.sleep(.3)
    lid(0)
    began = time.monotonic()
    assert events(1.4) == ["disabled"] and time.monotonic() - began > .9 and noted()[4:] == ["opened"]
    wake()

    def away(*changes):
        commands.sendall(b"d")
        assert commands.recv(32) == b"paused"
        for change in changes:
            send(*change)
        commands.sendall(b"e")
        assert events(.3) == ["disabled", "released", "enabled"]

    # Closed while another session is in front: found so on the way back. Still
    # closed the next time, and opened the time after.
    away(("l", 1, LID))
    assert noted()[5:] == ["was closed already"]
    away()
    assert len(noted()) == 6
    away(("l", 0, LID))
    assert noted()[6:] == ["opened"]
    # The user closes it just as another switch appears.
    send("r", TABLET, 0)
    lid(1)
    send("a", TABLET, 1)
    time.sleep(.1)
    assert noted()[7:] == ["closed"]
    # Of two lids, one closed is enough, and only the last one opens.
    # With the other one closed, to move this one closes nothing.
    send("a", OTHER, 1)
    lid(0)
    lid(1)
    lid(0)
    time.sleep(.1)
    assert len(noted()) == 8, noted()
    # A lid switch that goes away opens nothing, and does not wake.
    assert events(1.4) == ["disabled"]
    send("r", OTHER, 0)
    assert events(.3) == [] and noted()[8:] == ["the closed switch is gone"], noted()
    send("r", LID, 0)
    assert events(.3) == [] and noted()[9:] == ["no lid any more"], noted()
    assert not select.select([reports], [], [], 0)[0], "a lock or an end was reported"
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    print("Native lid passed: closed at login, opened, closed, after a wake and another session, two lids, and other switches")
