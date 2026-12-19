"""Drive the opt-in desktop entry point with a socketpair, never a DRM node."""
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import time

from seat import Observer

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from presentation_time import build_client, parse_presented

OUT = HERE.parents[1] / "zig-out"
PITCH = 320 * 4 + 64
SEGMENT = 1 << 20


def run(binary, directory, scenario, driver):
    with ExitStack() as stack:
        root = directory / scenario
        root.mkdir(mode=0o700)
        (root / "Desktop").mkdir()
        control, device = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        stack.enter_context(control)
        stack.enter_context(device)
        control.settimeout(6)
        storage = stack.enter_context(tempfile.TemporaryFile(dir=root))
        storage.truncate(2 * SEGMENT)
        child = "native-kms"
        env = dict(PATH=os.environ["PATH"], HOME=str(root), XDG_RUNTIME_DIR=str(root),
                   XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"),
                   XDG_STATE_HOME=str(root / "state"), XDG_CACHE_HOME=str(root / "cache"),
                   DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-bus", REDIWM_DESKTOP_BUILTINS="0",
                   TMPDIR=str(root), WAYLAND_DISPLAY=child)

        def launch(command, **options):
            process = stack.enter_context(subprocess.Popen(command, stdin=subprocess.PIPE,
                                                          stdout=subprocess.PIPE, text=True, **options))
            stack.callback(lambda: process.kill() if process.poll() is None else None)
            return process

        descriptors = [device.fileno(), storage.fileno()]
        backend = ["--drm-fd", str(device.fileno())]
        driver_env = dict(env, LD_PRELOAD=str(driver), REDIWM_TEST_KMS_CASE=scenario,
                          REDIWM_TEST_SCANOUT_FD=str(storage.fileno()))
        if scenario == "seat":
            commands, broker = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
            stack.enter_context(commands)
            stack.enter_context(broker)
            commands.settimeout(6)
            descriptors.append(broker.fileno())
            # An unrecognized backend also prevents fallback to a live
            # seat if the noninstalled interposer cannot be loaded.
            driver_env.update(LIBSEAT_BACKEND="fixture", REDIWM_TEST_SEAT_FD=str(broker.fileno()),
                              REDIWM_TEST_DRM_FD=str(device.fileno()))
            backend = ["--seat-card", "/dev/dri/fixture-only"]
        server = launch([binary, *backend, child], env=driver_env, pass_fds=descriptors)
        device.close()

        def event(expected):
            message = control.recv(128).decode()
            assert message.startswith(expected + " "), (scenario, expected, message, server.poll())
            return int(message.split()[1])

        if scenario in ("active", "allocation", "modeset"):
            assert server.wait(timeout=6) == 1 and not server.stdout.read()
            if scenario != "active":
                assert event("released") == 0
            assert not (root / child).exists()
            return

        Observer(server).expect("ready native-kms")
        front = event("enabled")
        sequence = 0

        def complete():
            nonlocal sequence
            sequence += 1
            seconds, ns = divmod(time.monotonic_ns(), 1_000_000_000)
            control.sendall(struct.pack("=III", sequence, seconds, ns // 1000))
            return seconds, ns // 1000 * 1000

        def image(index):
            return os.pread(storage.fileno(), PITCH * 240, (index - 1) * SEGMENT)

        def pixel(index, x, y):
            return struct.unpack_from("=I", image(index), y * PITCH + x * 4)[0]

        if scenario == "flip":
            # The worker wakes the real desktop even if its initial
            # wallpaper already reached scanout before this process ran.
            (root / "Desktop" / "change.txt").write_text("redraw")
            assert server.wait(timeout=6) == 1
        else:
            # Finish the worker's initial wallpaper before holding a flip.
            while select.select([control], [], [], .25)[0]:
                front = event("queued")
                complete()
            visible = image(front)
            first = Observer(launch([OUT / "native-scene/client", "base"], env=env))
            first.expect("mapped")
            queued = event("queued")
            assert front != queued and pixel(queued, 2, 1) == 0xff000203
            pending = image(queued)
            first.process.stdin.write("f")
            first.process.stdin.flush()
            overlay = Observer(launch([OUT / "native-scene/client", "overlay"], env=env))
            overlay.expect("mapped")
            # Both buffers are busy. The clients still roundtrip and release,
            # but a frame callback cannot overtake the held presentation.
            assert not select.select([control, first.process.stdout], [], [], .15)[0]
            assert visible == image(front) and pending == image(queued)
            if scenario == "seat":
                commands.sendall(b"d")
                assert event("disabled") == event("released") == 0
                assert commands.recv(32) == b"paused"
                assert not select.select([control, first.process.stdout], [], [], .15)[0]
                commands.sendall(b"e")
                resumed = event("enabled")
                assert pixel(resumed, 4, 3) == 0xff800000
                front = event("queued")
                assert front != resumed
                pending = image(resumed)
                queued = resumed
            else:
                complete()
                assert event("queued") == front
            assert pixel(front, 4, 3) == 0xff800000 and image(queued) == pending
            complete()
            first.expect("paced")
            first.process.stdin.write("t")
            first.process.stdin.flush()
            for _ in range(6):
                front = event("queued")
                assert pixel(front, 4, 3) == 0xff800000
                complete()
            first.expect("paced")
            assert not select.select([control], [], [], .15)[0], "idle output kept flipping"
            probe = Observer(launch([driver.parent / "client", "2"], env=env))
            probe.expect("global 2")
            event("queued")
            assert not select.select([probe.process.stdout], [], [], .1)[0], "early presentation"
            stamp = complete()
            report = parse_presented(probe.expect("presented initial"))
            assert (report["sec"], report["nsec"]) == stamp and report["seq"] == sequence, report
            assert report["refresh"] == 1_000_000_000 // 60 and report["flags"] == 1, report
            probe.expect("ready")
            probe.process.stdin.close()
            assert probe.process.wait(timeout=5) == 0
            event("queued")  # Exercise teardown with an outstanding flip.
            server.terminate()
            assert server.wait(timeout=6) == 0
        assert event("disabled") == event("released") == 0
        assert not (root / child).exists()


if __name__ == "__main__":
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as directory:
        tmp = Path(directory)
        build_client(tmp)
        driver = tmp / "kms_fixture.so"
        flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "libdrm"], text=True))
        subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror", *flags,
                        HERE / "kms_fixture.c", "-o", driver, "-ldl"], check=True)
        for name in sys.argv[1:]:
            binary = Path(name).resolve(strict=True)
            suite = tmp / binary.parent.parent.name
            suite.mkdir()
            for scenario in ("active", "allocation", "modeset", "scanout", "flip", "seat"):
                run(binary, suite, scenario, driver)
            print(f"{binary}: simulated modeset, delayed flips, busy buffers, pause, resume and unwind passed")
