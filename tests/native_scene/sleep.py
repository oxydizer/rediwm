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
import tempfile
import time

from ipc_client import IPCClient, stop_process
from keyboard_backlight import FAKE_UPOWER
from power_profiles import FAKE_PPD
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


class Laptop:
    """A battery, a charger, a screen, a keyboard with a light of three
    levels, and the service for the power mode."""

    def __init__(self, root, launch, env, address, driver_env):
        self.events = root / "uevent"
        self.charger = root / "power_supply/AC/uevent"
        self.light = root / "leds/fixture::kbd_backlight/brightness"
        self.battery = root / "power_supply/BAT0/uevent"
        self.screen = root / "backlight/lcd/brightness"
        for file in (self.charger, self.battery, self.light, self.screen):
            file.parent.mkdir(parents=True)
        self.charge(64)
        (self.light.parent / "max_brightness").write_text("3")
        self.light.write_text("1")
        (self.screen.parent / "max_brightness").write_text("1000")
        (self.screen.parent / "type").write_text("firmware")
        self.screen.write_text("600")
        (root / "mode").write_text("ok")
        self.plug(True)
        hook = root / "battery_hook.so"
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                        Path(__file__).resolve().parent.parent / "battery_hook.c", "-ldl", "-o", hook], check=True)
        driver_env.update(LD_PRELOAD=f"{driver_env['LD_PRELOAD']} {hook}", REDIWM_TEST_LEDS_DIR=str(root / "leds"),
                          REDIWM_TEST_BACKLIGHT_DIR=str(root / "backlight"), REDIWM_TEST_BATTERY_SOCKET=str(self.events),
                          REDIWM_TEST_BATTERY_DIR=str(root / "power_supply"))
        self.upower, self.modes = (launch([sys.executable, "-c", code], env=dict(env, DBUS_SESSION_BUS_ADDRESS=address,
                                                                               FAKE_PPD_REFUSE=str(root / "refuse mode")))
                                   for code in (FAKE_UPOWER, FAKE_PPD))
        for service in (self.upower, self.modes):
            assert select.select([service.stdout], [], [], 5)[0] and service.stdout.readline().strip() == "ready"
        self.asked = b""

    def charge(self, percent):
        """Some firmware says "Discharging" even while the charger is in."""
        self.battery.write_text("POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_PRESENT=1\nPOWER_SUPPLY_STATUS=Discharging\n"
                                f"POWER_SUPPLY_CAPACITY={percent}\n")

    def plug(self, charger):
        self.charger.write_text(f"POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE={int(charger)}\n")
        if self.events.exists():
            with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
                sock.sendto(b"change@/devices/power_supply/AC\0SUBSYSTEM=power_supply\0", str(self.events))

    def mode(self):
        """The next power mode that was asked for, or None."""
        # Not readline(): it can keep a second line where select() sees none.
        while b"\n" not in self.asked:
            if not select.select([self.modes.stdout], [], [], 1)[0]:
                return None
            self.asked += os.read(self.modes.stdout.fileno(), 4096)
        line, self.asked = self.asked.split(b"\n", 1)
        return json.loads(line)["set"]

    def key(self, level, source="internal"):
        """The firmware changed the light, and UPower tells everyone."""
        self.upower.stdin.write(f"3 {level} {source}\n")
        self.upower.stdin.flush()
        assert select.select([self.upower.stdout], [], [], 5)[0] and self.upower.stdout.readline().strip() == "emitted"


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
    mock = start_fake(dict(env, DBUS_SESSION_BUS_ADDRESS=address, FAKE_BACKLIGHT_ROOT=str(root)))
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
        config.write(f'lock_on_suspend = {"true" if scenario in ("sleep", "dark", "stuck") else "false"}\n'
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
    if scenario in ("dark", "record", "stuck"):
        with open(env["REDIWM_CONFIG"], "a") as config:
            config.write('[idle]\nblank_after_seconds = 1\n[keybinds]\n"F9" = "lock_screen"\n')
    if scenario in ("poweroff", "unproven"):
        # The fixture has no REDIWM_SESSION_PRIMARY: another graphical session
        # of the user is the primary login. Or the supervisor could not verify
        # this one at all.
        if scenario == "unproven":
            del driver_env["REDIWM_LOGIN_SESSION"]
        driver_env.update(PATH=str(power_tools(root)), FAKE_POWER_TOOL_DIR=str(root))
        with open(env["REDIWM_CONFIG"], "a") as config:
            config.write('[keybinds]\n"F12" = "toggle_power_menu"\n')
    lines = FakeLines(mock)
    if scenario == "keylight":
        lines.laptop = Laptop(root, launch, env, address, driver_env)
        # Below a deep build folder, the path of Clint's socket would be longer
        # than a socket address can be.
        lines.laptop.runtime = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="k", dir="/tmp")))
        driver_env["XDG_RUNTIME_DIR"] = str(lines.laptop.runtime)
        driver_env.update(PATH=str(power_tools(root)), FAKE_POWER_TOOL_DIR=str(root))
        with open(env["REDIWM_CONFIG"], "a") as config:
            config.write('[power]\npower_saver_percent = 15\n[power.plugged_in]\nkeyboard_brightness = 100\nbrightness = 80\nmode = "performance"\n'
                         '[power.on_battery]\nkeyboard_brightness = 0\nbrightness = 40\nmode = "power_saver"\n')
    return lines, reports


