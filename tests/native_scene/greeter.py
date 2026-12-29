#!/usr/bin/env python3
"""Clint's login screen on simulated displays, against a simulated rediwm-dm.

The simulated driver, seat and login service exist only here. The program has
no mode for them, and no password is real."""
import argparse
import json
import os
from pathlib import Path
import pwd
import select
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent)]
from settings_app import Displays, KEYBOARD, MOUSE, PITCH, SEGMENT, TOUCHSCREEN, wait

ESCAPE, BACKSPACE, TAB, ENTER, SHIFT, RIGHT = 1, 14, 15, 28, 42, 106
CODES = {letter: code for row, first in (("qwertyuiop", 16), ("asdfghjkl", 30), ("zxcvbnm", 44))
         for code, letter in enumerate(row, first)}
WIDTH, HEIGHT = 1280, 800
SIZES = (WIDTH, HEIGHT), (1024, 768)  # side by side, the first at the left


class Service:
    """rediwm-dm's end of the connection."""

    def __init__(self, sock):
        self.sock = sock

    def quiet(self, seconds=.4):
        return not select.select([self.sock], [], [], seconds)[0]

    def read(self):
        self.sock.settimeout(5)
        size = struct.unpack("=I", self.sock.recv(4, socket.MSG_WAITALL))[0]
        return json.loads(self.sock.recv(size, socket.MSG_WAITALL))

    def write(self, **message):
        data = json.dumps(message).encode()
        self.sock.sendall(struct.pack("=I", len(data)) + data)


class Greeter:
    def __init__(self, binary, driver, root):
        self.root = root
        root.mkdir(mode=0o700)
        runtime = root / "runtime"
        runtime.mkdir(mode=0o700)
        for name in ("alpha", "beta"):
            entry = root / f"share/wayland-sessions/{name}.desktop"
            entry.parent.mkdir(parents=True, exist_ok=True)
            entry.write_text(f"[Desktop Entry]\nName={name.title()}\nExec=/bin/true\nType=Application\n")
        pair = lambda kind: socket.socketpair(socket.AF_UNIX, kind)
        control, device = pair(socket.SOCK_SEQPACKET)
        monitor, watched = pair(socket.SOCK_SEQPACKET)
        self.source, events = pair(socket.SOCK_SEQPACKET)
        self.commands, broker = pair(socket.SOCK_SEQPACKET)
        service, client = pair(socket.SOCK_STREAM)
        self.commands.settimeout(6)
        self.kept = [monitor]
        self.storage = tempfile.TemporaryFile(dir=root)
        self.storage.truncate(4 * SEGMENT)
        handed = [device, watched, events, broker, client, self.storage]
        self.env = dict(
            PATH=os.environ["PATH"], HOME=str(root), XDG_RUNTIME_DIR=str(runtime), XDG_STATE_HOME=str(root / "state"),
            XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_DIRS=str(root / "share"), LD_PRELOAD=str(driver),
            DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-bus", DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-bus",
            REDIWM_TEST_KMS_CASE="settings-greeter", REDIWM_TEST_SCANOUT_FD=str(self.storage.fileno()),
            REDIWM_TEST_MONITOR_FD=str(watched.fileno()), REDIWM_TEST_INPUT_FD=str(events.fileno()),
            LIBSEAT_BACKEND="fixture", REDIWM_TEST_SEAT_FD=str(broker.fileno()), REDIWM_TEST_DRM_FD=str(device.fileno()),
            REDIWM_GREETER_FD=str(client.fileno()))
        self.log = root / "greeter.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen([binary, "--seat-card", "/dev/dri/fixture-only"], env=self.env,
                                            stdout=log, stderr=log, pass_fds=[item.fileno() for item in handed])
        for item in handed[:-1]:
            item.close()
        self.displays = Displays(control)
        self.displays.start()
        self.service = Service(service)
        self.seen("enabled", 2)
        self.plug(KEYBOARD)
        time.sleep(.3)

    def send(self, kind, first, second=0):
        self.source.sendall(struct.pack("=iii", ord(kind), first, second))

    def plug(self, *devices):
        for device in devices:
            self.send("a", device)

    def seen(self, action, count=1):
        wait(lambda: self.alive() and self.displays.count(action) >= count, action)

    def alive(self):
        assert self.process.poll() is None, (self.process.returncode, self.log.read_text(), self.displays.events)
        return True

    def key(self, code):
        for pressed in (1, 0):
            self.send("k", code, pressed)

    def click(self, x, y, display=0, touch=False):
        """A point of one display's login panel, in the units of its design."""
        scale, left, top = panel(display)
        place = int(left + x * scale) + display * WIDTH, int(top + y * scale)
        if touch:
            self.send("d", *place)
            self.send("u", 0)
        else:
            self.send("p", *place)
            for pressed in (1, 0):
                self.send("b", 0x110, pressed)

    def leave_seat(self):
        self.back = self.displays.count("enabled") + 2
        self.commands.sendall(b"d")
        assert self.commands.recv(32) == b"paused"

    def return_seat(self):
        self.commands.sendall(b"e")
        # The devices report themselves again.
        self.seen("enabled", self.back)

    def type(self, text):
        for letter in text:
            self.key(CODES[letter])
        # Keys still on their way would count for whatever comes next.
        self.settled()

    def settled(self, display=0):
        """A display's picture, once nothing more is drawn."""
        before = None
        while before != (before := len(self.displays.events)):
            time.sleep(.25)
        self.alive()
        return self.buffers(display)[0]

    def buffers(self, display=0):
        """What a display shows, and the picture before it, which stays in memory."""
        slots = []
        for action, value in reversed(self.displays.events):
            if action in ("queued", "enabled") and (value > 10) == (display == 0) and value % 10 not in slots:
                slots.append(value % 10)
        width, height = SIZES[display]
        pictures = []
        for slot in slots[:2]:
            data = os.pread(self.storage.fileno(), height * PITCH, (slot - 1) * SEGMENT)
            pictures.append([data[y * PITCH:y * PITCH + width * 4] for y in range(height)])
        return pictures

    def ended(self):
        assert self.process.wait(timeout=6) == 0, self.log.read_text()
        wait(lambda: self.displays.events[-1] == ("released", 0), "the display is given back")
        text = self.log.read_text()
        assert "panic" not in text and "leak" not in text, text


