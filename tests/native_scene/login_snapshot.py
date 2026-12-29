#!/usr/bin/env python3
"""What a Clint session leaves for the login screen, read back by that screen.

Simulated displays, seat, supervisor and login service. The account's directory
is a private one in place of the system's, and only this user's."""
import argparse
import json
import os
from pathlib import Path
import socket
import struct
import tempfile
import time

from greeter import DEFAULTS, DOWN, Greeter, Machine, build_driver, login_accounts, png
from ipc_client import IPCClient
from settings_app import Clint, KEYBOARD, wait

LOOKS = {
    "one": dict(lock_bg="#203040", picture=(0x80, 0x60, 0x20), outputs=((1024, 768, 1.25), (640, 480, 1.5))),
    "two": dict(lock_bg="#402030", picture=(0x20, 0x60, 0x80), outputs=((1280, 800, 1.5), (1024, 768, 1))),
}


def configure(path, look, more=""):
    """Replaces the file, as Settings does."""
    picture = path.with_name(f"{look['lock_bg'][1:]}.png")
    if not picture.exists():
        r, g, b = look["picture"]
        png(picture, [bytes((b, g, r, 255)) * 64] * 40)
    outputs = "".join(f'[[outputs]]\nname = "NATIVE-{i}"\nwidth = {w}\nheight = {h}\nrefresh_mhz = 60000\nscale = {scale}\n'
                      for i, (w, h, scale) in enumerate(look["outputs"], 1))
    new = path.with_name("new.toml")
    new.write_text(f'[compositor]\nwallpaper = "{picture}"\n[theme]\nlock_bg = "{look["lock_bg"]}"\n{outputs}{more}')
    new.replace(path)


class Desktop(Machine):
    """Clint as its supervisor starts it for a login."""

    def __init__(self, binary, driver, root, look, accepted=True, prepare=lambda directory: None, **env):
        super().__init__(root)
        (root / "Desktop").mkdir()
        self.directory = root / f"appearance/{os.getuid()}"
        self.directory.mkdir(parents=True)
        self.directory.chmod(0o755)
        prepare(self.directory)
        self.config = root / "config.toml"
        configure(self.config, look)
        self.reports, endpoint = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        self.reports.settimeout(10)
        login = dict(REDIWM_LOGIN_SESSION="1", REDIWM_SESSION_PRIMARY="1", REDIWM_SESSION_FD=str(endpoint.fileno()),
                     REDIWM_NATIVE_CARD="/dev/dri/card9999", REDIWM_TEST_CARD="/dev/dri/card9999", REDIWM_CONFIG=str(self.config),
                     REDIWM_TEST_NO_AUDIO="1", REDIWM_TEST_NO_LOGIN_MANAGER="1", REDIWM_APP_SCOPES="0")
        login.update(env)
        self.run([binary], driver, endpoint, **{name: value for name, value in login.items() if value is not None})
        ready = json.loads(self.reports.recv(16384))
        assert not self.files(), "published before the supervisor accepted the session"
        if accepted:
            self.reports.sendall(b"ready")
            self.socket = root / f"runtime/rediwm-{ready['WAYLAND_DISPLAY']}.sock"
            wait(lambda: self.alive() and "native session ready on" in self.log.read_text(), "the session")
            self.plug(KEYBOARD)
        else:
            self.reports.close()

    def files(self):
        while True:
            try:
                return {path.name: path.read_bytes() for path in self.directory.iterdir()}
            except FileNotFoundError:  # It took its place just now.
                pass

    def ends(self):
        self.process.terminate()
        assert self.process.wait(timeout=6) == 0, self.log.read_text()
        text = self.log.read_text()
        assert "panic" not in text and "leak" not in text, text


def expected(look):
    lines = []
    for i, (width, height, scale) in enumerate(look["outputs"], 1):
        identity = 0xcbf29ce484222325
        for byte in f"Dell Inc.\0Fixture {i}\0\0".encode():
            identity = (identity ^ byte) * 0x100000001b3 % (1 << 64)
        lines.append(f"NATIVE-{i} {identity:016x} {width} {height} 60000 203 off {scale}\n")
    r, g, b = look["picture"]
    return ("rediwm-hdr 3\n" + "".join(lines)).encode(), b"RWA1" + struct.pack("<II", 64, 40) + bytes((b, g, r, 255)) * 64 * 40


