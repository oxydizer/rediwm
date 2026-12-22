#!/usr/bin/env python3
"""Private-bus smoke for the noninstalled RediWM Secret Service fixture."""
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import time

SERVICE = "org.rediwm.SecretService.Fixture"
PATH = "/org/freedesktop/secrets"
INTERFACE = "org.freedesktop.Secret.Service"


def run(binary, libsecret):
    if libsecret and shutil.which("secret-tool") is None:
        raise SystemExit("Install libsecret (secret-tool) to run the interoperability check")
    with tempfile.TemporaryDirectory(prefix="rediwm-secret-service-") as directory:
        path = Path(directory)
        env = dict(os.environ, HOME=directory, XDG_RUNTIME_DIR=directory,
                   XDG_CONFIG_HOME=str(path / "config"), XDG_DATA_HOME=str(path / "data"),
                   XDG_CACHE_HOME=str(path / "cache"), XDG_STATE_HOME=str(path / "state"))
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)
        address = f"unix:path={path / 'bus'}"
        config = path / "bus.conf"
        # Standalone bus with no activation directories or systemd integration.
        config.write_text(f"""<busconfig>
  <type>session</type>
  <listen>{address}</listen>
  <auth>EXTERNAL</auth>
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
                with subprocess.Popen([binary, "--fixture-bus", address], env=env) as daemon:
                    try:
                        smoke(daemon, address)
                        if libsecret:
                            round_trip(dict(env, DBUS_SESSION_BUS_ADDRESS=address,
                                            SECRET_BACKEND="service", SECRET_SERVICE_BUS_NAME=SERVICE))
                    finally:
                        daemon.terminate()
                        daemon.wait(timeout=5)
            finally:
                bus.terminate()
                bus.wait(timeout=5)


def smoke(daemon, address):
    def call(member, *args):
        return subprocess.run(
            ["gdbus", "call", "--address", address, "--dest", SERVICE,
             "--object-path", PATH, "--method", f"{INTERFACE}.{member}", "--timeout", "2", *args],
            capture_output=True, text=True, timeout=4,
        )

    for _ in range(50):
        assert daemon.poll() is None, "fixture daemon exited before claiming its test name"
        reply = call("ReadAlias", "default")
        if reply.returncode == 0:
            break
        time.sleep(0.04)
    assert reply.returncode == 0, reply.stderr
    assert f"'{PATH}/collection/session'" in reply.stdout, reply.stdout
    # Each gdbus call is a different bus peer. More calls than the fixture
    # session limit verify that NameOwnerChanged actually retires the sessions.
    for _ in range(24):
        reply = call("OpenSession", "plain", "<''>")
        assert reply.returncode == 0 and f"'{PATH}/session/" in reply.stdout, reply.stderr
    reply = call("OpenSession", "unknown-for-fixture", "<''>")
    assert reply.returncode != 0 and "org.freedesktop.DBus.Error.NotSupported" in reply.stderr, reply
    print("PASS: private-bus alias, session negotiation and disconnect retirement")


def round_trip(env):
    # A real libsecret consumer. The isolated session bus has no activation
    # entries and only the fixture name can serve these synthetic values.
    def client(args, value=None):
        return subprocess.run(["secret-tool", *args], env=env, input=value,
                              capture_output=True, timeout=8)

    attributes = ["rediwm-fixture", "native-libsecret"]
    missing = client(["lookup", *attributes])
    assert missing.returncode == 1 and not missing.stdout and not missing.stderr, missing.stderr
    for value in (b"RediWM synthetic fixture 1", b"RediWM synthetic fixture 2"):
        stored = client(["store", "--label=RediWM fixture", *attributes], value)
        assert stored.returncode == 0, stored.stderr
        fetched = client(["lookup", *attributes])
        assert fetched.returncode == 0, fetched.stderr
        assert fetched.stdout == value, "libsecret did not return the exact fixture value"
    print("PASS: libsecret store, lookup and replacement on the private fixture bus")


if __name__ == "__main__":
    run(sys.argv[1], "--libsecret" in sys.argv[2:])
