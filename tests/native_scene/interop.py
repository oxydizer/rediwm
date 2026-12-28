"""Exercise production protocol fixtures and real SHM video through parent IPC."""
import re
import time

from desktop_zoom import wait_for
from seat import Observer
from single_pixel import build_client
from video import control_clip, reference


def pixels(launch, runtime, child, ipc, box):
    build_client(runtime)
    observer = Observer(launch([runtime / "client"], WAYLAND_DISPLAY=child))
    observer.expect("manager 1")
    observer.expect("frame 1")
    sequence = 0

    def send(command):
        nonlocal sequence
        sequence += 1
        observer.process.stdin.write(command + "\n")
        observer.process.stdin.flush()
        observer.expect(f"done {sequence}")

    def color(expected, x=100, y=100):
        observed = set()

        def matches():
            ipc.wait_for_frame()
            pixel = ipc.sample_pixels(box["x"] + x, box["y"] + y)["pixels"][0]
            observed.add(hex(pixel))
            return pixel == expected

        try:
            wait_for(matches, f"missing {expected:#x} at {x},{y}", timeout=3)
        except AssertionError as error:
            raise AssertionError(f"{error}, observed {sorted(observed)}") from error

    # The production fixture maps a 160x100 child over a blue 320x240 root.
    color(0xffff0000)
    color(0xff0000ff, 250)
    send("color 0 4294967295 0 4294967295")
    color(0xff00ff00)
    assert "release 2" in observer.events
    send("alpha 2147483648")
    color(0xff00ff00)
    send("commit-child")
    color(0xff00807f)
    send("shm")
    color(0xff8000ff)
    send("alpha-release")
    color(0xff8000ff)
    send("commit-child")
    color(0xffff00ff)
    send("single")
    color(0xff00ff00)
    send("resize 40 30")
    color(0xff0000ff)
    color(0xff00ff00, 50, 60)
    send("manager")
    send("destroy_buffer")
    send("resize 160 100")
    color(0xff00ff00)
    send("hide")
    color(0xff0000ff)
    observer.process.stdin.close()
    assert observer.process.wait(timeout=5) == 0
    color(0xff000000)
    print("Native production fixture passed: pixel buffers, alpha, SHM, resize and teardown")


