"""A private message bus, and a service on it that answers what Clint may ask
systemd. Plain sockets, so it needs no D-Bus library. Never the host's bus."""
import itertools
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import threading

NAME = "org.freedesktop.systemd1"
PATH = "/org/freedesktop/systemd1"
SIZES = {"y": 1, "b": 4, "u": 4, "t": 8}
FORMATS = {"y": "B", "b": "I", "u": "I", "t": "Q"}


def split(signature):
    """The complete types in a signature."""
    found, at = [], 0
    while at < len(signature):
        end = at
        while signature[end] == "a":
            end += 1
        depth = 0
        while True:
            depth += {"(": 1, "{": 1, ")": -1, "}": -1}.get(signature[end], 0)
            end += 1
            if depth == 0:
                break
        found.append(signature[at:end])
        at = end
    return found


def alignment(kind):
    return SIZES.get(kind[0]) or {"s": 4, "o": 4, "a": 4, "g": 1, "v": 1}.get(kind[0], 8)


def put(out, kind, value):
    out += bytes(-len(out) % alignment(kind))
    if kind in SIZES:
        out += struct.pack("<" + FORMATS[kind], value)
    elif kind in "so":
        out += struct.pack("<I", len(value.encode())) + value.encode() + b"\0"
    elif kind == "g":
        out += bytes([len(value)]) + value.encode() + b"\0"
    elif kind == "v":
        put(out, "g", value[0])
        put(out, value[0], value[1])
    elif kind[0] == "a":
        length = len(out)
        out += bytes(4)
        out += bytes(-len(out) % alignment(kind[1:]))
        start = len(out)
        for item in value.items() if isinstance(value, dict) else value:
            put(out, kind[1:], item)
        out[length:length + 4] = struct.pack("<I", len(out) - start)
    else:
        for member, item in zip(split(kind[1:-1]), value):
            put(out, member, item)


def get(data, at, kind):
    at += -at % alignment(kind)
    if kind in SIZES:
        return struct.unpack_from("<" + FORMATS[kind], data, at)[0], at + SIZES[kind]
    if kind in "so":
        size = struct.unpack_from("<I", data, at)[0]
        return data[at + 4:at + 4 + size].decode(), at + 5 + size
    if kind == "g":
        return data[at + 1:at + 1 + data[at]].decode(), at + 2 + data[at]
    if kind == "v":
        inner, at = get(data, at, "g")
        return get(data, at, inner)
    if kind[0] == "a":
        size, items = struct.unpack_from("<I", data, at)[0], []
        at += 4
        at += -at % alignment(kind[1:])
        end = at + size
        while at < end:
            item, at = get(data, at, kind[1:])
            items.append(item)
        return items, at
    values = []
    for member in split(kind[1:-1]):
        value, at = get(data, at, member)
        values.append(value)
    return tuple(values), at


class Bus:
    def __init__(self, folder):
        self.path = Path(folder) / "system-bus"
        self.address = f"unix:path={self.path}"
        self.daemon = None

    def start(self):
        self.path.unlink(missing_ok=True)
        config = self.path.with_suffix(".conf")
        config.write_text(f"""<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>{self.address}</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/></policy></busconfig>
""")
        self.daemon = subprocess.Popen(["dbus-daemon", f"--config-file={config}", "--nofork", "--nopidfile", "--print-address=1"], stdout=subprocess.PIPE)
        assert select.select([self.daemon.stdout], [], [], 5)[0] and self.daemon.stdout.readline(), "no private bus"

    def stop(self):
        if self.daemon:
            self.daemon.kill()
            self.daemon.wait()
            self.daemon.stdout.close()
        self.daemon = None