def panel(display):
    """The classic geometry: 0.85 of a 600x900 canvas that fits the height."""
    width, height = SIZES[display]
    scale = .85 * height / 900
    return scale, (width - 390 * scale) / 2, (height - 670 * scale) / 2 - 20 * scale


def part(picture, x, y, w, h):
    """A part of the login panel, in the units of its design."""
    scale, left, top = panel(0 if len(picture) == HEIGHT else 1)
    x, y, w, h = left + x * scale, top + y * scale, w * scale, h * scale
    return [row[int(x) * 4:int(x + w) * 4] for row in picture[int(y):int(y + h)]]


def field(picture):
    return part(picture, 0, 430, 390, 56)


def typed(picture):
    """The field without its frame, which shows the focus."""
    return part(picture, 60, 440, 250, 36)


def png(path, picture):
    import zlib
    rows = b"".join(b"\0" + bytes(row[i + j] for i in range(0, len(row), 4) for j in (2, 1, 0)) for row in picture)
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", len(picture[0]) // 4, len(picture), 8, 2, 0, 0, 0)) +
                     chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def listening():
    return {line.split()[-1] for line in Path("/proc/net/unix").read_text().splitlines()[1:]
            if line.split()[3] == "00010000" and len(line.split()) == 8}


def check_login(binary, driver, root, pictures):
    before = listening()
    greeter = Greeter(binary, driver, root)
    service, key = greeter.service, greeter.key
    accounts = [entry.pw_name for entry in sorted(pwd.getpwall(), key=lambda entry: entry.pw_uid)
                if 1000 <= entry.pw_uid <= 60000 and not entry.pw_shell.endswith(("nologin", "false"))]
    empty = greeter.settled()
    if pictures:
        png(pictures / "greeter.png", empty)
    # Nobody can connect, nothing is left behind, and nothing was said yet.
    assert not list((root / "runtime").iterdir()) and listening() <= before
    assert service.quiet(), "it spoke before anyone signed in"
    # Its memory is closed to other programs of the same user.
    try:
        with open(f"/proc/{greeter.process.pid}/mem", "rb"):
            raise AssertionError("its memory can be read")
    except PermissionError:
        pass
    key(ENTER)
    assert service.quiet(), "an empty password was sent"

    # The dots say how much was typed, not what.
    greeter.type("abc")
    masked = greeter.settled()
    assert field(masked) != field(empty)
    for _ in "abc":
        key(BACKSPACE)
    assert field(greeter.settled()) == field(empty)
    greeter.type("xyz")
    assert field(greeter.settled()) == field(masked), "the dots depend on the letters"
    key(TAB)
    key(ENTER)
    key(SHIFT)
    shown = greeter.settled()
    assert field(shown) != field(masked), "not revealed"
    if pictures:
        png(pictures / "greeter-revealed.png", shown)
    # Escape: nothing typed is left, and it is hidden again.
    key(ESCAPE)
    assert field(greeter.settled()) == field(empty)
    key(ENTER)
    assert service.quiet(), "what Escape dropped was sent"

    # Another session in front: an empty field afterwards.
    greeter.type("half")
    greeter.leave_seat()
    greeter.return_seat()
    assert field(greeter.settled()) == field(empty), "typed text survived the switch"
    key(ENTER)
    assert service.quiet(), "typed text was sent after the switch"

    # A wrong password.
    greeter.type("wrong")
    key(ENTER)
    assert service.read() == {"type": "login", "user": accounts[0]}
    greeter.type("ignored")
    service.write(type="question", kind="secret", text="Password:")
    assert service.read() == {"type": "answer", "response": "wrong"}
    service.write(type="denied", text="no")
    assert service.read() == {"type": "cancel"}
    service.write(type="ok")
    # At once, and by keys that nobody waits for: too early to try again.
    for letter in "again":
        key(CODES[letter])
    key(ENTER)
    assert service.quiet(.2), "no pause after a wrong password"
    time.sleep(1.5)

    # Given up by hand. The field is grey until the service agrees.
    key(ENTER)
    assert service.read()["type"] == "login"
    service.write(type="question", kind="secret", text="Password:")
    assert service.read() == {"type": "answer", "response": "again"}
    service.write(type="question", kind="visible", text="Code:")
    greeter.settled()
    greeter.type("code")
    key(ESCAPE)
    assert service.read() == {"type": "cancel"}
    assert field(greeter.settled()) != field(empty), "usable before the service agreed"
    service.write(type="ok")
    assert field(greeter.settled()) == field(empty)

    # A question is also given up when the keyboard goes.
    greeter.type("once")
    key(ENTER)
    assert service.read()["type"] == "login"
    service.write(type="question", kind="secret", text="Password:")
    assert service.read() == {"type": "answer", "response": "once"}
    service.write(type="question", kind="visible", text="Code:")
    greeter.settled()
    greeter.type("code")
    greeter.leave_seat()
    assert service.read() == {"type": "cancel"}
    service.write(type="ok")
    greeter.return_seat()
    assert field(greeter.settled()) == field(empty)

    # The other session, a code that may be seen, and in.
    for _ in range(3):
        key(TAB)
    key(RIGHT)
    greeter.type("right")
    key(ENTER)
    assert service.read()["type"] == "login"
    service.write(type="question", kind="info", text="Welcome")
    assert service.read() == {"type": "answer", "response": None}
    service.write(type="question", kind="secret", text="Password:")
    assert service.read() == {"type": "answer", "response": "right"}
    service.write(type="question", kind="visible", text="Code:")
    greeter.settled()
    greeter.type("code")
    key(ENTER)
    assert service.read() == {"type": "answer", "response": "code"}
    service.write(type="ok")
    assert service.read() == {"type": "start", "session": "beta"}
    assert service.quiet(), "it left before the session was accepted"
    # The empty screen is reported when the displays show it, not before.
    greeter.displays.showing.clear()
    service.write(type="ok")
    assert service.quiet(1), "reported before it was shown"
    greeter.displays.showing.set()
    assert service.read() == {"type": "quiet"}
    left = greeter.settled()
    assert len({row[i:i + 4] for row in left[:700] for i in range(0, WIDTH * 4, 4)}) <= 12, "the screen is not empty"
    assert field(left) != field(empty)
    if pictures:
        png(pictures / "greeter-left.png", left)
    greeter.type("late")
    key(ENTER)
    assert service.quiet(), "keys still count"
    greeter.alive()
    service.sock.close()
    greeter.ended()
    saved = (root / "state/rediwm/greeter.state").read_text()
    assert saved == f"user={accounts[0]}\nsession.{accounts[0]}=beta\n", saved
    assert not list((root / "runtime").iterdir())


