#!/usr/bin/env python3
"""Exercise the production native Settings portal on a fresh private bus."""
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
    assert not has_owner(), "test bus unexpectedly already has a Settings owner"
    config = home / "config.toml"
    other_config = home / "other.toml"
    write_config(config, False)
    write_config(other_config, True)
    env = {**os.environ, "HOME": str(home),
           "XDG_CONFIG_HOME": str(home), "XDG_DATA_HOME": str(home),
           "REDIWM_CONFIG": str(config),
           "REDIWM_NATIVE_SETTINGS_PORTAL_PRIVATE_TEST": "1"}
    primary = subprocess.Popen([exe], env=env, stdin=subprocess.PIPE)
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
    finally:
        if watcher:
            watcher.close()
        if secondary:
            close(secondary)
        close(primary)
    wait_for(lambda: not has_owner(), "orderly native Settings release")
    print("native-settings-portal-PASS: real private bus, nonreplacement, live transitions, ordered teardown")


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
