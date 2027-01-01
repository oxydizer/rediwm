#!/usr/bin/env python3
"""Exercise the real native supervisor without opening a DRM device.

A disposable fake compositor checks the actual environment and private
readiness channel, reports a locked crash, and requires the next generation
to receive the lock request before readiness. No display or login is claimed.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


FAKE = r'''
import fcntl, json, os, resource, signal, socket, struct
from pathlib import Path

resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
root = Path(os.environ["HOME"])
report = root / "generations.jsonl"
first = not report.exists()
# The replacement must never overlap its predecessor's lifetime.
lifetime = (root / "generation.lock").open("a")
fcntl.flock(lifetime, fcntl.LOCK_EX | fcntl.LOCK_NB)
channel = socket.socket(fileno=int(os.environ["REDIWM_SESSION_FD"]))
assert channel.getsockopt(socket.SOL_SOCKET, socket.SO_TYPE) == socket.SOCK_SEQPACKET
if hasattr(socket, "SO_PEERCRED"):
    pid, uid, _ = struct.unpack("3i", channel.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    assert pid == os.getppid() and uid == os.getuid()
channel.settimeout(10)
locked = False if first else channel.recv(32) == b"lock"
binary = Path(__file__).name
scenario = os.environ["TEST_NATIVE_SCENARIO"]
with report.open("a") as stream:
    stream.write(json.dumps({
        "pid": os.getpid(), "locked": locked, "binary": binary,
        "desktop": os.environ.get("XDG_CURRENT_DESKTOP"),
        "parent": os.environ.get("REDIWM_NATIVE_PARENT"),
        "card": os.environ.get("REDIWM_NATIVE_CARD"),
        "x11": os.environ.get("REDIWM_NATIVE_XWAYLAND"),
        "nested": os.environ.get("REDIWM_NESTED"),
        "login": os.environ.get("REDIWM_LOGIN_SESSION"),
        "primary": os.environ.get("REDIWM_SESSION_PRIMARY"),
    }) + "\n")
if not first and scenario == "fallback-stop":
    assert locked
    raise SystemExit(1)
if binary.endswith("-vulkan"):
    if scenario == "init-failure":
        raise SystemExit(1)
    if scenario != "no-renderer":
        channel.send(b"renderer-vulkan")
channel.send(json.dumps({
    "WAYLAND_DISPLAY": "native-session-" + str(os.getpid()),
    "DISPLAY": "", "REDIWM_SOCKET": ""
}).encode())
if first and scenario == "no-renderer":
    try:
        assert channel.recv(32) != b"ready"
    except ConnectionResetError:
        pass
    raise SystemExit(1)
assert channel.recv(32) == b"ready"
if first and scenario in ("success", "cancel"):
    if scenario == "cancel":
        channel.send(b"frame-pending")
        channel.send(b"frame-idle")
    raise SystemExit(0)
if first and scenario in ("runtime-loss", "fallback-stop", "timeout"):
    if scenario == "timeout":
        channel.send(b"frame-pending")
    else:
        channel.send(b"renderer-lost")
    # A reported failure must cause retirement even without child exit.
    signal.pause()
    raise AssertionError("supervisor did not retire failed sibling")
if first:
    channel.send(b"locked")
    os.kill(os.getpid(), signal.SIGABRT)
assert locked, "a locked compositor restarted without a lock request"
'''


def run(supervisor, args, *, card=None, parent=None, x11=None, scenario="default"):
    with tempfile.TemporaryDirectory(prefix="native-launch-") as folder:
        root = Path(folder)
        os.chmod(root, 0o700)
        executable = root / "rediwm-native-session"
        shutil.copy2(supervisor, executable)
        fake = root / "rediwm-native-desktop"
        fake.write_text(f"#!{sys.executable}\n" + FAKE)
        fake.chmod(0o700)
        shutil.copy2(fake, root / "rediwm-native-desktop-vulkan")
        env = {
            **os.environ,
            "HOME": folder,
            "TEST_NATIVE_SCENARIO": scenario,
            "XDG_RUNTIME_DIR": folder,
            "XDG_STATE_HOME": folder,
            # No real system/user bus is contacted by this fixture.
            "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={root / 'missing-system-bus'}",
            "DBUS_SESSION_BUS_ADDRESS": f"unix:path={root / 'missing-user-bus'}",
            # Inherited launch authority must be discarded by the supervisor.
            "REDIWM_NATIVE_PARENT": "stale-parent",
            "REDIWM_NATIVE_CARD": "/dev/dri/card9",
            "REDIWM_NATIVE_XWAYLAND": "gl",
            "REDIWM_NESTED": "1",
            "REDIWM_LOGIN_SESSION": "forged-session",
            "REDIWM_SESSION_PRIMARY": "1",
            "REDIWM_SESSION_FD": "99",
        }
        env.pop("WAYLAND_SOCKET", None)
        result = subprocess.run([executable, *args], env=env, text=True,
                                capture_output=True, timeout=30)
        log = (root / "rediwm-native/session.log").read_text()
        assert result.returncode == (1 if scenario == "fallback-stop" else 0), result.stderr + log
        if scenario == "timeout":
            assert "native Vulkan driver wait timed out" in log, log
        if scenario in ("runtime-loss", "fallback-stop", "timeout"):
            assert log.count("native Vulkan failed, restarting locked with GLES2") == 1, log
        rows = [json.loads(line) for line in (root / "generations.jsonl").read_text().splitlines()]
        default = "rediwm-native-desktop"
        expected = [default if scenario == "default" else default + "-vulkan"]
        if scenario not in ("success", "cancel"):
            expected.append(default)
        assert [r["binary"] for r in rows] == expected, rows
        assert len({r["pid"] for r in rows}) == len(rows), rows
        assert [r["locked"] for r in rows] == [False] + [True] * (len(rows) - 1), rows
        assert all(r["desktop"] == "rediwm" for r in rows), rows
        if scenario == "no-renderer":
            assert "refusing native readiness" in log, log
        for row in rows:
            assert row["card"] == card and row["parent"] == parent and row["x11"] == x11, row
            assert row["nested"] == ("1" if parent else None), row
            assert row["login"] is None and row["primary"] is None, row
        assert log.count("after compositor crash") == len(expected) - 1, log
        if card:
            assert "global activation disabled" in result.stderr, result.stderr
        else:
            assert "global activation disabled" not in result.stderr, result.stderr


def main():
    supervisor = Path(sys.argv[1]).resolve()
    run(supervisor, ["wayland-7"], parent="wayland-7")
    run(supervisor, ["--seat-card", "/dev/dri/card1"], card="/dev/dri/card1")
    if "--with-vulkan-sibling" in sys.argv[2:]:
        for scenario in ("success", "init-failure", "no-renderer", "crash",
                         "runtime-loss", "timeout", "cancel", "fallback-stop"):
            run(supervisor, ["--vulkan", "--seat-card", "/dev/dri/card1"],
                card="/dev/dri/card1", scenario=scenario)
    if "--with-xwayland" in sys.argv[2:]:
        # The fake compositor observes the explicitly chosen private X mode;
        # no host X server or GPU is opened by this check.
        run(supervisor, ["--xwayland", "wayland-7"], parent="wayland-7", x11="1")
        run(supervisor, ["--xwayland-gl", "--seat-card", "/dev/dri/card1"], card="/dev/dri/card1", x11="gl")
    # Invalid targets must fail before starting either a child or login query.
    rejected = subprocess.run([supervisor, "--seat-card", "/dev/dri/renderD128"],
                              text=True, capture_output=True, timeout=5)
    assert rejected.returncode == 2, rejected.stderr
    print("PASS: native supervisor target isolation, readiness and locked crash restart")


if __name__ == "__main__":
    main()
