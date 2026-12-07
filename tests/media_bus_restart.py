"""Test-only supervisor for a real D-Bus daemon restart."""
import os
import selectors
import subprocess
import sys
import tempfile
import time


def stop(process):
    if process is None:
        return
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    if process.stdout is not None:
        process.stdout.close()


def start_bus(address):
    daemon = subprocess.Popen(
        ["dbus-daemon", "--session", "--nofork", "--address=" + address,
         "--print-address=1"], stdout=subprocess.PIPE)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(daemon.stdout, selectors.EVENT_READ)
            if not selector.select(5) or not daemon.stdout.readline():
                raise RuntimeError("private daemon did not start")
        return daemon
    except BaseException:
        stop(daemon)
        raise


def main():
    with tempfile.TemporaryDirectory(prefix="rediwm-media-") as directory:
        address = "unix:path=" + directory + "/bus"
        daemon = start_bus(address)
        client = None
        try:
            env = dict(os.environ, DBUS_SESSION_BUS_ADDRESS=address,
                       REDIWM_TEST_BUS_RESTART="1")
            client = subprocess.Popen([sys.argv[1]], env=env,
                                      stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT)
            phase = 0
            buffer = b""
            deadline = time.monotonic() + 30
            with selectors.DefaultSelector() as selector:
                selector.register(client.stdout, selectors.EVENT_READ)
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        raise RuntimeError("restart test timed out")
                    chunk = os.read(client.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                    buffer += chunk
                    while b"\n" in buffer:
                        line, buffer = buffer.split(b"\n", 1)
                        if line == b"RESTART: ready" and phase == 0:
                            stop(daemon)
                            daemon = None
                            phase = 1
                        elif line == b"RESTART: disconnected" and phase == 1:
                            daemon = start_bus(address)
                            phase = 2
            if client.wait(timeout=3) != 0 or phase != 2:
                raise RuntimeError("restart test failed")
        finally:
            stop(client)
            stop(daemon)


if __name__ == "__main__":
    main()
