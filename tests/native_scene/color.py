"""Use the production color pattern and reference math on a nested SDR output."""
from desktop_zoom import wait_for
from hdr_content import SIGNAL_BARS, expected
from seat import Observer
from wlr_protocols import compile_fixture


def exercise(root, launch, child, ipc, identity):
    directory = root / "color"
    directory.mkdir()
    compile_fixture(directory)
    pattern = Observer(launch([directory / "fixture", "hdr-pattern", "NATIVE-1"], WAYLAND_DISPLAY=child))
    pattern.expect("pattern-ready")

    def command(request, reply=None):
        pattern.process.stdin.write(request + "\n")
        pattern.process.stdin.flush()
        pattern.expect(reply or request)

    def check(description):
        ipc.wait_for("window_geometry_settled", window_id=identity)
        area = ipc.get_window_debug(identity)["client_box"]
        reference = [expected(bar, description, 203, False) for bar in SIGNAL_BARS]
        actual = []

        def matches():
            # Each raw bar covers one tenth of the fullscreen client.
            ipc.wait_for_frame()
            row = ipc.sample_pixels(area["x"], area["y"] + area["height"] // 2,
                                    area["width"], 1)["pixels"]
            actual.clear()
            for i in range(len(reference)):
                pixel = row[(2 * i + 1) * len(row) // (2 * len(reference))]
                actual.append(tuple((pixel >> shift) & 255 for shift in (16, 8, 0)))
            return all(abs(a - b) <= 3 for got, want in zip(actual, reference) for a, b in zip(got, want))

        try:
            wait_for(matches, f"incorrect {description} transfer", timeout=4)
        except AssertionError:
            print(description, actual, reference)
            raise

    check("unset")
    for request in ("preferred", "late-preferred"):
        command(request, "preferred 2 1")
    for name in ("gamma", "srgb", "linear", "pq", "unset"):
        command(name)
        check(name)
    command("pq-child")
    check("pq")
    pattern.process.stdin.write("exit\n")
    pattern.process.stdin.flush()
    assert pattern.process.wait(timeout=5) == 0
    print("Native color passed: preferred SDR, sRGB, linear, PQ and BT.2020 on unchanged buffers and subsurfaces")
