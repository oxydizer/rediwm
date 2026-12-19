"""Exercise production protocol fixtures and real SHM video through parent IPC."""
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
        def matches():
            ipc.wait_for_frame()
            return ipc.sample_pixels(box["x"] + x, box["y"] + y)["pixels"] == [expected]
        wait_for(matches, f"missing {expected:#x} at {x},{y}", timeout=3)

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


def video(launch, runtime, child, ipc, box, binary):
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
