"""Drive separate Wayland processes and compare the entire published output."""
from array import array
from contextlib import ExitStack
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

out = Path(sys.argv[1]).resolve()
socket = "native-smoke"
nested = "--nested" in sys.argv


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


def check(path, base=False, overlay=False, disconnect=False, transformed=None, cropped=False, tree=(), patched=False, inset=False):
    pixels = array("I", [0xff000000]) * (320 * 240)
    if base:
        for y in range(2):
            for x in range(3):
                pixels[y * 320 + x] |= ((y + 1) << 8) | (x + 1)
    if patched:
        # The changed sample at (2, 2) is offset by (-1, -1).
        pixels[320 + 1] = 0xff00ff00
    if overlay:
        for y in range(1, 4):
            for x in range(1, 5):
                index = y * 320 + x
                under = pixels[index]
                pixels[index] = 0xff800000 | ((under & 0xff00) >> 1 & 0xff00) | ((under & 255) >> 1)
    if inset:
        for y in range(40, 43):
            for x in range(40, 44):
                pixels[320 * y + x] = 0xffff0000
        pixels[320 * 40 + 45] = 0xffff0000  # subsurface overhang
    if transformed is not None:
        red, blue = transformed
        pixels[red] = 0xffff0000
        pixels[blue] = 0xff0000ff
    if cropped:
        for y in range(2):
            for x in range(3):
                pixels[y * 320 + x] = 0xff0000ff
    colors = {"R": 0xffff0000, "G": 0xff00ff00, "B": 0xff0000ff, ".": 0xff000000}
    for y, row in enumerate(tree):
        for x, color in enumerate(row):
            pixels[320 * y + x] = colors[color]
    expected = pixels.tobytes()
    deadline = time.monotonic() + 2
    while (actual := path.read_bytes()) != expected:
        if not (disconnect or nested) or time.monotonic() >= deadline:
            assert len(actual) == len(expected), len(actual)
            index = next(i for i, value in enumerate(actual) if value != expected[i]) // 4
            raise AssertionError(f"pixel {index % 320},{index // 320} differs")
        time.sleep(0.05)


