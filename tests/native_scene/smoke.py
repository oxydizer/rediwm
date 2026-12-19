"""Drive separate Wayland processes and compare the entire published output."""
from array import array
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time

out = Path(sys.argv[1]).resolve()
socket = "native-smoke"


def expect(process, message):
    assert select.select([process.stdout], [], [], 5)[0], f"timeout waiting for {message}"
    actual = process.stdout.readline().strip()
    assert actual == message, (actual, message, process.poll())


def send(process, command):
    process.stdin.write(command)
    process.stdin.flush()


def stop(process):
    if process.poll() is None:
        process.kill()
    process.wait()


def check(path, base=False, overlay=False, disconnect=False):
    pixels = array("I", [0xff000000]) * (320 * 240)
    if base:
        for y in range(2):
            for x in range(3):
                pixels[y * 320 + x] |= ((y + 1) << 8) | (x + 1)
    if overlay:
        for y in range(1, 4):
            for x in range(1, 5):
                index = y * 320 + x
                under = pixels[index]
                pixels[index] = 0xff800000 | ((under & 0xff00) >> 1 & 0xff00) | ((under & 255) >> 1)
    expected = pixels.tobytes()
    deadline = time.monotonic() + 2
    while (actual := path.read_bytes()) != expected:
        if not disconnect or time.monotonic() >= deadline:
            assert len(actual) == len(expected), len(actual)
            index = next(i for i, value in enumerate(actual) if value != expected[i]) // 4
            raise AssertionError(f"pixel {index % 320},{index // 320} differs")
        time.sleep(0.05)


with tempfile.TemporaryDirectory() as runtime, ExitStack() as stack:
    env = dict(PATH=os.environ["PATH"], HOME=runtime, XDG_CONFIG_HOME=runtime,
               XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY=socket, TMPDIR=runtime)
    path = Path(runtime) / (socket + ".argb")

    def launch(name, argument, message):
        process = stack.enter_context(subprocess.Popen(
            [out / name, argument], env=env, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, text=True))
        stack.callback(stop, process)
        expect(process, message)
        return process

    server = launch("rediwm-native-headless", socket, "ready " + socket)
    check(path)
    if shutil.which("wayland-info"):
        subprocess.run(["wayland-info"], env=env, check=True, timeout=5)
    first = launch("client", "base", "mapped")
    check(path, base=True)
    second = launch("client", "overlay", "mapped")
    check(path, base=True, overlay=True)
    send(second, "u")
    expect(second, "unmapped")
    check(path, base=True)
    send(second, "m")
    expect(second, "mapped")
    check(path, base=True, overlay=True)
    send(second, "d")
    assert second.wait(timeout=5) == 0
    check(path, base=True, disconnect=True)
    send(first, "u")
    expect(first, "unmapped")
    check(path)
    send(first, "q")
    assert first.wait(timeout=5) == 0
    later = launch("client", "overlay", "mapped")
    check(path, overlay=True)
    send(later, "d")
    assert later.wait(timeout=5) == 0
    check(path, disconnect=True)
    server.terminate()
    assert server.wait(timeout=5) == 0
    assert not path.exists() and not (Path(runtime) / socket).exists()
    print("native headless passed: pixels, overlap, remap, callbacks, releases, reconnect")
