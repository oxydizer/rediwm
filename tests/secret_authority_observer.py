#!/usr/bin/env python3
"""Actual private-bus login-manager observation transport; no host bus."""
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time


MODES = ("events", "wrong_sender", "wrong_serial", "wrong_path",
         "wrong_identity", "inactive", "stale_reply", "denied_subscription",
         "disconnect", "sleep_owner_loss", "sleep_malformed", "sleep_disconnect", "query_disconnect")


def stop(process):
    if process is None or process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def run(binary, mode):
    # Never inherit a host bus selection. The executable independently
    # requires the exact disposable address and runtime directory.
    env = dict(os.environ)
    for key in ("DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS",
                "WAYLAND_DISPLAY", "WAYLAND_SOCKET"):
        env.pop(key, None)
    with tempfile.TemporaryDirectory(prefix="rediwm-authority-observer-") as directory:
        root = Path(directory)
        address = "unix:path=" + str(root / "bus")
        deny = (
            '<deny send_destination="org.freedesktop.DBus" '
            'send_interface="org.freedesktop.DBus" send_member="AddMatch"/>'
            if mode == "denied_subscription" else ""
        )
        # The explicit unrequested-reply policy lets the wrong-sender and
        # wrong-serial malicious mock return traffic onto this private bus,
        # never a system/user bus. The observer itself must reject it.
        config = root / "bus.conf"
        config.write_text(f"""<busconfig>
  <type>session</type>
  <listen>{address}</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/>
    <allow receive_sender="*"/>
    <allow own="*"/>
    <allow send_type="method_return" send_requested_reply="false"/>
    <allow receive_type="method_return" receive_requested_reply="false"/>
    {deny}
  </policy>
</busconfig>
""")
        bus = fixture = None
        log = root / "bus.log"
        with log.open("wb") as errors:
            try:
                bus = subprocess.Popen(
                    ["dbus-daemon", "--nofork", f"--config-file={config}"],
                    env=env, stdout=subprocess.DEVNULL, stderr=errors,
                )
                deadline = time.monotonic() + 10
                while not (root / "bus").exists() and time.monotonic() < deadline:
                    assert bus.poll() is None, log.read_text()
                    time.sleep(.025)
                assert (root / "bus").exists(), log.read_text()
                fixture = subprocess.Popen(
                    [binary, "--fixture-bus", address, "--fixture-dir", str(root),
                     "--mode", mode], env=env,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                )
                if mode in ("disconnect", "sleep_disconnect", "query_disconnect"):
                    assert select.select([fixture.stdout], [], [], 15)[0], "no observed state before disconnect"
                    assert fixture.stdout.readline() == (b"QUERY_PENDING\n" if mode == "query_disconnect" else b"OBSERVED\n")
                    stop(bus)  # actual EOF on the observer connection
                out, err = fixture.communicate(timeout=45)
                assert fixture.returncode == 0, (mode, out.decode(errors="replace"),
                                                  err.decode(errors="replace"), log.read_text())
                line = out.decode().strip()
                assert line.startswith(f"PASS {mode} "), (mode, line, err)
                print(line)
            finally:
                stop(fixture)
                stop(bus)


if __name__ == "__main__":
    assert len(sys.argv) == 2
    binary = str(Path(sys.argv[1]).resolve())
    for mode in MODES:
        run(binary, mode)
    print(f"PASS: {len(MODES)} actual private-bus authority observer scenarios; no positive input proof")
