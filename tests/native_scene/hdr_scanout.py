"""Check a simulated HDR modeset using the production tagged client and real GPU output."""
from hdr_content import SIGNAL_BARS, expected
from seat import Observer


def check(display, launch, env, driver, front, hdr):
    display.settle(front)
    capture = Observer(launch([driver.parent / "capture/client"], env=env))
    display.event("queued")
    display.complete()
    display.settle(front)
    capture.expect("presented")
    pattern = Observer(launch([driver.parent / "security/fixture", "hdr-pattern", "NATIVE-1"], env=env))
    pattern.expect("pattern-ready")

    def command(text, response=None):
        pattern.process.stdin.write(text + "\n")
        pattern.process.stdin.flush()
        pattern.expect(response or text)

    front = display.settle(display.submitted[0])
    for name in ("preferred", "late-preferred"):
        command(name, "preferred 11 6" if hdr else "preferred 2 1")
    for name in ("gamma", "srgb", "linear", "pq", "unset"):
        command(name)
        front = display.settle(front)
        for index, bar in enumerate(SIGNAL_BARS):
            # Reference bars divide the fullscreen client into ten equal columns.
            pixel = display.pixel(front, (2 * index + 1) * 320 // (2 * len(SIGNAL_BARS)), 120)
            bits = 10 if hdr else 8
            mask = (1 << bits) - 1
            actual = [round(((pixel >> (bits * channel)) & mask) * 255 / mask) for channel in (2, 1, 0)]
            want = expected(bar, name, 240 if hdr else 203, hdr)
            assert all(abs(a - b) <= 3 for a, b in zip(actual, want)), (name, index, actual, want, hdr)
    # Keep PQ on the wire and ask the normal capture client for an SDR
    # frame. The same tagged bars must be tone mapped, never raw PQ bytes.
    if hdr:
        command("pq")
        display.settle(front)
        capture.process.stdin.write("capture\n")
        capture.process.stdin.flush()
        display.event("queued")
        display.complete()
        display.settle(front)
        capture.expect("ready 320 240 1")
        for index, bar in enumerate(SIGNAL_BARS):
            x = (2 * index + 1) * 320 // (2 * len(SIGNAL_BARS))
            capture.process.stdin.write(f"sample {x} 120\n")
            capture.process.stdin.flush()
            pixel = capture.expect(f"pixel {x} 120")
            actual = list(map(int, pixel.split()[3:6]))[::-1]
            want = expected(bar, "pq", 203, False)
            assert all(abs(a - b) <= 3 for a, b in zip(actual, want)), (index, actual, want)
    pattern.process.stdin.write("exit\n")
    pattern.process.stdin.flush()
    assert pattern.process.wait(timeout=5) == 0
    display.settle(front)
    print(f"{display.scenario}: scanout and preferred color description passed", flush=True)


def fullscreen(display, launch, env, driver, front):
    from presentation_time import parse_presented

    front = display.settle(front)
    probe = Observer(launch([driver.parent / "client", "2", "--fullscreen-output", "NATIVE-1"],
                            env=dict(env, EGL_PLATFORM="wayland")))
    for label in ("initial", "single", "single"):
        if label != "initial":
            probe.process.stdin.write("present\n")
            probe.process.stdin.flush()
        display.event("queued")
        display.complete()
        event = parse_presented(probe.expect(f"presented {label}"))
        assert event["flags"] & 8, event
        probe.expect("ready" if label == "initial" else "done")
    probe.process.stdin.close()
    assert probe.process.wait(timeout=5) == 0
    display.settle(front)
    print("Fullscreen EGL scanout and flip lifetime passed", flush=True)