def check_given_up(binary, driver, root):
    """Whoever leaves during the check is not signed in, whatever its result."""
    greeter = Greeter(binary, driver, root)
    service, key = greeter.service, greeter.key
    empty = field(greeter.settled())

    def by_escape(late):
        key(ESCAPE)
        assert service.quiet(), "a cancel that could be taken for the due answer"
        late()

    def by_seat(late):
        greeter.leave_seat()
        assert service.quiet(), "a cancel that could be taken for the due answer"
        late()

    def by_unplugging(late):
        greeter.send("r", KEYBOARD)
        assert service.quiet(), "a cancel that could be taken for the due answer"
        late()

    ask = lambda kind="secret": service.write(type="question", kind=kind, text="Password:")
    for give_up in (by_escape, by_seat, by_unplugging):
        for result in ("question", "ok", "denied"):
            greeter.type("right")
            key(ENTER)
            assert service.read()["type"] == "login"
            if result != "question":
                ask()
                assert service.read() == {"type": "answer", "response": "right"}
            greeter.settled()
            give_up(ask if result == "question" else lambda: service.write(type=result, text="no"))
            answer = service.read()
            assert answer == {"type": "cancel"}, (give_up.__name__, result, answer)
            service.write(type="ok")
            assert service.quiet(), "it went on after the cancellation"
            if give_up is by_seat:
                greeter.return_seat()
            if give_up is by_unplugging:
                greeter.plug(KEYBOARD)
            assert field(greeter.settled()) == empty, (give_up.__name__, result)

    # A shown password leaves the screen, and the picture before it as well.
    greeter.type("xyz")
    key(TAB)
    dots = typed(greeter.settled())
    key(ENTER)
    assert typed(greeter.settled()) != dots
    key(ENTER)
    greeter.settled()
    assert [typed(picture) == dots for picture in greeter.buffers()] == [True, True], "still in the other buffer"
    assert len({str(typed(picture)) for picture in greeter.buffers(1)}) == 1, "still in the second display's"
    key(ESCAPE)

    # In `canceling` only one answer makes sense. Anything else: no guessing.
    greeter.type("right")
    key(ENTER)
    assert service.read()["type"] == "login"
    ask()
    service.read()
    ask("visible")
    greeter.settled()
    key(ESCAPE)
    assert service.read() == {"type": "cancel"}
    service.write(type="denied", text="no")
    greeter.ended()


