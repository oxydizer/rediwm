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

ESCAPE, BACKSPACE, TAB, ENTER, SHIFT, RIGHT, DOWN = 1, 14, 15, 28, 42, 106, 108
CODES = {letter: code for row, first in (("qwertyuiop", 16), ("asdfghjkl", 30), ("zxcvbnm", 44))
         for code, letter in enumerate(row, first)}
WIDTH, HEIGHT = 1280, 800
# Width, height and scale of the two displays, side by side.
DEFAULTS = (WIDTH, HEIGHT, 1), (1024, 768, 1)
PUBLISHED = (1024, 768, 1.25), (640, 480, 1.5)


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


class Machine:
    """A simulated card with two displays, a seat and input devices."""
    started = []

    def __init__(self, root):
        self.root = root
        self.sizes = DEFAULTS
        root.mkdir(mode=0o700, exist_ok=True)
        runtime = root / "runtime"
        runtime.mkdir(mode=0o700)
        pair = lambda: socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.control, device = pair()
        monitor, watched = pair()
        self.source, events = pair()
        self.commands, broker = pair()
        self.commands.settimeout(6)
        self.kept = [monitor]
        self.storage = tempfile.TemporaryFile(dir=root)
        self.storage.truncate(4 * SEGMENT)
        self.handed = [device, watched, events, broker]
        self.env = dict(
            PATH=os.environ["PATH"], HOME=str(root), XDG_RUNTIME_DIR=str(runtime), XDG_STATE_HOME=str(root / "state"),
            XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_DIRS=str(root / "share"),
            DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-bus", DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-bus",
            REDIWM_TEST_KMS_CASE="settings-greeter", REDIWM_TEST_SCANOUT_FD=str(self.storage.fileno()),
            REDIWM_TEST_MONITOR_FD=str(watched.fileno()), REDIWM_TEST_INPUT_FD=str(events.fileno()),
            LIBSEAT_BACKEND="fixture", REDIWM_TEST_SEAT_FD=str(broker.fileno()), REDIWM_TEST_DRM_FD=str(device.fileno()),
            REDIWM_TEST_APPEARANCE=str(root / "appearance"))

    def run(self, command, driver, *handed, **env):
        """`handed`: more descriptors for the program."""
        self.env.update(env, LD_PRELOAD=str(driver))
        self.handed += handed
        self.log = self.root / "program.log"
        with self.log.open("w") as log:
            self.process = subprocess.Popen(command, env=self.env, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                            pass_fds=[item.fileno() for item in [*self.handed, self.storage]])
        self.started.append(self.process)
        for item in self.handed:
            item.close()
        self.displays = Displays(self.control)
        self.displays.start()

    @classmethod
    def stop_all(cls):
        """After a failed check."""
        for process in cls.started:
            if process.poll() is None:
                process.kill()
                process.wait()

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


class Greeter(Machine):
    def __init__(self, binary, driver, root, **env):
        super().__init__(root)
        for name in ("alpha", "beta"):
            entry = root / f"share/wayland-sessions/{name}.desktop"
            entry.parent.mkdir(parents=True, exist_ok=True)
            entry.write_text(f"[Desktop Entry]\nName={name.title()}\nExec=/bin/true\nType=Application\n")
        service, client = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        self.run([binary, "--seat-card", "/dev/dri/fixture-only"], driver, client, REDIWM_GREETER_FD=str(client.fileno()), **env)
        self.service = Service(service)
        self.seen("enabled", 2)
        self.plug(KEYBOARD)
        time.sleep(.3)

    def key(self, code, *held):
        for other in held:
            self.send("k", other, 1)
        for pressed in (1, 0):
            self.send("k", code, pressed)
        for other in held:
            self.send("k", other, 0)

    def click(self, x, y, display=0, touch=False):
        """A point of one display's login panel, in the units of its design."""
        width, height, density = self.sizes[display]
        scale, left, top = panel(width, height)
        before = self.sizes[0][0] / self.sizes[0][2] if display else 0
        place = int((left + x * scale) / density + before), int((top + y * scale) / density)
        if touch:
            self.send("d", *place)
            self.send("u", 0)
        else:
            self.send("p", *place)
            for pressed in (1, 0):
                self.send("b", 0x110, pressed)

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
        width, height, _ = self.sizes[display]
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