def check_power_source(display, lines, source, commands, config):
    """Brightness, keyboard light and power mode for each power source, and
    the firmware's own keys."""
    laptop = lines.laptop

    def told(draw=True):
        """What the login manager was asked to set; everything else is noise here."""
        values = []
        if draw:
            display.drain_heads()
        while lines.pending or select.select([lines.fake.stdout], [], [], .5)[0]:
            line = lines.next()
            if line["method"] == "SetBrightness":
                assert (line["subsystem"], line["device"]) in (("leds", "fixture::kbd_backlight"), ("backlight", "lcd")), line
                if line["subsystem"] == "leds":
                    values.append(line["value"])
        if draw:
            display.drain_heads()
        return values

    source.sendall(struct.pack("=iii", ord("a"), 0, 0))
    asked = told()
    assert asked == [3] and laptop.light.read_text() == "3", asked
    assert laptop.screen.read_text() == "800" and laptop.mode() == "performance" and laptop.mode() is None
    # What the user sets stays, also when the battery reports something else.
    laptop.light.write_text("1")
    laptop.plug(True)
    assert told() == []
    laptop.plug(False)
    assert told() == [0], "charger out"
    assert laptop.screen.read_text() == "400" and laptop.mode() == "power-saver"
    # The user's own brightness lasts until the charger is in again.
    for pressed in (1, 0):
        source.sendall(struct.pack("=iii", ord("k"), 225, pressed))
    assert told() == [] and laptop.screen.read_text() == "450"
    laptop.plug(False)
    assert told() == [] and laptop.screen.read_text() == "450" and laptop.mode() is None
    # In front of another session nothing is set, and afterwards it is.
    commands.sendall(b"d")
    assert commands.recv(32) == b"paused"
    for _ in range(3):
        assert display.control.recv(128).decode().split()[0] in ("disabled", "released")
    laptop.plug(True)
    assert told(draw=False) == [] and laptop.screen.read_text() == "450" and laptop.mode() is None
    commands.sendall(b"e")
    display.event("enabled")
    display.event("enabled")
    source.sendall(struct.pack("=iii", ord("a"), 0, 0))
    assert told() == [3], "back, with the charger in"
    assert laptop.screen.read_text() == "800" and laptop.mode() == "performance"

    # The charger and the session change at nearly the same time. Whatever was
    # cut short, the light is right once this session is back.
    for turn in range(8):
        charger = bool(turn % 2)
        laptop.plug(charger)
        time.sleep(turn * .004)
        commands.sendall(b"d")
        assert commands.recv(32) == b"paused"
        while display.control.recv(128).decode().split()[0] != "released":
            pass
        commands.sendall(b"e")
        display.event("enabled")
        display.event("enabled")
        source.sendall(struct.pack("=iii", ord("a"), 0, 0))
        asked = told()
        assert laptop.light.read_text() == str(3 * charger) and len(asked) <= 1, (turn, asked, laptop.light.read_text())
        assert laptop.screen.read_text() == ("800" if charger else "400"), (turn, laptop.screen.read_text())
        assert laptop.mode() == ("performance" if charger else "power-saver") and laptop.mode() is None, turn

    # Set already, but not answered yet, when the session and then the charger
    # change: the level from before is no longer in the keyboard.
    mode = laptop.light.parents[2] / "mode"
    mode.write_text("late")
    laptop.plug(False)
    deadline = time.monotonic() + 5
    while laptop.light.read_text() != "0":
        assert time.monotonic() < deadline, "charger out"
        time.sleep(.01)
    commands.sendall(b"d")
    assert commands.recv(32) == b"paused"
    while display.control.recv(128).decode().split()[0] != "released":
        pass
    laptop.plug(True)
    assert told(draw=False) == [0]
    mode.write_text("ok")
    commands.sendall(b"e")
    display.event("enabled")
    display.event("enabled")
    source.sendall(struct.pack("=iii", ord("a"), 0, 0))
    assert told() == [3] and laptop.light.read_text() == "3", "the charger was in again"

    # A low battery means Power Saver, but not with the charger in.
    while laptop.mode():
        pass
    laptop.charge(10)
    laptop.plug(True)
    assert told() == [] and laptop.mode() is None, "charger in, battery low"
    laptop.plug(False)
    asked = laptop.mode(), laptop.mode()
    assert asked == ("power-saver", None), asked
    laptop.plug(True)
    assert laptop.mode() == "performance" and laptop.mode() is None, "back to the mode for the charger"
    # The service says no: the Power page does, too, until a change works.
    root = laptop.light.parents[2]
    def message():
        with IPCClient(str(laptop.runtime / f"rediwm-native-session-{display.server.pid}.sock")) as ipc:
            return ipc.request(raw_cmd={"version": 1, "id": 2, "command": "get_settings_state"})["power"]["message"]

    assert message() == ""
    (root / "refuse mode").touch()
    laptop.plug(False)
    assert laptop.mode() == "power-saver"
    told()
    assert "refused" in message(), message()
    (root / "refuse mode").unlink()
    laptop.plug(True)
    assert laptop.mode() is None, "it was performance all the time"
    laptop.plug(False)
    assert laptop.mode() == "power-saver"
    told()
    assert message() == ""
    # The answer to a request that nobody wants any more says nothing.
    (root / "refuse mode").write_text("1.5")
    laptop.plug(True)
    assert laptop.mode() == "performance"
    saved = config.read_text()
    config.write_text(saved.replace('mode = "performance"', 'mode = "unchanged"'))
    time.sleep(2)
    told()
    assert message() == "", message()
    (root / "refuse mode").unlink()
    config.write_text(saved)
    time.sleep(.5)
    laptop.plug(False)
    laptop.plug(True)
    while laptop.mode():
        pass
    told()

    # Only a change by the firmware shows on the screen.
    time.sleep(1.5)
    display.drain_heads()
    laptop.key(2, "external")
    assert not select.select([display.control], [], [], .5)[0]
    laptop.key(2)
    assert select.select([display.control], [], [], 2)[0], "the level on the screen"
    display.drain_heads()
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
    print("Native power source passed: brightness, keyboard light, power mode, session switch and the keyboard's own keys")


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


def check(display, scenario, lines, reports, source, root, commands, config):
    display.event("enabled")  # second controller
    if scenario == "keylight":
        return check_power_source(display, lines, source, commands, config)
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