def check_never_shown(binary, driver, root):
    """Accepted, but nobody can see it: no claim that a display shows anything."""
    for name in ("seat", "displays"):
        greeter = Greeter(binary, driver, Path(f"{root}-{name}"))
        service = greeter.service
        greeter.type("right")
        greeter.key(ENTER)
        assert service.read()["type"] == "login"
        service.write(type="ok")
        assert service.read()["type"] == "start"
        if name == "seat":
            greeter.leave_seat()
        else:
            greeter.kept[0].sendall(b"0")
            greeter.seen("disabled", 2)
            time.sleep(.3)
        service.write(type="ok")
        assert service.quiet(1), ("reported without a display", name)
        service.sock.close()
        assert greeter.process.wait(timeout=3) == 0, greeter.log.read_text()


def check_input(binary, driver, root, pictures):
    """Pointer, touch and held keys, on two displays with one focus."""
    greeter = Greeter(binary, driver, root)
    greeter.plug(MOUSE, TOUCHSCREEN)
    service, key, click = greeter.service, greeter.key, greeter.click
    accounts = [entry.pw_name for entry in sorted(pwd.getpwall(), key=lambda entry: entry.pw_uid)
                if 1000 <= entry.pw_uid <= 60000 and not entry.pw_shell.endswith(("nologin", "false"))]
    greeter.send("p", 5, 5)
    greeter.settled()
    second = greeter.settled(1)
    if pictures:
        png(pictures / "greeter-second.png", second)
    greeter.type("xyz")
    assert field(greeter.settled(1)) != field(second), "the second display does not follow"
    key(TAB)  # Without the caret.
    dots = typed(greeter.settled())

    # The eye, by pointer on the second display and by touch on the first.
    click(370, 458, display=1)
    shown = typed(greeter.settled())
    assert shown != dots, "the eye does nothing"
    click(370, 458, touch=True)
    assert typed(greeter.settled()) == dots, "a tap does nothing"
    # What was typed belongs to an account.
    if len(accounts) > 1:
        click(195 + 110, 270)
        assert typed(greeter.settled()) != dots
        click(200, 458)
        greeter.type("abc")
    # Log In, on the second display.
    click(195, 534, display=1)
    assert service.read() == {"type": "login", "user": accounts[1 % len(accounts)]}
    service.write(type="question", kind="secret", text="Password:")
    assert service.read() == {"type": "answer", "response": "abc" if len(accounts) > 1 else "xyz"}
    # Nothing there can be pressed twice.
    click(195, 534)
    assert service.quiet()
    service.write(type="denied", text="no")
    assert service.read() == {"type": "cancel"}
    service.write(type="ok")
    time.sleep(1.6)
    greeter.send("p", 5, 5)
    click(200, 458)
    greeter.send("p", 5, 5)
    blank = field(greeter.settled())

    # A held key repeats until it is let go.
    greeter.type("a")
    one = field(greeter.settled())
    key(BACKSPACE)
    greeter.send("k", CODES["a"], 1)
    time.sleep(1.2)
    greeter.send("k", CODES["a"], 0)
    many = field(greeter.settled())
    time.sleep(.5)
    assert field(greeter.settled()) == many != one, "no repeat, or no end"
    greeter.send("k", BACKSPACE, 1)
    time.sleep(3)
    greeter.send("k", BACKSPACE, 0)
    assert field(greeter.settled()) == blank
    # Held while the seat goes: nothing is typed for whoever comes back.
    greeter.send("k", CODES["a"], 1)
    time.sleep(.8)
    greeter.leave_seat()
    greeter.return_seat()
    time.sleep(1)
    assert field(greeter.settled()) == blank, "still repeating"

    # A display goes, and comes back.
    for connected in b"1", b"2":
        greeter.type("half")
        assert field(greeter.settled()) != blank
        count = len(greeter.displays.events)
        greeter.kept[0].sendall(connected)
        wait(lambda: len(greeter.displays.events) > count, "the change")
        assert field(greeter.settled()) == blank, "typed text survived a change of displays"
        key(ENTER)
        assert service.quiet()
    assert field(greeter.settled(1)) == field(second), "no screen on the display that came back"
    service.sock.close()
    greeter.ended()