def published(desktop, look):
    """All three files are this look's, whole, and nothing else is there."""
    background = 'lock_bg = "rgba({},{},{},1.000)"'.format(*bytes.fromhex(look["lock_bg"][1:]))

    def complete():
        files = desktop.files()
        return set(files) == {"theme.toml", "wallpaper.argb", "hdr"} and (files["hdr"], files["wallpaper.argb"]) == expected(look) and \
            background.encode() in files["theme.toml"]
    try:
        wait(lambda: desktop.alive() and complete(), "the look")
    except AssertionError:
        raise AssertionError({name: data[:300] for name, data in desktop.files().items()}, desktop.log.read_text()[-1500:])
    for path in desktop.directory.iterdir():
        assert path.stat().st_mode & 0o777 == 0o644 and path.stat().st_uid == os.getuid()


def read_back(binary, driver, root, directory):
    """The login screen with only what the session left."""
    root.mkdir(mode=0o700)
    (root / "appearance").symlink_to(directory.parent)
    greeter = Greeter(binary, driver, root)
    plain = greeter.settled()
    count = greeter.displays.count("enabled")
    greeter.key(DOWN)
    time.sleep(.5)
    pictures = greeter.settled(), greeter.settled(1)
    modes = greeter.displays.count("enabled") - count
    greeter.service.sock.close()
    greeter.ended()
    return plain[2][8:12], pictures[0][2][8:12], modes


def check_published(desktop_binary, greeter_binary, driver, root):
    one, two = LOOKS["one"], LOOKS["two"]
    desktop = Desktop(desktop_binary, driver, root / "session", one)
    published(desktop, one)
    colors = {"one": read_back(greeter_binary, driver, root / "read-one", desktop.directory)}

    # Replaced, never rewritten: a login screen that is reading keeps the old.
    held = [(path.open("rb"), path.read_bytes()) for path in desktop.directory.iterdir()]
    configure(desktop.config, two)
    published(desktop, two)
    for file, before in held:
        assert file.read() == before, "changed under a reader"
        file.close()
    colors["two"] = read_back(greeter_binary, driver, root / "read-two", desktop.directory)

    # Nothing is written for a change that does not concern the login screen,
    # nor for a preview that nobody saved.
    stamps = lambda: {path.name: path.stat().st_mtime_ns for path in desktop.directory.iterdir()}
    before = stamps()
    configure(desktop.config, two, "[input]\nkey_repeat_rate = 44\n")
    clint = Clint(desktop.socket, desktop.config)
    wait(lambda: clint.state()["key_repeat_rate"] == 44, "the other setting")
    text = desktop.config.read_text()
    refusal = clint.ask({"preview": text.replace(two["lock_bg"], "#00ff00").replace("= 44", "= 45")})
    assert refusal is None, refusal
    wait(lambda: clint.state()["key_repeat_rate"] == 45, "the preview")
    time.sleep(.5)
    assert stamps() == before, "a preview, or nothing new, was published"
    assert clint.ask({"end_preview": {}}) is None
    wait(lambda: clint.state()["key_repeat_rate"] == 44, "the end of the preview")

    check_previews(desktop, two)

    # A display that goes proves nothing new: its entry stays.
    desktop.kept[0].sendall(b"1")
    wait(lambda: len(clint.state()["outputs"]) == 1, "one display")
    time.sleep(.5)
    assert desktop.files()["hdr"] == expected(two)[0]
    # Nor does another session in front, or the end.
    desktop.leave_seat()
    desktop.ends()
    published_files = desktop.files()
    assert published_files["hdr"] == expected(two)[0] and set(published_files) == {"theme.toml", "wallpaper.argb", "hdr"}

    # What the login screen made of it.
    plain = {plain for plain, _, _ in colors.values()}
    looks = {name: color for name, (_, color, _) in colors.items()}
    assert len(plain) == 1 and len({*plain, *looks.values()}) == 3, "the looks are not told apart"
    assert colors["one"][2] == 2, "the displays did not change with the account"