def video(launch, runtime, child, ipc, box, binary, desktop_id=None):
    clip = runtime / "clock.mp4"
    control_clip(clip, audio=False)
    player = launch([binary, "--hwdec=no", "--paused", "--start", "1.3", clip], WAYLAND_DISPLAY=child)

    def sample():
        assert player.poll() is None, f"Video exited with {player.returncode}"
        ipc.wait_for_frame()
        # The control clip is 320x180 with one flat luma level per frame.
        pixel = ipc.sample_pixels(box["x"] + 160, box["y"] + 90)["pixels"][0]
        return tuple((pixel >> shift) & 255 for shift in (0, 8, 16))

    def level(seconds):
        image = reference(clip, seconds, runtime / "reference.png")
        return image.getpixel((image.width // 2, image.height // 2))[0]

    def at(seconds):
        expected = level(seconds)
        wait_for(lambda: all(abs(channel - expected) <= 1 for channel in sample()),
                 f"missing Video frame at {seconds}s, expected {expected}", timeout=5)

    at(1.3)
    ipc.key_down_up(106)  # Right seeks forward five seconds.
    at(6.3)
    ipc.key_down_up(105)
    at(1.3)
    # A point outside the original 320x180 video is covered only while
    # fullscreen. Sample the output center to avoid the letterbox bars.
    def center():
        ipc.wait_for_frame()
        return ipc.sample_pixels(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)["pixels"][0]

    outside = center()
    expected = level(1.3)
    ipc.key_down_up(33)  # F
    wait_for(lambda: abs((center() & 255) - expected) <= 1, "fullscreen did not fill output", timeout=5)
    if desktop_id is not None:
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        snapshot = ui.client_snapshot(desktop_id)
        assert not snapshot["toolbar"] and snapshot["viewport"]["h"] == box["height"], snapshot
    ipc.key_down_up(1)  # Escape
    wait_for(lambda: center() == outside, "Video did not restore its original bounds", timeout=5)
    if desktop_id is not None:
        wait_for(lambda: ui.client_snapshot(desktop_id)["toolbar"], "taskbar did not return after fullscreen")
    at(1.3)
    target = level(3.3)
    start = time.monotonic()
    ipc.key_down_up(57)  # Space resumes playback.
    wait_for(lambda: sample()[0] >= target - 1, "Video failed to advance two seconds", timeout=5)
    elapsed = time.monotonic() - start
    assert 1.6 < elapsed < 2.5, f"two seconds of video took {elapsed:.2f}s"
    ipc.key_down_up(57)
    time.sleep(0.2)
    paused = sample()
    time.sleep(0.4)
    assert sample() == paused and abs(paused[0] - target) <= 6, paused
    player.terminate()
    player.wait(timeout=5)
    print(f"Native Video passed: software decode, seeks, pause and 2s playback in {elapsed:.2f}s")


def presentation(launch, runtime, child, out):
    from presentation_time import build_client as build_probe, parse_presented

    directory = runtime / "timing"
    directory.mkdir()
    build_probe(directory)
    # Exercise both the atomic snapshot timestamp and its nested relay.
    headless = launch([out / "rediwm-native-headless", "native-timing"])
    Observer(headless).expect("ready native-timing")
    relay = launch([out / "rediwm-native-nested", "native-timing", "native-relay"])
    Observer(relay).expect("ready native-relay")
    for socket, version in [("native-timing", 2), ("native-relay", 2), (child, 1), (child, 2)]:
        probe = Observer(launch([directory / "client", str(version)], WAYLAND_DISPLAY=socket))
        probe.expect("ready")

        def command(name):
            start = len(probe.events)
            probe.process.stdin.write(name + "\n")
            probe.process.stdin.flush()
            probe.expect("done")
            return probe.events[start:-1]

        def reports(lines):
            result = {}
            for line in lines:
                if line.startswith("presented "):
                    report = parse_presented(line)
                    assert report["output"] == "NATIVE-1" and not report["flags"] & 8, report
                    label = report.pop("label")
                    assert label not in result
                    result[label] = report
            return result

        assert "initial" in reports(probe.events), (socket, version, probe.events)
        assert "single" in reports(command("present"))
        paired = reports(command("same"))
        assert paired["same-a"] == paired["same-b"], paired
        superseded = command("supersede")
        updates = reports(superseded)
        assert "fresh" in updates, superseded
        if socket != "native-timing":
            # Both commits share one request batch. Even a headless parent
            # should see just the final submission from the nested relay.
            assert "discarded stale" in superseded and "stale" not in updates, superseded
        else:
            # Headless publishes every rename, even two within the same tick.
            assert "stale" in updates, updates
            for report in updates.values():
                assert report["refresh"] == report["seq"] == report["flags"] == 0, report
        assert "manager" in reports(command("manager"))
        probe.process.stdin.close()
        assert probe.process.wait(timeout=5) == 0
    for process in (relay, headless):
        process.terminate()
        assert process.wait(timeout=5) == 0
    print("Native presentation passed: v1/v2, output, shared timestamps, supersession and manager lifetime")


def dmabuf(launch, runtime, child, ipc, box):
    """Use the production EGL probe. An EGL driver may silently choose SHM."""
    from presentation_time import build_client as build_probe, parse_presented

    directory = runtime / "dma"
    directory.mkdir()
    build_probe(directory, scanout=True)
    trace = directory / "protocol.log"
    with trace.open("w") as log:
        probe = Observer(launch([directory / "client", "2"], stderr=log, WAYLAND_DISPLAY=child,
                                EGL_PLATFORM="wayland", WAYLAND_DEBUG="client"))
        probe.expect("ready")
        for _ in range(6):
            probe.process.stdin.write("present\n")
            probe.process.stdin.flush()
            event = parse_presented(probe.expect("presented single"))
            assert event["output"] == "NATIVE-1" and not (event["flags"] & 8), event
            probe.expect("done")
            # The 320x200 EGL fixture splits at x=160. Check the two
            # adjacent pixels on each side through the actual parent.
            ipc.wait_for_frame()
            row = ipc.sample_pixels(box["x"] + 158, box["y"] + 100, 4, 1)["pixels"]
            assert row == [0xff00ff00] * 2 + [0xff0000ff] * 2, row
        probe.process.stdin.close()
        assert probe.process.wait(timeout=5) == 0

    imported, busy, released, reused = set(), set(), set(), set()
    explicit = {}
    acquire = release = None
    for line in trace.read_text().splitlines():
        if point := re.search(r"set_(acquire|release)_point\(wp_linux_drm_syncobj_timeline_v1[@#](\d+), (\d+), (\d+)", line):
            value = (point[2], int(point[3]) << 32 | int(point[4]))
            if point[1] == "acquire":
                acquire = value
            else:
                release = value
        elif match := re.search(r"zwp_linux_buffer_params_v1[@#]\d+\.(?:created|create_immed)\(new id wl_buffer[@#](\d+)", line):
            imported.add(match[1])
        elif match := re.search(r"wl_surface[@#]\d+\.attach\(wl_buffer[@#](\d+)", line):
            identity = match[1]
            assert identity in imported, line
            if acquire or release:
                assert acquire and release
                if identity in explicit:
                    previous = explicit[identity]
                    if previous[0] == acquire[0]:
                        assert previous[1] < acquire[1], line
                    reused.add(identity)
                explicit[identity] = release
                acquire = release = None
            else:
                assert identity not in busy, line
                if identity in released:
                    reused.add(identity)
            busy.add(identity)
        elif match := re.search(r"wl_buffer[@#](\d+)\.release\(", line):
            assert match[1] in busy, line
            busy.remove(match[1])
            released.add(match[1])
    assert len(imported) >= 2 and reused, (imported, reused)
    print(f"Native DMA-BUF passed: {len(imported)} imported buffers, releases and six EGL swaps")


def vulkan_fifo(launch, runtime, child, ipc, identity):
    from fifo import HIDDEN_PERIOD, submission_rate
    from desktop import window_ids
    from ui_driver import UIDriver

    ui = UIDriver(ipc)
    previous = window_ids(ui, identity)
    trace = runtime / "vkcube.log"
    with trace.open("w") as output:
        process = launch(["vkcube", "--wsi", "wayland", "--width", "200", "--height", "160"],
                         stderr=output, WAYLAND_DEBUG="client", WAYLAND_DISPLAY=child)
        try:
            def mapped():
                assert process.poll() is None, trace.read_text(errors="replace")[-1000:]
                return window_ids(ui, identity) - previous
            chip, = wait_for(mapped, "Vulkan client did not map", timeout=15)
            wait_for(lambda: ".wait_barrier(" in trace.read_text(errors="replace"),
                     "Vulkan driver did not use FIFO", timeout=5)
            time.sleep(.5)
            shown = submission_rate(trace, 2)
            ui.client_click(identity, chip)
            time.sleep(.5)
            hidden = submission_rate(trace, 2)
            ui.client_click(identity, chip)
            time.sleep(.5)
            restored = submission_rate(trace, 2)
            rates = (shown, hidden, restored)
            assert 0.6 / HIDDEN_PERIOD <= hidden <= 1.2 / HIDDEN_PERIOD, rates
            assert all(48 <= rate <= 66 for rate in (shown, restored)), rates
            print(f"Native Vulkan FIFO passed: {shown:.1f}/s visible, {hidden:.1f}/s minimized, {restored:.1f}/s restored")
        finally:
            process.terminate()
            process.wait(timeout=5)


def pacing(launch, runtime, child):
    from fifo import ERROR_CASES, HIDDEN_PERIOD, assert_paced, build_client as build_fifo, check_timing, parse

    directory = runtime / "pacing"
    directory.mkdir()
    build_fifo(directory)
    binary = directory / "client"
    fixture = Observer(launch([binary], WAYLAND_DISPLAY=child))
    fixture.expect("done")

    def command(value):
        start = len(fixture.events)
        fixture.process.stdin.write(value + "\n")
        fixture.process.stdin.flush()
        fixture.expect("done")
        lines = fixture.events[start:-1]
        assert not any(line.startswith(("unknown", "timeout", "pending")) for line in lines), lines
        return lines

    check_timing(command)
    period = 1_000_000_000 // 60
    for value, prefix, count in (("burst 8", "b", 8), ("sub 6 desync", "s", 6)):
        presented, discarded, _ = parse(command(value))
        assert not discarded, discarded
        assert_paced(presented, [f"{prefix}{i}" for i in range(count)], period)
    assert parse(command("sub 6 sync"))[1], "synchronized subsurface waited on a FIFO"
    assert "e" in parse(command("empty"))[0]
    assert "map" in parse(command("cover"))[0]
    # The opaque XRGB cover encloses the whole client. Neither the FIFO
    # barrier nor the presentation object may get a fictitious latch.
    started = time.monotonic()
    presented, discarded, _ = parse(command("burst 6"))
    elapsed = time.monotonic() - started
    assert not presented and discarded == [f"b{i}" for i in range(6)], (presented, discarded)
    assert 4 * HIDDEN_PERIOD <= elapsed < 2, elapsed
    command("uncover")
    presented, discarded, _ = parse(command("burst 3"))
    assert not discarded, discarded
    assert_paced(presented, ["b0", "b1", "b2"], period)
    fixture.process.stdin.close()
    assert fixture.process.wait(timeout=5) == 0
    for mode, expected in ERROR_CASES:
        process = launch([binary, mode], WAYLAND_DISPLAY=child)
        output = process.communicate(timeout=6)[0]
        assert process.returncode == 0 and expected in output, (mode, output)
    print("Native pacing passed: FIFO, deadlines, synchronized children and timer lifetime")


def render_node(launch, child, expected=None):
    info = launch(["wayland-info"], WAYLAND_DISPLAY=child)
    registry = info.communicate(timeout=5)[0]
    assert info.returncode == 0
    if expected == "missing":
        assert "zwp_linux_dmabuf_v1" not in registry and "wp_linux_drm_syncobj_manager_v1" not in registry
        return None
    nodes = set(re.findall(r"main device:.*?(/dev/dri/renderD\d+)", registry))
    assert len(nodes) == 1, nodes
    node, = nodes
    if expected is not None:
        assert node == expected, (node, expected)
    else:
        assert "wp_linux_drm_syncobj_manager_v1" in registry
    return node


def timelines(launch, runtime, child, out):
    from fifo import build_client as build_timeline

    node = render_node(launch, child)
    directory = runtime / "timeline"
    directory.mkdir()
    build_timeline(directory)
    fixture = Observer(launch([directory / "client", "--sync-only"],
                              WAYLAND_DISPLAY=child, FIFO_RENDER_NODE=node))
    fixture.expect("waiting")
    assert "unresolved-before-signal 1" in fixture.events, fixture.events
    # A separate client still maps and receives a frame during the wait.
    sibling = Observer(launch([out / "client", "base"], WAYLAND_DISPLAY=child))
    sibling.expect("mapped")
    sibling.process.stdin.write("f")
    sibling.process.stdin.flush()
    sibling.expect("paced")
    sibling.process.stdin.write("d")
    sibling.process.stdin.flush()
    assert sibling.process.wait(timeout=5) == 0
    fixture.process.stdin.write("g")
    fixture.process.stdin.flush()
    fixture.expect("released")
    assert any(line.startswith("presented es2 ") for line in fixture.events), fixture.events
    assert fixture.process.wait(timeout=5) == 0
    print("Native timelines passed: delayed acquire, independent progress and release after last use")


def popups(launch, runtime, child, ipc, box, desktop_id=None):
    from desktop_zoom import build_client as build_zoom
    directory = runtime / "popup"
    directory.mkdir()
    build_zoom(directory, modal_confirmation=desktop_id is not None)
    marker = directory / "confirm"
    observer = Observer(launch([directory / "client", "--app-id", "native.popup"], WAYLAND_DISPLAY=child,
                               REDIWM_TEST_CLOSE_MARKER=str(marker), REDIWM_TEST_COMMANDS="1", REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_HIDE_CURSOR="1",
                               REDIWM_TEST_FILL="ff304050", REDIWM_TEST_POPUP_SLIDE="1", REDIWM_TEST_XDG_VERSION="6"))
    _, width, height = observer.expect("configure").split()
    width, height = int(width), int(height)

    def command(value):
        observer.process.stdin.write(value + "\n")
        observer.process.stdin.flush()

    def pixel(x, y):
        ipc.wait_for_frame()
        return ipc.sample_pixels(box["x"] + x, box["y"] + y)["pixels"][0]

    # The zoom fixture's popup is 100 by 60. Straddle the live window's
    # bottom right corner, then pick the part beyond both parent edges.
    x, y = width - 50, height - 30
    wait_for(lambda: pixel(x, y) == 0xff304050, "popup parent did not map")
    command(f"reopen {x} {y}")
    observer.expect(f"popup {x} {y} 100 60")
    wait_for(lambda: pixel(width + 1, height + 1) == 0xffffff00, "popup clipped to its parent")
    ipc.move_cursor(box["x"] + width + 1, box["y"] + height + 1)
    observer.expect("enter popup 51.000 31.000")
    wait_for(lambda: ipc.get_input_state()["cursor_source"] == "hidden", "popup did not hide the cursor")
    command("nested 50 30")
    observer.expect("nested 50 30 100 60")
    wait_for(lambda: pixel(width + 1, height + 1) == 0xff00ffff, "submenu missing")
    observer.expect("enter nested 1.000 1.000")
    command("close-nested")
    observer.expect("nested closed")
    wait_for(lambda: pixel(width + 1, height + 1) == 0xffffff00, "submenu survived close")
    command("reposition -30 -20")
    observer.expect("repositioned 1")
    observer.expect("popup 0 0 100 60")
    wait_for(lambda: pixel(0, 0) == 0xffffff00, "popup did not slide to the output")
    wait_for(lambda: pixel(width + 1, height + 1) != 0xffffff00, "reposition left old pixels")
    if desktop_id is not None:
        from ui_driver import UIDriver
        controls = UIDriver(ipc).client_snapshot(desktop_id)["toolbar"]
        assert len([item for item in controls if item["id"].startswith("taskbar/window/")]) == 1, controls
    command("unmap")
    wait_for(lambda: pixel(0, 0) not in (0xff304050, 0xffffff00), "parent unmap left a popup behind")
    wait_for(lambda: ipc.get_input_state()["cursor_source"] != "hidden", "cursor stayed hidden after unmap")
    if desktop_id is not None:
        command("remap")
        observer.expect("configure")
        wait_for(lambda: pixel(x, y) == 0xff304050, "parent did not remap")
        marker.touch()

        def close_focused():
            ipc.key(56, True)
            ipc.key_down_up(62)  # Alt+F4
            ipc.key(56, False)

        close_focused()
        # The close fixture creates a 240x120 transient. Verify centering
        # from the live parent dimensions and both edges of the dialog.
        left, top = (width - 240) // 2, (height - 120) // 2
        wait_for(lambda: pixel(left, top) == 0xffeeeeee, "close dialog did not center", timeout=5)
        assert pixel(left - 1, top) == 0xff304050 and pixel(left + 239, top + 119) == 0xffeeeeee
        from desktop import window_ids
        ui = UIDriver(ipc)
        chip, = window_ids(ui, desktop_id)
        ui.client_click(desktop_id, chip)
        wait_for(lambda: pixel(left, top) not in (0xff304050, 0xffeeeeee), "owner hid without dialog")
        ui.client_click(desktop_id, chip)
        wait_for(lambda: pixel(left, top) == 0xffeeeeee, "dialog did not return above owner")
        close_focused()
        wait_for(lambda: pixel(left, top) == 0xff304050, "Alt+F4 did not close the transient", timeout=5)
        marker.unlink()
        close_focused()
        assert observer.process.wait(timeout=5) == 0
        print("Native dialogs passed: close confirmation, owner minimize, stacking and focus restoration")
    else:
        observer.process.terminate()
        observer.process.wait(timeout=5)
    print("Native popups passed: overhang, nested picking, slide, unmap and dismissal")


def drop(launch, runtime, child, ipc, box, out):
    from video_controls import make_drop_sender
    directory = runtime / "drag"
    directory.mkdir()
    uri = (directory / "two words.txt").as_uri()
    sender = Observer(launch([make_drop_sender(directory)], WAYLAND_DISPLAY=child,
                             REDIWM_TEST_DRAG_ICON="1", REDIWM_TEST_TRANSFER=uri + "\r\n"))
    _, width, height = sender.expect("configure").split()
    receiver = Observer(launch([out / "client", "interactive"], WAYLAND_DISPLAY=child))
    receiver.expect("mapped")
    # Pick the exposed lower right of the raw sender, away from its
    # subsurface. The receiving SHM fixture attaches a 4x3 image at (40,40).
    sx = box["x"] + int(width) * 3 // 4
    sy = box["y"] + int(height) * 3 // 4
    x, y = box["x"] + 40, box["y"] + 40
    primary = 0x110

    def icon_visible():
        # The source supplies a 12x8 icon with zero offset. Sample beyond
        # the raw receiver but within the icon attached to the last motion.
        ipc.wait_for_frame()
        return ipc.sample_pixels(x + 8, y + 5)["pixels"] == [0xffcc3388]

    for cancel in (True, False):
        ipc.move_cursor(sx, sy)
        sender.expect("enter main")
        ipc.pointer_button(primary, True)
        ipc.move_cursor(x + 1, y + 1)
        receiver.expect("drop-enter 1 1")
        receiver.expect("drop-action 1")
        ipc.move_cursor(x + 2, y + 1)
        receiver.expect("drop-motion 2 1")
        wait_for(icon_visible, "drag icon did not follow motion")
        if cancel:
            ipc.key_down_up(1)
            receiver.expect("drop-leave")
            assert not any(event.startswith("drop-data") for event in receiver.events)
        ipc.pointer_button(primary, False)
        wait_for(lambda: not icon_visible(), "drag icon survived cancellation or release")
    receiver.expect("drop-data " + uri)
    receiver.expect("drop-leave")
    sender.expect("transfer-sent")
    sender.expect("transfer-finished")
    for peer in (receiver, sender):
        peer.process.terminate()
        peer.process.wait(timeout=5)
    print("Native drag passed: cancellation, copy negotiation, URI transfer and finish")


def pointer_protocols(launch, root, child, ipc, box):
    from pointer_constraints import compile_client
    directory = root / "pointer"
    directory.mkdir()
    compile_client(directory)
    # The raw fixture maps in the upper left. Start on exposed output
    # and derive the probe points from the live configured dimensions.
    ipc.move_cursor(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
    peer = Observer(launch([directory / "constraints-client"], WAYLAND_DISPLAY=child))
    peer.expect("ready")
    _, width, height = peer.expect("configure").split()
    x, y = int(width) // 10, int(height) // 10

    def painted():
        ipc.wait_for_frame()
        return ipc.sample_pixels(box["x"] + x, box["y"] + y)["pixels"] == [0xffff0000]

    wait_for(painted, "pointer fixture did not map")
    ipc.move_cursor(box["x"] + x, box["y"] + y)
    peer.expect("enter main")

    def position():
        state = ipc.get_input_state()
        hit = ipc.hit_test(round(state["pointer_x"]), round(state["pointer_y"]))
        assert hit["window_id"] == state["pointer_focused_window_id"], (hit, state)
        return round(hit["local_x"]), round(hit["local_y"])

    def move(dx, dy):
        ipc.action("move_cursor_relative", {"dx": dx, "dy": dy})

    from seat import exercise_constraints
    exercise_constraints(peer, x, y, move, position)
    peer.process.stdin.close()
    assert peer.process.wait(timeout=5) == 0
    print("Native pointer passed: relative motion, warp, lock, position hint and confinement")