def check_lost_service(binary, driver, root):
    """Without its service it cannot let anyone in, so it ends."""
    greeter = Greeter(binary, driver, root)
    greeter.type("secret")
    greeter.key(ENTER)
    assert greeter.service.read()["type"] == "login"
    greeter.service.sock.close()
    greeter.ended()
    env = dict(greeter.env)
    del env["REDIWM_GREETER_FD"]
    assert subprocess.run([binary, "--seat-card", "/dev/dri/fixture-only"], env=env, capture_output=True).returncode == 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pictures", type=Path, help="Keep what the display showed here")
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = args.binary.resolve(strict=True)
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        driver = tmp / "kms_fixture.so"
        flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "libdrm", "libinput", "libseat"], text=True))
        if subprocess.run(["pkg-config", "--atleast-version=1.33.0", "libinput"]).returncode == 0:
            flags.append("-DREDIWM_LIBINPUT_133")
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", *flags, HERE / "kms_fixture.c",
                        HERE / "input_fixture.c", HERE / "gamma_fixture.c", "-o", driver, "-ldl", "-lgbm"], check=True)
        check_login(binary, driver, tmp / "login", args.pictures)
        check_given_up(binary, driver, tmp / "given-up")
        check_never_shown(binary, driver, tmp / "never-shown")
        check_input(binary, driver, tmp / "input", args.pictures)
        check_lost_service(binary, driver, tmp / "lost")
    print(f"{binary}: signed in through a simulated rediwm-dm, and nothing typed was kept or shown")


if __name__ == "__main__":
    main()
