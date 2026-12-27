#!/usr/bin/env python3
"""Exercise the production native portal backend on a fresh private bus."""
import json
import os
import select
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from xml.sax.saxutils import escape

from settings_portal import BACKEND, IMPL_IFACE, busctl, wait_for, SettingChangedWatcher


def has_owner():
    result = subprocess.run(
        ["busctl", "--user", "call", "org.freedesktop.DBus",
         "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
         "s", BACKEND], capture_output=True, text=True, timeout=5, check=True)
    return result.stdout.strip() == "b true"


def owner():
    result = subprocess.run(
        ["busctl", "--user", "call", "org.freedesktop.DBus",
         "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner",
         "s", BACKEND], capture_output=True, text=True, timeout=5, check=True)
    return result.stdout.strip()


def scheme():
    return busctl(BACKEND, IMPL_IFACE, "Read", "ss",
                  "org.freedesktop.appearance", "color-scheme").stdout.strip()


def write_config(path, dark):
    candidate = path.with_suffix(".tmp")
    candidate.write_text(f"[compositor]\ndark_mode = {'true' if dark else 'false'}\n")
    candidate.replace(path)


CHOOSER = "org.freedesktop.impl.portal.FileChooser"
PORTAL_PATH = "/org/freedesktop/portal/desktop"
# Stands in for rediwm-files: records its request, then waits to be told what
# the person chose. Closing the dialog from outside ends it.
DIALOG = """#!%s
import os, sys, time
from pathlib import Path
home = Path(os.environ["HOME"])
assert sys.argv[1:] == ["--chooser-stdin"], sys.argv
(home / "request.tmp").write_text(sys.stdin.read())
(home / "request.tmp").rename(home / "request.json")
(home / "dialog.pid").write_text(str(os.getpid()))
while not (home / "answer.json").exists():
    time.sleep(0.02)
print((home / "answer.json").read_text(), end="")
"""


