#!/usr/bin/env python3
"""rediwm-gsettings never stores an older proxy over a newer one."""
import configparser
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def text(value, size):
    return {"bytes": list(value.encode().ljust(size, b"\0")), "len": len(value)}


def manual(host):
    empty = {"host": text("", 128), "port": 0}
    return json.dumps({"mode": "manual", "http": {"host": text(host, 128), "port": 3128}, "https": empty, "socks": empty})


def run(helper, tmp):
    config, runtime = tmp / "config", tmp / "runtime"
    config.mkdir()
    runtime.mkdir()
    env = dict(os.environ, XDG_CONFIG_HOME=str(config), XDG_RUNTIME_DIR=str(runtime), GSETTINGS_BACKEND="keyfile", DBUS_SESSION_BUS_ADDRESS="")
    keyfile = config / "glib-2.0/settings/keyfile"

    def start(host, applied):
        process = subprocess.Popen([helper, "write-proxy", str(applied)], env=env, stdin=subprocess.PIPE, text=True, stderr=subprocess.DEVNULL)
        process.stdin.write(manual(host))
        process.stdin.close()
        return process

    def saved():
        parser = configparser.ConfigParser(interpolation=None)
        parser.read(keyfile)
        assert parser.get("system/proxy", "mode") == "'manual'"
        return parser.get("system/proxy/http", "host").strip("'")

    if subprocess.run([helper, "read-proxy"], env=env, capture_output=True, check=True).stdout == b"":
        print("SKIP proxy store: gsettings-desktop-schemas is not installed")
        return
    assert start("first.test", 100).wait(10) == 0 and saved() == "first.test"
    # What a closing window still had to do comes after the next window's.
    assert start("second.test", 300).wait(10) == 0 and saved() == "second.test"
    assert start("late.test", 200).wait(10) == 0 and saved() == "second.test"
    # Both at work: the later one waits, and wins in either order.
    lock = os.open(runtime / "rediwm-proxy.lock", os.O_RDWR)
    fcntl.flock(lock, fcntl.LOCK_EX)
    waiting = [start("newest.test", 500), start("older.test", 400)]
    time.sleep(.3)
    assert all(process.poll() is None for process in waiting) and saved() == "second.test"
    fcntl.flock(lock, fcntl.LOCK_UN)
    assert [process.wait(10) for process in waiting] == [0, 0] and saved() == "newest.test"
    # A value was taken, and its process ended before it was stored. An older
    # one does not come after it, and the next one does.
    (runtime / "rediwm-proxy.lock").write_text("%020d" % 550)
    assert start("older.test", 540).wait(10) == 0 and saved() == "newest.test"
    assert start("next.test", 560).wait(10) == 0 and saved() == "next.test"
    # Whoever cannot read the note stores nothing.
    for note in ("half a no", "550", "%021d" % 550, "+%019d" % 550):
        (runtime / "rediwm-proxy.lock").write_text(note)
        assert start("unordered.test", 570).wait(10) != 0 and saved() == "next.test", note
    (runtime / "rediwm-proxy.lock").write_text("")
    # One that hangs ends by itself, and is no success.
    fcntl.flock(lock, fcntl.LOCK_EX)
    began = time.monotonic()
    assert start("stuck.test", 600).wait(10) != 0 and 1 < time.monotonic() - began < 4
    os.close(lock)
    assert saved() == "next.test"
    print("PASS proxy store: in order and bounded, also with two windows")


with tempfile.TemporaryDirectory() as directory:
    run(sys.argv[1], Path(directory))