with tempfile.TemporaryDirectory() as runtime, ExitStack() as stack:
    # EGL drivers can contact the system bus even with no session address.
    env = dict(PATH=os.environ["PATH"], HOME=runtime, XDG_CONFIG_HOME=runtime,
               DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={runtime}/no-system-bus",
               XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY=socket, TMPDIR=runtime)
    parent = "native-parent" if nested else socket
    path = Path(runtime) / (parent + ".argb")

    trace = Path(runtime) / "parent.log"

    probe = sys.argv[sys.argv.index("--readback") + 1] if "--readback" in sys.argv else None
    if probe:
        import readback
        assert not nested and probe in ("gles", "vulkan")
        library = readback.build(runtime)

    def launch(name, message, *args):
        # Inspect the nested client's own protocol stream only.
        debug = name == "rediwm-native-nested"
        measuring = probe and name == "rediwm-native-headless"
        log = stack.enter_context(trace.open("w")) if debug or measuring else None
        environment = dict(env, WAYLAND_DEBUG="client") if debug else env
        if measuring:
            environment = dict(env, LD_PRELOAD=str(library))
            if "--reject-bgra" in sys.argv:
                environment["REDIWM_TEST_REJECT_BGRA"] = "1"
            if "--fail-readback" in sys.argv:
                environment["REDIWM_TEST_READBACK_FAIL"] = "1"
        process = stack.enter_context(subprocess.Popen(
            [out / name, *args], env=environment, stderr=log, stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, text=True))
        stack.callback(stop, process)
        if message is not None:
            expect(process, message)
        return process

    outer = launch("rediwm-native-headless", "ready " + parent, parent)
    server = outer
    if "--desktop" in sys.argv:
        assert nested, "desktop test needs a private headless parent"
        import desktop
        desktop.check(Path(sys.argv[sys.argv.index("--desktop") + 1]).resolve(), path, env, launch, send, expect)
        outer.terminate()
        assert outer.wait(timeout=5) == 0
        sys.exit(0)
    if nested:
        binary = "rediwm-native-nested"
        for args, environment in [
            (["", socket], dict(env, WAYLAND_DISPLAY=parent)),
            ([parent, socket], dict(env, WAYLAND_SOCKET="0")),
            ([socket, socket], env),
            (["missing", socket], dict(env, WAYLAND_DISPLAY=parent)),
        ]:
            result = subprocess.run([out / binary, *args], env=environment, timeout=5)
            assert result.returncode in (1, 2) and not (Path(runtime) / socket).exists()
        server = launch(binary, "ready " + socket, parent, socket)
        assert not (Path(runtime) / (socket + ".argb")).exists()
    check(path)
    if shutil.which("wayland-info"):
        subprocess.run(["wayland-info"], env=env, check=True, timeout=5)
    first = launch("client", "mapped", "base")
    check(path, base=True)
    if nested and trace.exists():
        # The first 4x3 buffer starts at (-1,-1). Only the visible 3x2
        # samples changed since the initial full-output commit.
        stream = trace.read_text()
        assert ".damage_buffer(0, 0, 320, 240)" in stream, stream[-1200:]
        assert ".damage_buffer(0, 0, 3, 2)" in stream, stream[-1200:]
    send(first, "f")
    expect(first, "paced")
    # Six callback-only commits must follow the headless parent's refresh
    # cadence and must not replace the snapshot, even through a nested child.
    before = path.stat()
    start = time.monotonic()
    send(first, "t")
    expect(first, "paced")
    assert time.monotonic() - start >= 0.06, "callbacks completed without pacing"
    after = path.stat()
    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns)
    for message in ("patched", "restored"):
        send(first, "p")
        expect(first, message)
        check(path, base=True, patched=message == "patched")
    if nested and trace.exists():
        assert trace.read_text().count(".damage_buffer(1, 1, 1, 1)") >= 2
    if nested:
        # Hold both parent buffers. Child roundtrips must still complete and
        # the overlay must reach the parent on release without a new commit.
        outer.send_signal(signal.SIGSTOP)
        os.waitpid(outer.pid, os.WUNTRACED)
        for command, message in [("u", "unmapped"), ("m", "mapped")]:
            send(first, command)
            expect(first, message)
    second = launch("client", "mapped", "overlay")
    send(second, "f")
    if nested:
        assert not select.select([second.stdout], [], [], 0.1)[0], "child ignored stopped parent"
        from seat import Observer
        inset = Observer(launch("client", None, "inset"))
        inset.expect("mapped")
        outer.send_signal(signal.SIGCONT)
    expect(second, "paced")
    if nested:
        check(path, base=True, overlay=True, inset=True)
        stop(inset.process)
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
    later = launch("client", "mapped", "overlay")
    check(path, overlay=True)
    send(later, "d")
    assert later.wait(timeout=5) == 0
    check(path, disconnect=True)
    # The 4x2 red/blue buffer becomes two logical pixels at scale 2.
    # Rotate and reflect the retained image without a new attach.
    geometry = launch("client", "mapped", "geometry")
    check(path, transformed=(0, 1))
    for transform, positions in enumerate(((0, 1), (0, 320), (1, 0), (320, 0),
                                           (1, 0), (0, 320), (0, 1), (320, 0))):
        send(geometry, str(transform))
        expect(geometry, "transformed")
        check(path, transformed=positions)
    # Crop the upper half-pixel of the rotated blue half after scale.
    send(geometry, "v")
    expect(geometry, "pending")
    check(path, transformed=(320, 0))
    send(geometry, "c")
    expect(geometry, "cropped")
    check(path, cropped=True)
    send(geometry, "r")
    expect(geometry, "reset")
    check(path, transformed=(320, 0))
    send(geometry, "p")
    expect(geometry, "popup")
    check(path, tree=("BG", "R"))
    # The visible window stays at the origin as its top margin changes.
    # The green popup stays anchored to the visible top right corner.
    for rows in (("RG",), ("BG", "R")):
        send(geometry, "g")
        expect(geometry, "geometry")
        check(path, tree=rows)
    send(geometry, "d")
    assert geometry.wait(timeout=5) == 0
    check(path, disconnect=True)
    branch = launch("client", "cached", "tree")
    check(path, tree=("RR", "RR"))
    for command, event, rows in [
        ("a", "applied", ("RR", "RBG", ".BB")),
        ("b", "behind", ("RR", "RRB", ".BB")),
        ("c", "moved", ("BR", "BR")),
        ("d", "hidden", ("RR", "RR")),
        ("e", "immediate", ("BR", "BR")),
        ("f", "pending-sibling", ("BR", "BR")),
        ("g", "above-sibling", ("GR", "BR")),
        ("h", "below-sibling", ("BR", "BR")),
        ("i", "split-stack", ("GR", "RR")),
        ("j", "detached", ("RR", "RR")),
    ]:
        send(branch, command)
        expect(branch, event)
        check(path, tree=rows)
    send(branch, "q")
    assert branch.wait(timeout=5) == 0
    check(path, disconnect=True)
    server.terminate()
    assert server.wait(timeout=5) == 0
    if nested:
        assert not (Path(runtime) / socket).exists()
        server = launch(binary, "ready " + socket, parent, socket)
        outer.terminate()
        assert outer.wait(timeout=5) == 0
        assert server.wait(timeout=5) == 1
    assert not path.exists() and not (Path(runtime) / socket).exists()
    if probe:
        readback.verify(trace, probe, "--fail-readback" in sys.argv)
    print("native", "nested" if nested else "headless", "passed: pixels, overlap, remap, callbacks, releases, reconnect")