def check_previews(desktop, look):
    """Displays count when their settings are saved and they have shown them."""
    clint = Clint(desktop.socket, desktop.config)
    files = lambda: {path.name: (path.stat().st_mtime_ns, path.read_bytes()) for path in desktop.directory.iterdir()}
    base, before = desktop.config.read_text(), files()
    now = lambda: tuple((clint.output(name)["width"], clint.output(name)["height"], clint.output(name)["scale"]) for name in ("NATIVE-1", "NATIVE-2"))
    # Another scale, and another mode with it.
    for outputs in (((1280, 800, 1.25), look["outputs"][1]), ((1024, 768, 1.25), (640, 480, 1.5))):
        text = base
        for (w, h, scale), (width, height, wanted) in zip(look["outputs"], outputs):
            old = f"width = {w}\nheight = {h}\nrefresh_mhz = 60000\nscale = {scale}\n"
            assert text.count(old) == 1
            text = text.replace(old, f"width = {width}\nheight = {height}\nrefresh_mhz = 60000\nscale = {wanted}\n")
        # Its client leaves without a word.
        with IPCClient(desktop.socket) as other:
            assert clint.ask({"preview": text}, other) is None
            wait(lambda: now() == outputs, "the preview")
            time.sleep(.5)
            assert files() == before, "a preview was published"
        wait(lambda: now() == look["outputs"], "the saved settings")
        time.sleep(.5)
        assert files() == before, "written again"

    # Saved, but not on the displays yet.
    desktop.displays.showing.clear()
    changed = dict(look, outputs=((1280, 800, 1.25), look["outputs"][1]))
    configure(desktop.config, changed)
    wait(lambda: now() == changed["outputs"], "the new scale")
    time.sleep(.5)
    assert files() == before, "published before it was shown"
    desktop.displays.showing.set()
    published(desktop, changed)
    configure(desktop.config, look)
    published(desktop, look)


def check_killed(binary, driver, root):
    """A session that dies during a preview leaves what was saved."""
    one = LOOKS["one"]
    desktop = Desktop(binary, driver, root / "killed", one)
    published(desktop, one)
    clint = Clint(desktop.socket, desktop.config)
    assert clint.ask({"preview": desktop.config.read_text().replace("scale = 1.25", "scale = 2")}) is None
    wait(lambda: clint.output("NATIVE-1")["scale"] == 2, "the preview")
    time.sleep(.5)
    desktop.process.kill()
    desktop.process.wait()
    assert desktop.files()["hdr"] == expected(one)[0]


def check_refused(binary, driver, root):
    """Sessions that may not publish, and places nobody may trust."""
    def replaced(directory):
        directory.rmdir()
        other = directory.parent.parent / "elsewhere"
        other.mkdir()
        other.chmod(0o755)
        directory.symlink_to(other)

    cases = {
        "second login of the user": dict(REDIWM_SESSION_PRIMARY=None),
        "unverified login": dict(REDIWM_LOGIN_SESSION=None),
        "nested": dict(REDIWM_NESTED="1"),
        "others can write there": dict(prepare=lambda directory: directory.chmod(0o775)),
        "a link": dict(prepare=replaced),
        "not accepted": dict(accepted=False),
    }
    for name, options in cases.items():
        desktop = Desktop(binary, driver, root / name.replace(" ", "-"), LOOKS["one"], **options)
        if options.get("accepted", True):
            time.sleep(1.5)
            desktop.alive()
            desktop.ends()
        else:
            assert desktop.process.wait(timeout=10) != 0, "it goes on without its supervisor"
        assert not desktop.files(), name


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("desktop", type=Path)
    parser.add_argument("greeter", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    assert len(login_accounts()) > 1 and DEFAULTS, "needs a login account before the one that runs this"
    # A short path: Clint's socket is below it.
    with tempfile.TemporaryDirectory(prefix="s", dir="/tmp") as directory:
        tmp = Path(directory)
        driver = build_driver(tmp)
        try:
            check_published(args.desktop.resolve(strict=True), args.greeter.resolve(strict=True), driver, tmp)
            check_killed(args.desktop.resolve(strict=True), driver, tmp)
            check_refused(args.desktop.resolve(strict=True), driver, tmp)
        finally:
            Machine.stop_all()
    print(f"{args.desktop}: its look reached the login screen, and no other session's did")


if __name__ == "__main__":
    main()