def ask(method, handle):
    return subprocess.Popen(
        ["busctl", "--user", "call", "--json=short", BACKEND, PORTAL_PATH, CHOOSER, method,
         "osssa{sv}", handle, "org.test.App", "", "Pick a file", "1", "multiple", "b", "true"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def answer(call):
    out, err = call.communicate(timeout=10)
    assert call.returncode == 0, err
    return json.loads(out)["data"]


def dialog(home):
    """The open dialog: its request and its process."""
    wait_for(lambda: (home / "dialog.pid").exists(), "the dialog started")
    pid = int((home / "dialog.pid").read_text())
    request = json.loads((home / "request.json").read_text())
    for name in ("dialog.pid", "request.json"):
        (home / name).unlink()
    return pid, request


def gone(pid):
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True


def choose(home):
    """What an app gets that asks for a file dialog."""
    chosen = home / "answer.json"
    version = busctl(BACKEND, "org.freedesktop.DBus.Properties", "Get", "ss", CHOOSER, "version").stdout.strip()
    assert version == "v u 3", version
    handle = PORTAL_PATH + "/request/test/%d"

    call = ask("OpenFile", handle % 1)
    pid, request = dialog(home)
    assert request["title"] == "Pick a file" and request["multiple"] and request["mode"] == "open", request
    chosen.write_text(json.dumps({"paths": ["/tmp/one file.txt"]}))
    code, results = answer(call)
    assert code == 0 and results["uris"]["data"] == ["file:///tmp/one%20file.txt"], (code, results)
    wait_for(lambda: gone(pid), "the finished dialog was reaped")
    chosen.unlink()

    call = ask("SaveFile", handle % 2)
    pid, request = dialog(home)
    assert request["mode"] == "save", request
    # The preference is answered while a dialog is open.
    assert scheme() == "v u 2", scheme()
    # Nobody but the app that asked may close it.
    other = subprocess.run(["busctl", "--user", "call", BACKEND, handle % 2,
                            "org.freedesktop.impl.portal.Request", "Close"], capture_output=True, text=True, timeout=5)
    assert other.returncode != 0 and not gone(pid), other
    # The app went away: so does its dialog.
    call.kill()
    call.communicate()
    wait_for(lambda: gone(pid), "the dialog of an app that left was closed")
    return handle


MANAGER = "org.freedesktop.FileManager1"


def show(method, *uris):
    return subprocess.run(["busctl", "--user", "call", MANAGER, "/org/freedesktop/FileManager1", MANAGER,
                           method, "ass", str(len(uris)), *uris, ""], capture_output=True, text=True, timeout=5)


def shown(process):
    assert select.select([process.stdout], [], [], 5)[0], "no folder was opened"
    return process.stdout.readline().decode().rstrip("\n")


def show_in_folder(primary):
    """A browser's "show in folder": one window for each folder."""
    assert show("ShowFolders", "file:///srv/a%20b").returncode == 0
    assert shown(primary) == "shown /srv/a b"
    assert show("ShowItems", "file:///srv/a/1", "file:///srv/b/2", "file:///srv/a/3").returncode == 0
    assert [shown(primary), shown(primary)] == ["shown /srv/a|/srv/a/1|/srv/a/3", "shown /srv/b|/srv/b/2"]
    # Not on this computer: nothing opens.
    assert show("ShowItems", "file://elsewhere/srv/a/1").returncode == 0


def close(process):
    if process.stdin:
        process.stdin.close()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait()
        raise
    assert process.returncode == 0, process.returncode


def run(exe, home):
    tools = home / "tools"
    tools.mkdir()
    program = tools / "rediwm-files"
    program.write_text(DIALOG % sys.executable)
    program.chmod(0o755)
    os.environ["PATH"] = f"{tools}{os.pathsep}{os.environ['PATH']}"
    assert not has_owner(), "test bus unexpectedly already has a Settings owner"
    config = home / "config.toml"
    other_config = home / "other.toml"
    write_config(config, False)
    write_config(other_config, True)
    env = {**os.environ, "HOME": str(home),
           "XDG_CONFIG_HOME": str(home), "XDG_DATA_HOME": str(home),
           "REDIWM_CONFIG": str(config),
           "REDIWM_NATIVE_SETTINGS_PORTAL_PRIVATE_TEST": "1"}
    primary = subprocess.Popen([exe], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    secondary = None
    watcher = None
    try:
        wait_for(has_owner, "native Settings own private name")
        assert scheme() == "v u 2", scheme()
        expected = 'a{sa{sv}} 1 "org.freedesktop.appearance" 1 "color-scheme" u 2'
        assert busctl(BACKEND, IMPL_IFACE, "ReadAll", "as", 0).stdout.strip() == expected
        assert busctl(BACKEND, IMPL_IFACE, "ReadAll", "as", 1, "org.freedesktop.*").stdout.strip() == expected
        assert busctl(BACKEND, IMPL_IFACE, "ReadAll", "as", 1, "org.gnome.*").stdout.strip() == "a{sa{sv}} 0"
        missing = busctl(BACKEND, IMPL_IFACE, "Read", "ss",
                         "org.gnome.desktop.interface", "gtk-theme", check=False)
        assert missing.returncode != 0, missing.stdout
        handle = choose(home)
        show_in_folder(primary)
        # Locked: no new dialog, and what was chosen in an open one stays here.
        call = ask("OpenFile", handle % 3)
        pid, _ = dialog(home)
        primary.stdin.write(b"l")
        primary.stdin.flush()
        time.sleep(0.2)
        refused = ask("OpenFile", handle % 4)
        _, error = refused.communicate(timeout=5)
        assert refused.returncode != 0 and "unavailable" in error, error
        refused = show("ShowFolders", "file:///srv")
        assert refused.returncode != 0 and "denied" in refused.stderr, refused
        assert not select.select([primary.stdout], [], [], 0.3)[0], "a folder opened behind the lock"
        (home / "answer.json").write_text(json.dumps({"paths": ["/tmp/secret"]}))
        assert answer(call) == [1, {}]
        (home / "answer.json").unlink()
        primary.stdin.write(b"u")
        primary.stdin.flush()
        original_owner = owner()
        secondary = subprocess.Popen([exe], env={**env, "REDIWM_CONFIG": str(other_config)}, stdin=subprocess.PIPE)
        time.sleep(0.5)
        assert owner() == original_owner and scheme() == "v u 2", "second service replaced owner"
        close(secondary)
        secondary = None
        watcher = SettingChangedWatcher(IMPL_IFACE)
        write_config(config, True)
        wait_for(lambda: scheme() == "v u 1", "native live dark preference")
        wait_for(lambda: watcher.values == [1], "one dark SettingChanged")
        write_config(config, True)
        time.sleep(0.5)
        assert watcher.values == [1], watcher.values
        write_config(config, False)
        wait_for(lambda: scheme() == "v u 2", "native live light preference")
        wait_for(lambda: watcher.values == [1, 2], "one light SettingChanged")
        # The session ends with a dialog open: it must not stay behind.
        last = ask("OpenFile", handle % 5)
        pid, _ = dialog(home)
    finally:
        if watcher:
            watcher.close()
        if secondary:
            close(secondary)
        close(primary)
    wait_for(lambda: not has_owner(), "orderly native Settings release")
    wait_for(lambda: gone(pid), "the open dialog ended with the session")
    last.communicate(timeout=5)
    print("native-settings-portal-PASS: real private bus, nonreplacement, live transitions, file dialogs, show in folder, ordered teardown")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: native_settings_portal.py FIXTURE")
    # These include the helpers called from settings_portal.py. Fail before
    # launching the daemon if the qualification closure omits a client tool.
    missing = [tool for tool in ("dbus-daemon", "dbus-monitor", "busctl")
               if shutil.which(tool) is None]
    if missing:
        raise SystemExit("native Settings portal test tools missing from PATH: " + ", ".join(missing))
    # Never reuse the invoking user's bus, even if environment is inherited.
    with tempfile.TemporaryDirectory(prefix="native-portal-") as directory:
        home = Path(directory)
        address = f"unix:path={home / 'bus'}"
        # Do not depend on /etc/dbus-1/session.conf or activate any host
        # services. The Nix qualification sandbox has no system bus config.
        config = home / "bus.conf"
        config.write_text(f"""<busconfig>
  <type>session</type>
  <listen>{escape(address)}</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow send_requested_reply="true"/>
    <allow receive_requested_reply="true"/>
    <allow own="*"/>
  </policy>
</busconfig>""")
        bus = subprocess.Popen(["dbus-daemon", "--nofork",
                                f"--config-file={config}", "--print-address=1"],
                               stdout=subprocess.PIPE, text=True)
        try:
            if not select.select([bus.stdout], [], [], 5)[0]:
                raise TimeoutError("private daemon did not publish an address")
            published = bus.stdout.readline().strip()
            assert published.startswith(address + ","), (published, bus.poll())
            os.environ["DBUS_SESSION_BUS_ADDRESS"] = published
            run(sys.argv[1], home)
        finally:
            bus.terminate()
            try:
                bus.wait(timeout=5)
            except subprocess.TimeoutExpired:
                bus.kill()
                bus.wait()