def panel(width, height):
    """The classic geometry: 0.85 of a 600x900 canvas that fits the height."""
    scale = .85 * height / 900
    return scale, (width - 390 * scale) / 2, (height - 670 * scale) / 2 - 20 * scale


def part(picture, x, y, w, h):
    """A part of the login panel, in the units of its design."""
    scale, left, top = panel(len(picture[0]) // 4, len(picture))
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


def login_accounts():
    return [entry.pw_name for entry in sorted(pwd.getpwall(), key=lambda entry: entry.pw_uid)
            if 1000 <= entry.pw_uid <= 60000 and not entry.pw_shell.endswith(("nologin", "false"))]


def listening():
    return {line.split()[-1] for line in Path("/proc/net/unix").read_text().splitlines()[1:]
            if line.split()[3] == "00010000" and len(line.split()) == 8}


def check_login(binary, driver, root, pictures):
    before = listening()
    greeter = Greeter(binary, driver, root)
    service, key = greeter.service, greeter.key
    accounts = login_accounts()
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
    # Escape: nothing typed is left.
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
    for _ in range(2):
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


def check_no_eye(binary, driver, root, pictures):
    """What is typed is never shown: old pictures cannot be wiped everywhere."""
    greeter = Greeter(binary, driver, root)
    greeter.plug(MOUSE, TOUCHSCREEN)
    service, key = greeter.service, greeter.key
    greeter.send("p", 5, 5)
    # Shown and usable, but only `rediwm-dm --test` is told so for now.
    greeter.settled()
    assert service.quiet(), "ready was reported to somebody else"
    greeter.type("xyz")
    # One Tab from the field is the Log In button, and one back the field.
    key(TAB)
    dots = greeter.settled()
    if pictures:
        png(pictures / "greeter-dots.png", dots)
    key(TAB, SHIFT)
    caret = greeter.settled()
    assert typed(caret) != typed(dots)
    # Where the eye would be is the field, by pointer and by touch.
    for touch in (False, True):
        key(TAB)
        assert typed(greeter.settled()) == typed(dots), "revealed"
        greeter.click(370, 458, touch=touch)
        greeter.send("p", 5, 5)
        assert field(greeter.settled()) == field(caret), "not just the field"
    # Nothing else than the dots is drawn there, with other letters too.
    for _ in "xyz":
        key(BACKSPACE)
    greeter.type("abc")
    assert field(greeter.settled()) == field(caret), "the letters can be told apart"
    key(TAB)
    key(ENTER)
    assert service.read()["type"] == "login"
    service.write(type="question", kind="secret", text="Password:")
    assert service.read() == {"type": "answer", "response": "abc"}
    # Not even when the service would let it be seen.
    service.write(type="question", kind="visible", text="Code:")
    greeter.settled()
    greeter.type("xyz")
    code = greeter.settled()
    for _ in "xyz":
        key(BACKSPACE)
    greeter.type("abc")
    assert field(greeter.settled()) == field(code), "the answer can be read"
    key(ENTER)
    assert service.read() == {"type": "answer", "response": "abc"}
    service.sock.close()
    greeter.ended()


def check_last_words(binary, driver, root):
    """rediwm-dm accepts the session and closes in the same moment."""
    greeter = Greeter(binary, driver, root)
    service = greeter.service
    greeter.type("right")
    greeter.key(ENTER)
    assert service.read()["type"] == "login"
    service.write(type="ok")
    assert service.read()["type"] == "start"
    service.write(type="ok")
    service.sock.close()
    greeter.ended()
    # Only an accepted session is remembered.
    assert (root / "state/rediwm/greeter.state").read_text().startswith("user="), "the last answer was lost"

    # Cut off in the middle, it is no answer.
    greeter = Greeter(binary, driver, Path(f"{root}-cut"))
    service = greeter.service
    greeter.type("right")
    greeter.key(ENTER)
    assert service.read()["type"] == "login"
    service.write(type="ok")
    assert service.read()["type"] == "start"
    service.sock.sendall(struct.pack("=I", 13) + b'{"type"')
    service.sock.close()
    greeter.ended()
    assert not (Path(f"{root}-cut") / "state/rediwm/greeter.state").exists()


def check_unlocked_memory(binary, driver, root):
    """It does not start where a password could be swapped out."""
    # The first answer, encoded requests, then what is typed; and no memory for
    # encoded requests at all.
    for refused, size in (("MLOCK", "512"), ("MLOCK", "8192"), ("MLOCK", "all"), ("PAGES", "8192")):
        greeter = Machine(Path(f"{root}-{refused}-{size}"))
        service, client = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        greeter.run([binary, "--seat-card", "/dev/dri/fixture-only"], driver, client, REDIWM_GREETER_FD=str(client.fileno()), **{f"REDIWM_TEST_NO_{refused}": size})
        assert greeter.process.wait(timeout=6) == 1, greeter.log.read_text()
        assert "SecretStorageUnavailable" in greeter.log.read_text(), greeter.log.read_text()
        assert not greeter.displays.count("enabled") and service.recv(1) == b"", "it asked for a password first"


def publish(greeter_root, theme=None, outputs=None):
    """What a desktop session of this account would leave for the login screen."""
    path = greeter_root / f"appearance/{os.getuid()}"
    path.mkdir(mode=0o755, parents=True, exist_ok=True)
    (path / "theme.toml").write_text(theme if theme is not None else '[theme]\nlock_bg = "#203040"\naccent = "#20c040"\n')
    (path / "wallpaper.argb").write_bytes(b"RWA1" + struct.pack("<II", 4, 4) + struct.pack("<I", 0xff806020) * 16)
    if outputs is None:
        outputs = [(f"NATIVE-{i + 1}", f"Fixture {i + 1}", *size) for i, size in enumerate(PUBLISHED)]
    lines = []
    for name, model, width, height, scale in outputs:
        identity = 0xcbf29ce484222325
        for byte in b"Dell Inc.\0" + model.encode() + b"\0\0":
            identity = (identity ^ byte) * 0x100000001b3 % (1 << 64)
        lines.append(f"{name} {identity:016x} {width} {height} 60000 203 off {scale}\n")
    (path / "hdr").write_text("rediwm-hdr 3\n" + "".join(lines))


def check_accounts(binary, driver, root, pictures):
    """Each account has its own look, displays and nothing of the one before."""
    accounts = login_accounts()
    own = pwd.getpwuid(os.getuid()).pw_name
    if len(accounts) != 2 or accounts[1] != own:
        return print(f"{binary}: SKIPPED the looks of accounts, which need a login account after one other")
    root.mkdir(mode=0o700)
    publish(root)
    greeter = Greeter(binary, driver, root)
    service, key, click = greeter.service, greeter.key, greeter.click
    greeter.plug(MOUSE, TOUCHSCREEN)
    corner = lambda picture: picture[2][8:12]

    def switch(sizes):
        """To the other account, whose displays are like this."""
        changed = sizes != greeter.sizes
        count = greeter.displays.count("enabled")
        key(DOWN)
        if changed:
            greeter.seen("enabled", count + 2)
        greeter.sizes = sizes
        screens = greeter.settled(), greeter.settled(1)
        assert changed or greeter.displays.count("enabled") == count, "dark for nothing"
        return screens

    greeter.send("p", 5, 5)
    plain = greeter.settled(), greeter.settled(1)
    greeter.type("secret")
    looks = switch(PUBLISHED)
    if pictures:
        png(pictures / "greeter-account.png", looks[0])
        png(pictures / "greeter-account-second.png", looks[1])
    for old, new in zip(plain, looks):
        assert corner(old) != corner(new), "no look of its own"
    # Where things are drawn is where they are hit, at both densities.
    empty = typed(looks[0])
    greeter.type("xyz")
    screens = lambda: [typed(greeter.settled(display)) for display in (0, 1)]
    carets = screens()
    key(TAB)
    dots = screens()
    assert dots[0] != empty and all(one != other for one, other in zip(dots, carets))
    click(200, 458, display=1)
    greeter.send("p", 5, 5)
    assert screens() == carets, "the field was missed"
    key(TAB)
    click(200, 458, touch=True)
    assert screens() == carets, "the field was missed"
    # The arrow keeps the focus although the displays change with the account.
    count = greeter.displays.count("enabled")
    click(195 + 110, 270)
    greeter.seen("enabled", count + 2)
    greeter.sizes = DEFAULTS
    greeter.send("p", 5, 5)
    back = greeter.settled(), greeter.settled(1)
    assert [corner(picture) for picture in back] == [corner(picture) for picture in plain], "the look stayed"
    count = greeter.displays.count("enabled")
    key(RIGHT)
    greeter.seen("enabled", count + 2)
    greeter.sizes = PUBLISHED
    click(200, 458)
    greeter.send("p", 5, 5)
    again = greeter.settled(), greeter.settled(1)
    assert [field(picture) for picture in again] == [field(picture) for picture in looks]
    assert [corner(picture) for picture in again] == [corner(picture) for picture in looks]
    # In as this account, by a click on the second display.
    greeter.type("right")
    click(195, 534, display=1)
    assert service.read() == {"type": "login", "user": own}
    service.write(type="denied", text="no")
    assert service.read() == {"type": "cancel"}
    service.write(type="ok")
    greeter.settled()
    click(200, 458)
    greeter.send("p", 5, 5)
    greeter.type("abc")
    back = switch(DEFAULTS)
    assert field(back[0]) == field(plain[0]), "something typed for the other account"

    # What cannot be used is ignored: the displays keep their own modes.
    one = lambda *entry: [("NATIVE-1", "Fixture 1", *entry)]
    unusable = {
        "another monitor": [("NATIVE-1", "Fixture 9", *PUBLISHED[0])],
        "another connector": [("NATIVE-2", "Fixture 1", *PUBLISHED[0])],
        "a mode it does not have": one(1600, 900, 1),
        "an impossible scale": one(1024, 768, 9),
        "a refused mode": one(800, 600, 1),
    }
    for name, outputs in unusable.items():
        publish(root, outputs=outputs)
        count = greeter.displays.count("enabled")
        key(DOWN)
        greeter.settled()
        assert corner(greeter.settled()) == corner(looks[0]), name
        assert (greeter.displays.count("refused") > 0) == (name == "a refused mode"), name
        # A refusal turns the displays off once, and they come back.
        assert greeter.displays.count("enabled") >= count + (2 if name == "a refused mode" else 0), name
        key(DOWN)
        assert corner(greeter.settled()) == corner(plain[0]), name
    publish(root, outputs=one(1280, 800, 1.5))
    # Another density alone turns no display off.
    count = greeter.displays.count("enabled")
    key(DOWN)
    greeter.sizes = (WIDTH, HEIGHT, 1.5), DEFAULTS[1]
    greeter.type("xyz")
    caret = typed(greeter.settled())
    key(TAB)
    assert typed(greeter.settled()) != caret
    click(200, 458)
    greeter.send("p", 5, 5)
    assert typed(greeter.settled()) == caret, "the field was missed"
    assert greeter.displays.count("enabled") == count
    service.sock.close()
    greeter.ended()

    # A look that cannot be read leaves the greeter's own.
    for name, theme in {"broken": '[theme]\nlock_bg = "broken"\n', "no theme": "", "too long": "[theme]\n" + "#" * 70000}.items():
        place = Path(f"{root}-{name.replace(' ', '-')}")
        place.mkdir(mode=0o700)
        publish(place, theme=theme)
        greeter = Greeter(binary, driver, place)
        greeter.key(DOWN)
        assert corner(greeter.settled()) == corner(plain[0]), name
        assert greeter.displays.count("enabled") == 2, name
        greeter.service.sock.close()
        greeter.ended()

    # The account of last time is there from the first picture. Its displays
    # may not start at all, here for want of a buffer of that size.
    for name, sizes, env in ("first", PUBLISHED, {}), ("no-start", DEFAULTS, dict(REDIWM_TEST_NO_BUFFER="640")):
        place = Path(f"{root}-{name}")
        state = place / "state/rediwm"
        state.mkdir(parents=True, mode=0o700)
        place.chmod(0o700)
        (state / "greeter.state").write_text(f"user={own}\n")
        publish(place)
        greeter = Greeter(binary, driver, place, **env)
        assert greeter.displays.count("enabled") == 2, "two modes at the start"
        greeter.sizes = sizes
        for display, look in enumerate(looks if sizes == PUBLISHED else plain):
            picture = greeter.settled(display)
            assert corner(picture) == corner(looks[display]), name
            if sizes == PUBLISHED:
                assert field(picture) == field(look), name
            # Drawn to the edge, so this is the size.
            assert picture[-1][-4:] == corner(picture), name
        greeter.type("right")
        greeter.key(ENTER)
        assert greeter.service.read() == {"type": "login", "user": own}
        greeter.service.sock.close()
        greeter.ended()


def check_never_shown(binary, driver, root):
    """Accepted, but nobody can see it: no claim that a display shows anything."""
    for name in ("seat", "displays", "displays while it is drawn"):
        greeter = Greeter(binary, driver, Path(f"{root}-{name.replace(' ', '-')}"))
        service = greeter.service
        greeter.type("right")
        greeter.key(ENTER)
        assert service.read()["type"] == "login"
        service.write(type="ok")
        assert service.read()["type"] == "start"
        if name == "seat":
            greeter.leave_seat()
        elif name == "displays":
            greeter.kept[0].sendall(b"0")
            greeter.seen("disabled", 2)
            time.sleep(.3)
        else:
            greeter.settled()
            greeter.displays.showing.clear()
        service.write(type="ok")
        if name.endswith("drawn"):
            time.sleep(.3)
            greeter.kept[0].sendall(b"0")
            time.sleep(1)
            greeter.displays.showing.set()
        assert service.quiet(1), ("reported without a display", name)
        if name.endswith("drawn"):
            greeter.kept[0].sendall(b"2")
            assert service.read() == {"type": "quiet"}, "a display is back and shows it"
        service.sock.close()
        assert greeter.process.wait(timeout=3) == 0, greeter.log.read_text()


def check_input(binary, driver, root, pictures):
    """Pointer, touch and held keys, on two displays with one focus."""
    greeter = Greeter(binary, driver, root)
    greeter.plug(MOUSE, TOUCHSCREEN)
    service, key, click = greeter.service, greeter.key, greeter.click
    accounts = login_accounts()
    greeter.send("p", 5, 5)
    greeter.settled()
    second = greeter.settled(1)
    if pictures:
        png(pictures / "greeter-second.png", second)
    greeter.type("xyz")
    assert field(greeter.settled(1)) != field(second), "the second display does not follow"
    caret = typed(greeter.settled())
    # The field, by pointer on the second display and by touch on the first.
    for display, touch in ((1, False), (0, True)):
        key(TAB)
        dots = typed(greeter.settled())
        assert dots != caret
        click(200, 458, display=display, touch=touch)
        greeter.send("p", 5, 5)
        assert typed(greeter.settled()) == caret, "a click or a tap does nothing"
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


def build_driver(tmp):
    driver = tmp / "kms_fixture.so"
    flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "libdrm", "libinput", "libseat"], text=True))
    if subprocess.run(["pkg-config", "--atleast-version=1.33.0", "libinput"]).returncode == 0:
        flags.append("-DREDIWM_LIBINPUT_133")
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", *flags, HERE / "kms_fixture.c", HERE / "input_fixture.c",
                    HERE / "gamma_fixture.c", HERE / "greeter_fixture.c", "-o", driver, "-ldl", "-lgbm"], check=True)
    return driver


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pictures", type=Path, help="Keep what the display showed here")
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    binary = args.binary.resolve(strict=True)
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        driver = build_driver(tmp)
        try:
            check_login(binary, driver, tmp / "login", args.pictures)
            check_given_up(binary, driver, tmp / "given-up")
            check_no_eye(binary, driver, tmp / "no-eye", args.pictures)
            check_last_words(binary, driver, tmp / "last-words")
            check_unlocked_memory(binary, driver, tmp / "unlocked")
            check_accounts(binary, driver, tmp / "accounts", args.pictures)
            check_never_shown(binary, driver, tmp / "never-shown")
            check_input(binary, driver, tmp / "input", args.pictures)
            check_lost_service(binary, driver, tmp / "lost")
        finally:
            Machine.stop_all()
    print(f"{binary}: signed in through a simulated rediwm-dm, and nothing typed was kept or shown")


if __name__ == "__main__":
    main()