class Systemd:
    """`units`: name -> [description, active, sub, startup, start time in µs].
    A unit whose active state is None has a file and is not loaded."""

    def __init__(self, bus, units, hold=(), refuse=()):
        self.units, self.calls, self.held, self.hold = units, [], [], set(hold)
        self.refuse = set(refuse)
        self.lock, self.serials = threading.Lock(), itertools.count(1)
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.connect(str(bus.path))
        self.sock.sendall(b"\0AUTH EXTERNAL " + str(os.getuid()).encode().hex().encode() + b"\r\n")
        assert self.sock.recv(1000).startswith(b"OK")
        self.sock.sendall(b"BEGIN\r\n")
        for member, signature, body in (("Hello", "", ()), ("RequestName", "su", (NAME, 0))):
            self.send(1, {1: ("o", "/org/freedesktop/DBus"), 2: ("s", "org.freedesktop.DBus"), 3: ("s", member), 6: ("s", "org.freedesktop.DBus")}, signature, body)
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def send(self, kind, fields, signature="", body=()):
        data = bytearray()
        for member, value in zip(split(signature), body):
            put(data, member, value)
        if signature:
            fields = {**fields, 8: ("g", signature)}
        with self.lock:
            head = bytearray(struct.pack("<BBBBII", ord("l"), kind, 0, 1, len(data), next(self.serials)))
            put(head, "a(yv)", list(fields.items()))
            head += bytes(-len(head) % 8)
            self.sock.sendall(head + data)

    def object(self, unit):
        return f"{PATH}/unit/u{list(self.units).index(unit)}"

    def changed(self, unit, active, sub):
        self.units[unit][1:3] = [active, sub]
        self.send(4, {1: ("o", self.object(unit)), 2: ("s", "org.freedesktop.DBus.Properties"), 3: ("s", "PropertiesChanged")}, "sa{sv}as",
                  (NAME + ".Unit", {"ActiveState": ("s", active), "SubState": ("s", sub)}, []))

    def reloaded(self):
        self.send(4, {1: ("o", PATH), 2: ("s", NAME + ".Manager"), 3: ("s", "Reloading")}, "b", (False,))

    def release(self):
        self.hold.clear()
        while self.held:
            self.answer(*self.held.pop(0))

    def count(self, method):
        return self.calls.count(method)

    def answer(self, fields, args, serial):
        reply = {5: ("u", serial), 6: ("s", fields[7])}
        member, path = fields[3], fields[1]
        loaded = {name: row for name, row in self.units.items() if row[1] is not None}
        unit = next((row for name, row in loaded.items() if self.object(name) == path), None)
        if member in self.refuse:
            self.send(3, {**reply, 4: ("s", "org.example.Refused")})
        elif member in ("EnableUnitFiles", "DisableUnitFiles"):
            enable = member == "EnableUnitFiles"
            assert args == ([["beta.service"], False, False] if enable else [["beta.service"], False]), args
            self.units["beta.service"][3] = "enabled" if enable else "disabled"
            if enable:
                self.send(2, reply, "ba(sss)", (True, []))
            else:
                self.send(2, reply, "a(sss)", ([],))
        elif member in ("Subscribe", "Unsubscribe", "Reload"):
            self.send(2, reply)
        elif member == "ListUnits":
            self.send(2, reply, "a(ssssssouso)", ([(name, row[0], "loaded", row[1], row[2], "", self.object(name), 0, "", "/") for name, row in loaded.items()],))
        elif member == "ListUnitFiles":
            self.send(2, reply, "a(ss)", ([("/usr/lib/systemd/system/" + name, row[3]) for name, row in self.units.items()],))
        elif member == "Get" and unit:
            value = {"Type": ("s", "simple"), "Transient": ("b", False), "TriggeredBy": ("as", ["alpha.socket"] if unit[0] == "Alpha" else [])}[args[1]]
            self.send(2, reply, "v", (value,))
        elif member == "GetAll" and path == PATH:
            self.send(2, reply, "a{sv}", ({"FinishTimestampMonotonic": ("t", 3500000)},))
        elif member == "GetAll" and unit:
            times = {"InactiveExitTimestampMonotonic": ("t", 1000000 if unit[4] else 0), "ActiveEnterTimestampMonotonic": ("t", 1000000 + unit[4] if unit[4] else 0)}
            self.send(2, reply, "a{sv}", (times,))
        else:
            self.send(3, {**reply, 4: ("s", "org.freedesktop.DBus.Error.AccessDenied")}, "s", ("not in this fixture",))

    def exactly(self, size):
        data = b""
        while len(data) < size:
            got = self.sock.recv(size - len(data))
            if not got:
                raise EOFError
            data += got
        return data

    def run(self):
        try:
            while True:
                head = self.exactly(16)
                size, serial, fields_size = struct.unpack("<III", head[4:16])
                rest = self.exactly(fields_size + -fields_size % 8 + size)
                fields = dict(get(head + rest, 12, "a(yv)")[0])
                if head[1] != 1:
                    continue
                body, at, args = rest[len(rest) - size:], 0, []
                for member in split(fields.get(8, "")):
                    value, at = get(body, at, member)
                    args.append(value)
                self.calls.append(fields[3])
                if head[2] & 1:
                    continue  # no answer wanted
                if fields[3] in self.hold:
                    self.held.append((fields, args, serial))
                else:
                    self.answer(fields, args, serial)
        except (EOFError, OSError):
            pass

    def leave(self):
        self.sock.shutdown(socket.SHUT_RDWR)
        self.thread.join(5)
        self.sock.close()
