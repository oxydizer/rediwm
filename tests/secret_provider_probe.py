#!/usr/bin/env python3
"""Check provider discovery without activating a synthetic service."""
import ctypes as C
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def check_private_claim_race(address, probe, expected_after):
    """Two explicit private-bus peers prove no queue and no replacement."""
    gio = C.CDLL(os.environ.get("REDIWM_TEST_LIBGIO", "libgio-2.0.so.0"))
    P, S = C.c_void_p, C.c_char_p
    def bind(name, result, *args):
        function = getattr(gio, name)
        function.restype, function.argtypes = result, args
        return function
    connect = bind("g_dbus_connection_new_for_address_sync", P, S, C.c_int, P, P, P)
    request = bind("g_dbus_connection_call_sync", P, P, S, S, S, S, P, P, C.c_int, C.c_int, P, P)
    parse = bind("g_variant_parse", P, P, S, P, P, P)
    sink = bind("g_variant_ref_sink", P, P)
    get_child = bind("g_variant_get_child_value", P, P, C.c_size_t)
    uint = bind("g_variant_get_uint32", C.c_uint, P)
    unref = bind("g_variant_unref", None, P)
    close = bind("g_dbus_connection_close_sync", C.c_int, P, P, P)
    object_unref = bind("g_object_unref", None, P)
    def peer():
        connection = connect(address.encode(), 1 | 8, None, None, None)
        assert connection, "could not connect to isolated bus"
        return connection
    def claim(connection):
        # Exactly DO_NOT_QUEUE, no ALLOW_REPLACEMENT or REPLACE_EXISTING.
        # The standard name exists only on the temporary fixture bus.
        args = sink(parse(None, b"('org.freedesktop.secrets', uint32 4)", None, None, None))
        assert args
        result = request(connection, b"org.freedesktop.DBus", b"/org/freedesktop/DBus",
                         b"org.freedesktop.DBus", b"RequestName", args, None, 0, 2000, None, None)
        unref(args)
        assert result, "private name claim failed"
        value = get_child(result, 0)
        code = uint(value)
        unref(value)
        unref(result)
        return code
    first = peer()
    second = None
    try:
        second = peer()
        assert claim(first) == 1  # PRIMARY_OWNER
        assert probe() == "running"
        assert claim(second) == 3  # EXISTS, not queued
        assert probe() == "running"
        assert close(first, None, None)
        object_unref(first)
        first = None
        # A rejected contender must not silently acquire ownership when
        # the first fixture disconnects.
        assert probe() == expected_after
    finally:
        for connection in (first, second):
            if connection:
                close(connection, None, None)
                object_unref(connection)


def run(binary, activatable):
    with tempfile.TemporaryDirectory(prefix="rediwm-provider-probe-") as directory:
        path = Path(directory)
        env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(path / "config"), XDG_DATA_HOME=str(path / "data"))
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        address = f"unix:path={path / 'bus'}"
        services = path / "services"
        services.mkdir()
        marker = path / "activated"
        if activatable:
            script = path / "start-provider"
            script.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
            script.chmod(0o700)
            (services / "org.freedesktop.secrets.service").write_text(
                f"[D-BUS Service]\nName=org.freedesktop.secrets\nExec={script}\n"
            )
        config = path / "bus.conf"
        config.write_text(f"""<busconfig>
  <type>session</type>
  <listen>{address}</listen>
  <auth>EXTERNAL</auth>
  <servicedir>{services}</servicedir>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own="*"/>
  </policy>
</busconfig>
""")
        with subprocess.Popen(
            ["dbus-daemon", "--nofork", f"--config-file={config}"], env=env
        ) as bus:
            try:
                for _ in range(100):
                    if (path / "bus").exists():
                        break
                    assert bus.poll() is None, "private bus could not start"
                    time.sleep(0.025)
                assert (path / "bus").exists(), "private bus socket not created"
                expected = "activatable" if activatable else "absent"
                def probe():
                    result = subprocess.run([binary, "--fixture-bus", address], env=env,
                                            capture_output=True, text=True, timeout=20)
                    assert result.returncode == 0, result.stderr
                    return result.stdout.strip()
                for _ in range(2):
                    assert probe() == expected
                check_private_claim_race(address, probe, expected)
                assert not marker.exists(), "probe activated the provider"
            finally:
                bus.terminate()
                bus.wait(timeout=5)


if __name__ == "__main__":
    run(sys.argv[1], False)
    run(sys.argv[1], True)
    print("PASS: provider discovery, running owner, no-queue name contention and no activation")
