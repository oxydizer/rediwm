#!/usr/bin/env python3
"""Actual private-bus login-manager observation transport; no host bus."""
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time


MODES = ("relay_delay_replace", "relay_delay_async", "relay_delay_session", "relay_delay_lock", "relay_delay_sleep", "relay_delay_owner", "relay_delay_disconnect", "relay_delay_timeout", "relay_delay_wrong", "relay_delay_reader", "relay_delay_stale",
         "relay_session", "relay_lock", "relay_sleep", "relay_owner", "relay_disconnect", "relay_lease", "relay_stale",
         "events", "wrong_sender", "wrong_serial", "wrong_path",
         "wrong_identity", "wrong_seat", "foreign_seat", "seat_sender", "seat_missing", "seat_lock",
         "inactive", "stale_reply", "denied_subscription",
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
        control = peer = None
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
                if mode in ("relay_session", "relay_delay_session", "relay_delay_async", "relay_delay_replace"):
                    compositor = root / "rediwm-secret-compositor-fixture"
                    compositor.write_text(f"#!{sys.executable}\n" + r"""
import os, socket
channel = socket.socket(fileno=int(os.environ["REDIWM_SESSION_FD"]))
assert os.environ["REDIWM_SECRET_LIFECYCLE"] == "1"
channel.sendall(b'{"WAYLAND_DISPLAY":"synthetic-only","XDG_CURRENT_DESKTOP":"rediwm"}')
assert channel.recv(32) == b"ready"
channel.sendall(b"unlocked")
assert os.read(0, 1) == b"x"
""")
                    if mode in ("relay_delay_async", "relay_delay_replace"):
                        control, peer = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
                        control.settimeout(15)
                        with compositor.open("a") as script:
                            if mode == "relay_delay_replace":
                                # No ready reply may precede the barrier refusal.
                                script.write(r"""
channel.sendall(b'{"WAYLAND_DISPLAY":"replacement-only","XDG_CURRENT_DESKTOP":"rediwm"}')
channel.sendall(b"x11-stopped")
""")
                            script.write(r"""
channel.sendall(b"secret-retire-barrier")
assert channel.recv(64) == b"secret-retire-refused"
os.write(2, b"REFUSED\n")
assert os.read(0, 1) == b"x"
""")
                    compositor.chmod(0o700)
                fixture = subprocess.Popen(
                    [binary, "--fixture-bus", address, "--fixture-dir", str(root),
                     "--mode", mode], env=env,
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=peer or subprocess.PIPE,
                )
                if mode in ("relay_session", "relay_delay_session", "relay_delay_async", "relay_delay_replace"):
                    # The compositor stays alive until the owned lifecycle
                    # endpoint closes. Process exit cannot drive revocation.
                    if control is not None:
                        peer.close()
                        assert control.recv(128) == b"SINK_WAITING\n"
                        fixture.stdin.write(b"x")
                        fixture.stdin.flush()
                        assert control.recv(128) == b"REFUSED\n"
                        control.sendall(b"y")
                        marker = control.recv(128)
                    else:
                        assert select.select([fixture.stderr], [], [], 15)[0], "sink still running"
                        marker = fixture.stderr.readline()
                    assert marker == b"SINK_CLOSED\n", marker
                    fixture.stdin.write(b"x")
                    fixture.stdin.flush()
                if mode in ("relay_delay_disconnect", "relay_disconnect", "disconnect", "sleep_disconnect", "query_disconnect"):
                    assert select.select([fixture.stdout], [], [], 15)[0], "no observed state before disconnect"
                    assert fixture.stdout.readline() == (b"QUERY_PENDING\n" if mode == "query_disconnect" else b"OBSERVED\n")
                    stop(bus)  # actual EOF on the observer connection
                out, err = fixture.communicate(timeout=45)
                assert fixture.returncode == 0, (mode, out.decode(errors="replace"),
                                                  (err or b"").decode(errors="replace"), log.read_text())
                line = out.decode().strip()
                assert line.startswith(f"PASS {mode} "), (mode, line, err)
                print(line)
            finally:
                if control is not None:
                    control.close()
                    peer.close()
                stop(fixture)
                stop(bus)


if __name__ == "__main__":
    assert sys.argv[2:] in ([], ["--offline"])
    binary = str(Path(sys.argv[1]).resolve())
    with tempfile.TemporaryDirectory(prefix="rediwm-authority-observer-") as root:
        subprocess.run([binary, "--fixture-bus", f"unix:path={root}/bus", "--fixture-dir",
                        root, "--mode", "offline"], timeout=10, check=True)
        print("PASS offline delay custody, lease, generation, lock, suspend and publication revocation")
    if sys.argv[2:]:
        sys.exit(0)
    if sys.platform.startswith("linux"):
        MODES += ("relay_route_generation",
                  "relay_route_child",
                  "relay_route_topology",
                  "relay_route_seat",
                  "relay_route_lock",
                  "relay_route_observer")
    for mode in MODES:
        run(binary, mode)
    print(f"PASS: {len(MODES)} actual private-bus authority observer scenarios; no positive input proof")
