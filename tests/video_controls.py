"""Controls and local file handoff on the private compositor from video.py."""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import time

from PIL import ImageChops

from ui_driver import UIDriver
from video import BIN, ROOT, PLAYER, capture, check_idle, playing, reference, wait


def inhibitor(ipc):
    state = ipc.request(query="get_idle_state")
    return [i for i in state["inhibitors"] if i["app_id"] == "rediwm-video" and i["is_active"]]


def chooser(ipc):
    return next((v["id"] for v in ipc.get_windows() if v["app_id"] == "rediwm-file-chooser"), None)


def open_shortcut(ipc):
    ipc.key(29, True)
    ipc.key_down_up(24)
    ipc.key(29, False)


def choose_file(ui, dialog, name):
    wait(lambda: any(entry["name"] == name for entry in ui.client_snapshot(dialog)["entries"]),
         f"{name!r} in the Files chooser")
    ui.client_click(dialog, {"entry": {"name": name}})
    ui.client_click(dialog, {"chooser": "accept"})


class VideoControls:
    def __init__(self, ipc, window):
        self.ipc, self.window = ipc, window
        self.ui = UIDriver(ipc)

    def snapshot(self):
        return self.ui.client_snapshot(self.window)

    def picture_point(self, x=.18, y=.15):
        # Motion or clicks on the picture (not the OSD) exercise video-area
        # behavior. Resolve the content bounds again after a fullscreen change.
        viewport = self.snapshot()["viewport"]
        return self.ui.client_point(self.window, {"rect": viewport}, at={"x": x, "y": y})

    def reveal(self):
        if not self.snapshot()["toolbar"]:
            # Send motion even if the pointer is still at an earlier reveal point.
            self.ipc.move_cursor(*self.picture_point())
            self.ipc.move_cursor(*self.picture_point(x=.24))
            wait(lambda: self.snapshot()["toolbar"], "Video controls in the inspection tree")

    def click(self, identity):
        self.reveal()
        self.ui.client_click(self.window, identity)

    def open_menu(self, control, kind):
        self.click(control)
        wait(lambda: (self.snapshot().get("menu") or {}).get("kind") == kind,
             f"Video {kind} menu in the inspection tree")

    def choose(self, identity):
        self.ui.client_click(self.window, {"menu": identity})


def controls(ipc, env, tmp, fixture):
    movies = tmp / "videos-to-open"
    movies.mkdir()
    clip = movies / "clock.mp4"
    shutil.copy(tmp / "clock.mp4", clip)
    chosen = movies / "a second video.mp4"
    if fixture:
        # Replace an A/V movie with a different A/V movie. This exercises
        # device handoff as well as switching between audio and silent files.
        subprocess.run(["ffmpeg", "-loglevel", "error", "-i", tmp / "sd601.mp4", "-i", clip,
                        "-map", "0:v", "-map", "1:a", "-c", "copy", "-shortest", chosen], check=True)
    else:
        shutil.copy(tmp / "sd601.mp4", chosen)
    # The regular suite generates this clip with a distinct luma every frame.
    def expected(at):
        return reference(clip, at, tmp / "controls-ref.png").getpixel((160, 90))[0]

    env = dict(env, PATH=str(BIN) + os.pathsep + env["PATH"], REDIWM_FILES_DEVICES="0",
               WAYLAND_DEBUG="client", GIO_USE_VFS="local")
    sender = make_drop_sender(tmp)
    with playing(ipc, env, tmp, fixture or PLAYER, ["--hwdec=no", "--paused", "--start", 3, clip]) as (win, _, log):
        ipc.focus_window(win)
        assert next(v for v in ipc.get_windows() if v["id"] == win)["content_type"] == "video"
        assert not inhibitor(ipc)

        def shot():
            return capture(ipc, win, tmp / "controls.png")

        def at(seconds):
            want = expected(seconds)
            def check():
                im = shot()
                return abs(im.getpixel((im.width // 2, im.height // 3))[0] - want) <= 1
            wait(check, f"picture at {seconds}s")

        at(3)
        ipc.key_down_up(51)  # previous picture across a keyframe boundary
        at(2.9)
        ipc.key_down_up(52)
        at(3)
        assert ".set_timestamp(" not in log.read_text(), "paused frame steps should be immediate"
        osd = VideoControls(ipc, win)
        # A stopped video is flat. Painting the controls changes only the
        # bottom strip, and detaching the subsurface restores every pixel.
        ipc.move_cursor(*osd.picture_point())
        def bar_visible():
            im = shot()
            strip = im.crop((im.width // 8, im.height * 3 // 4, im.width * 7 // 8, im.height - 15))
            return strip.getextrema()[0][1] - strip.getextrema()[0][0] > 60
        wait(bar_visible, "control bar on pointer motion")
        base = shot()
        if keep := os.environ.get("REDIWM_TEST_LOG_DIR"):
            base.save(os.path.join(keep, "video-controls.png"))
        ipc.key_down_up(108)
        wait(lambda: ImageChops.difference(base, shot()).getbbox(), "volume readout changed")
        wait(lambda: not bar_visible(), "OSD auto-hide", timeout=5)
        osd.click("seek")
        at(6)  # seek rail midpoint
        osd.reveal()
        rail = osd.ui.client_locate(win, "seek")
        midpoint = osd.ui.client_point(win, rail)
        toward_end = osd.ui.client_point(win, rail, at={"x": .65})
        ipc.move_cursor(*midpoint)
        ipc.pointer_button(272, True)
        try:
            ipc.move_cursor(*toward_end)
            time.sleep(.15)
            ipc.move_cursor(*midpoint)
        finally:
            ipc.pointer_button(272, False)
        at(6)
        before = shot().getpixel((base.width // 2, base.height // 3))
        osd.reveal()
        osd.ui.client_scroll(win, "seek", dy=-10)
        wait(lambda: abs(shot().getpixel((base.width // 2, base.height // 3))[0] - before[0]) > 12,
             "wheel over seek rail")
        osd.click("play")
        wait(lambda: inhibitor(ipc), "playing video idle inhibitor")
        ipc.click_at(*osd.picture_point())  # single click on picture
        wait(lambda: not inhibitor(ipc), "pause releases inhibitor")
        ipc.click()
        ipc.click()
        wait(lambda: ipc.get_window_debug(win)["fullscreen"], "double click fullscreen")
        assert not inhibitor(ipc), "double click also toggled playback"
        wait(lambda: re.search(r'wl_pointer#\d+\.set_cursor\(\d+, (?:nil|null),', log.read_text()), "hidden fullscreen cursor", timeout=5)
        ipc.move_cursor(*osd.picture_point())
        wait(lambda: 'set_shape' in log.read_text().rsplit('set_cursor', 1)[-1], "cursor restored on motion")
        ipc.key_down_up(1)
        wait(lambda: not ipc.get_window_debug(win)["fullscreen"], "Escape")
        ipc.wait_for("window_geometry_settled", window_id=win)
        osd.click("fullscreen")
        wait(lambda: ipc.get_window_debug(win)["fullscreen"], "fullscreen icon")
        ipc.key_down_up(1)
        wait(lambda: not ipc.get_window_debug(win)["fullscreen"], "return to window")
        # Real Files chooser cancellation and filtered selection in the same window.
        open_shortcut(ipc)
        dialog = wait(lambda: chooser(ipc), "Files open dialog")
        ipc.focus_window(dialog)
        ipc.key_down_up(1)
        wait(lambda: not chooser(ipc), "canceled chooser closes")
        assert next(v["title"] for v in ipc.get_windows() if v["id"] == win) == clip.name
        ipc.focus_window(win)
        osd.click("open")
        dialog = wait(lambda: chooser(ipc), "Open button launches chooser")
        ipc.focus_window(dialog)
        ipc.wait_for("window_geometry_settled", window_id=dialog)
        choose_file(osd.ui, dialog, chosen.name)
        try:
            wait(lambda: next(v["title"] for v in ipc.get_windows() if v["id"] == win) == chosen.name, "chosen video in same window")
        except AssertionError:
            if chooser(ipc):
                capture(ipc, dialog, tmp / "chooser.png")
            raise
        assert len([v for v in ipc.get_windows() if v["app_id"] == "rediwm-video"]) == 1

        drop_video(ipc, env, tmp, win, sender, chosen.name)

    check_subtitles(ipc, env, tmp, fixture or PLAYER)

    if fixture:
        # Measure the actual callback samples, including the upper clamp
        # and mute ramp, independently of the displayed percentage.
        peaks = []
        for mode in ("default", "boost", "mute"):
            with playing(ipc, env, tmp, fixture, ["--hwdec=no", "--paused", clip]) as (win, _, log):
                ipc.focus_window(win)
                if mode == "boost":
                    # Use the volume slider, then wheel outside the seek bar
                    # and press Up enough times to pass its upper limit.
                    osd = VideoControls(ipc, win)
                    osd.click("volume")
                    osd.ui.client_scroll(win, "volume", dy=10)
                    for _ in range(32):
                        ipc.key_down_up(103)
                elif mode == "mute":
                    ipc.key_down_up(50)
                ipc.key_down_up(57)
                wait(lambda: inhibitor(ipc), "playing with selected volume")
                time.sleep(.5)
            m = re.search(r"null device played (\d+) nonzero frames, peak ([0-9.]+)", log.read_text())
            assert m, log.read_text()[-2000:]
            if mode == "mute":
                assert int(m[1]) <= 240, m.group()
            else:
                peaks.append(float(m[2]))
        assert peaks[0] > 0 and abs(peaks[1] / peaks[0] - 1.5) < .04, peaks

    if fixture:
        check_audio_tracks(ipc, env, tmp, fixture)
    check_empty_launch(ipc, env, tmp, fixture or PLAYER, sender)
    print("OSD, seeks and frame steps, fullscreen cursor, chooser, drop, mute and idle inhibitor OK")


def check_audio_tracks(ipc, env, tmp, binary):
    # Track 1 (the default) is silent and track 2 is a tone, so audible frames
    # at the null device prove the switch, live and while paused.
    clip = tmp / "two-tracks.mp4"
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc2=size=480x270:rate=25:duration=6",
                    "-f", "lavfi", "-i", "anullsrc=channel_layout=stereo:sample_rate=48000",
                    "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "6",
                    "-map", "0:v", "-map", "1:a", "-map", "2:a", "-ac", "2",
                    "-metadata:s:a:0", "language=eng", "-metadata:s:a:0", "title=Silence",
                    "-metadata:s:a:1", "language=spa", "-metadata:s:a:1", "title=Tone",
                    "-c:v", "libx264", "-g", "25", "-c:a", "aac", clip], check=True)
    ipc.move_cursor(1, 1)

    def nonzero(log):
        m = re.search(r"null device played (\d+) nonzero frames", log.read_text())
        assert m, log.read_text()[-2000:]
        return int(m[1])

    # Resolve the audible fixture stream from the container, not its row.
    streams = subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
         "stream=index:stream_tags=language", "-of", "json", clip], text=True)
    [tone] = [stream["index"] for stream in json.loads(streams)["streams"]
              if stream.get("tags", {}).get("language") == "spa"]

    for paused in (False, True):
        args = ["--hwdec=no", clip] if not paused else ["--hwdec=no", "--paused", clip]
        with playing(ipc, env, tmp, binary, args) as (win, _, log):
            ipc.focus_window(win)
            if not paused:
                wait(lambda: inhibitor(ipc), "playing the silent default track")
                time.sleep(.5)
            osd = VideoControls(ipc, win)
            osd.open_menu("audio", "audio_tracks")
            osd.choose(f"stream_{tone}")
            if paused:
                ipc.key_down_up(57)
                wait(lambda: inhibitor(ipc), "resume after choosing a track")
            time.sleep(1.2)
        assert nonzero(log) > 20000, ("the second track was not played", paused, nonzero(log))
    print("Audio track menu switches the decoded stream, playing and paused OK")


def check_empty_launch(ipc, env, tmp, binary, sender):
    home = tmp / "empty-launch-home"
    home.mkdir()
    movie = home / "first movie.mp4"
    shutil.copy(tmp / "clock.mp4", movie)
    # Launch from the app menu, cancel Open, then select the first movie.
    ipc.move_cursor(1, 1)
    with playing(ipc, dict(env, HOME=str(home)), tmp, binary, []) as (win, proc, log):
        assert not chooser(ipc) and not inhibitor(ipc)
        assert "decoding " not in log.read_text()
        check_idle(proc, .5)
        VideoControls(ipc, win).click("open")
        dialog = wait(lambda: chooser(ipc), "Open File button in the empty window's controls")
        ipc.focus_window(dialog)
        ipc.key_down_up(1)
        wait(lambda: not chooser(ipc), "cancel leaves player open")
        ipc.focus_window(win)
        for key in (57, 106, 52, 37):  # media shortcuts before the first movie
            ipc.key_down_up(key)
        open_shortcut(ipc)
        dialog = wait(lambda: chooser(ipc), "Ctrl+O in empty window")
        ipc.focus_window(dialog)
        ipc.wait_for("window_geometry_settled", window_id=dialog)
        choose_file(UIDriver(ipc), dialog, movie.name)
        wait(lambda: any(v["id"] == win and v["title"] == movie.name for v in ipc.get_windows()), "first movie in the launcher window")
        wait(lambda: inhibitor(ipc), "first movie plays")

    with playing(ipc, env, tmp, binary, ["--hwdec=no", "--paused", "--start", 3]) as (win, _, _):
        drop_video(ipc, env, tmp, win, sender, None)
        target = reference(movie, 3, tmp / "empty-start-ref.png").getpixel((160, 90))[0]
        def first_picture():
            im = capture(ipc, win, tmp / "empty-start.png")
            return abs(im.getpixel((im.width // 2, im.height // 3))[0] - target) <= 1
        wait(first_picture, "the first drop honors --start")
        assert not inhibitor(ipc), "the first drop should honor --paused"
        ipc.focus_window(win)
        ipc.key_down_up(57)
        wait(lambda: inhibitor(ipc), "resume first dropped video")
    print("Empty launch, idle threads, chooser cancellation and first playback from chooser or drop OK")


def check_subtitles(ipc, env, tmp, binary):
    folder = tmp / "subtitled"
    folder.mkdir()
    clip = folder / "film.mp4"
    # A cue starts and ends between two pictures of a one-frame-per-second
    # movie. The player must wake for both edges even with its controls hidden.
    subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i",
                    "color=black:size=480x270:rate=1:duration=12", "-c:v", "libx264", clip], check=True)
    sidecar = clip.with_suffix(".srt")
    sidecar.write_text("1\n00:00:01,000 --> 00:00:03,000\nFIRST LINE\nSECOND LINE\n\n"
                       "2\n00:00:06,200 --> 00:00:06,800\nSHORT CUE\n")
    other = folder / "alternate.SRT"
    other.write_text("1\n00:00:00,000 --> 00:00:04,000\nALTERNATE\n")
    ipc.move_cursor(1, 1)
    with playing(ipc, env, tmp, binary, ["--paused", "--start", "1", clip]) as (win, proc, _):
        ipc.focus_window(win)
        scale = float(os.environ.get("REDIWM_TEST_SCALE", "1"))

        def lines():
            im = capture(ipc, win, tmp / "subtitles.png").convert("L")
            # A patch at the left of the control bar is black when hidden.
            # Measure only the video above the controls whenever they show.
            bar = im.getpixel((round(im.width * .13), im.height - round(42 * scale))) > 4
            end = im.height - round((86 if bar else 5) * scale)
            center = im.crop((im.width // 4, im.height // 3, im.width * 3 // 4, end))
            rows = center.point(lambda luma: 255 if luma > 185 else 0).getprojection()[1]
            return sum(bright and (y == 0 or not rows[y - 1]) for y, bright in enumerate(rows)), bar

        osd = VideoControls(ipc, win)

        def menu_visible():
            return (osd.snapshot().get("menu") or {}).get("kind") == "subtitles"

        def open_menu():
            osd.open_menu("subtitles", "subtitles")

        assert lines()[0] == 0, "sidecar should start off"
        open_menu()
        # Check painted visibility as well as input state. Sample the same
        # point before and after dismissal, inside the live Off row.
        row = osd.ui.client_locate(win, {"menu": "off"})
        px, py = osd.ui.client_point(win, row, at={"x": .2})
        out = ipc.get_outputs()[0]
        def menu_painted():
            sample = ipc.sample_pixels(round((px - out["x"]) * out["scale"]),
                                       round((py - out["y"]) * out["scale"]), 3, 3)
            return any(max((pixel >> shift) & 255 for shift in (0, 8, 16)) > 12
                       for pixel in sample["pixels"])

        wait(menu_painted, "subtitle menu painted above the controls")
        ipc.click_at(*osd.picture_point())
        wait(lambda: not menu_visible() and not menu_painted(), "outside click dismisses subtitle menu")
        check_idle(proc, .4)  # dismissal must not play the movie
        open_menu()
        osd.choose("track")  # matching film.srt
        wait(lambda: lines() == (2, True), "two subtitle lines above the controls")
        wait(lambda: lines() == (2, False), "subtitle persists after controls hide")
        check_idle(proc, .4)
        ipc.key_down_up(106)  # seek to the gap at 6 s
        wait(lambda: lines()[0] == 0, "paused seek into a gap")
        ipc.key_down_up(57)
        wait(lambda: lines()[0] == 1, "cue starts between video frames")
        wait(lambda: lines()[0] == 0, "cue expires during playback")
        ipc.key_down_up(57)
        ipc.key_down_up(105)
        wait(lambda: lines()[0] == 2, "backward seek restores dialogue")
        open_menu()
        if keep := os.environ.get("REDIWM_TEST_LOG_DIR"):
            capture(ipc, win, Path(keep) / "video-subtitle-menu.png")
        osd.choose("off")
        wait(lambda: lines()[0] == 0, "disable subtitles")
        ipc.key_down_up(37)
        wait(lambda: lines()[0] == 2, "K restores selected subtitles")

        open_menu()
        osd.choose("load")
        dialog = wait(lambda: chooser(ipc), "Load subtitle file opens the subtitle chooser")
        ipc.focus_window(dialog)
        ipc.wait_for("window_geometry_settled", window_id=dialog)
        choose_file(osd.ui, dialog, other.name)
        wait(lambda: lines()[0] == 1, "selected SRT replaces the current track")
        assert next(v["title"] for v in ipc.get_windows() if v["id"] == win) == clip.name
    print("SRT sidecar, chooser, paused and playing cue timing, and idle threads OK")


def make_drop_sender(tmp):
    protocols = Path(subprocess.check_output(
        ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
    sources = []
    for name, xml in (("xdg-shell", "stable/xdg-shell/xdg-shell.xml"),
                      ("xdg-decoration", "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml")):
        source = tmp / f"{name}-protocol.c"
        subprocess.run(["wayland-scanner", "client-header", protocols / xml, tmp / f"{name}-client-protocol.h"], check=True)
        subprocess.run(["wayland-scanner", "private-code", protocols / xml, source], check=True)
        sources.append(source)
    sender = tmp / "transfer-client"
    flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", "--libs", "wayland-client"], text=True))
    subprocess.run(["cc", "-I", tmp, ROOT / "tests/desktop_transfer.c", *sources, *flags, "-o", sender], check=True)
    return sender


def drop_video(ipc, env, tmp, win, sender, movie_title):
    initial = next(v["title"] for v in ipc.get_windows() if v["id"] == win)
    path = tmp / "two words #1.mp4"
    shutil.copy(tmp / ("h264.mp4" if movie_title else "clock.mp4"), path)
    subtitle = tmp / "a separate subtitle.srt"
    subtitle.write_text("1\n00:00:00,000 --> 00:01:00,000\nDROPPED\n")
    for uri, title in (("file://remote/missing.mp4", None), (subtitle.as_uri(), movie_title),
                       (path.as_uri(), path.name)):
        sender_log = tmp / "sender.log"
        with sender_log.open("w") as out:
            proc = subprocess.Popen([sender], env=dict(env, REDIWM_TEST_TRANSFER=f"# media\r\n{uri}\r\n"),
                                    stdout=out, stderr=out)
        try:
            src = wait(lambda: next((v["id"] for v in ipc.get_windows() if v["app_id"] == "rediwm.desktop-transfer"), None), "drag source")
            for target, left, width in ((src, 10, 260), (win, 350, 320)):
                ipc.action("set_window_size", {"id": target, "width": width, "height": 180})
                ipc.action("move_window_to", {"id": target, "x": left, "y": 40})
                ipc.wait_for("window_geometry_settled", window_id=target)
            src_box = ipc.get_window_debug(src)["client_box"]
            def picture_point():
                dest = ipc.get_window_debug(win)["client_box"]
                return (round(dest["x"] + dest["width"] * .27),
                        round(dest["y"] + dest["height"] * .4))

            # Verify the target is reachable before beginning the Wayland grab.
            ipc.move_cursor(*picture_point())
            wait(lambda: ipc.get_input_state()["pointer_focused_window_id"] == win,
                 "pointer focuses the Video picture before dragging")
            # Drag from the source's content to the video's picture, not its controls.
            ipc.move_cursor(round(src_box["x"] + src_box["width"] * .35),
                            round(src_box["y"] + src_box["height"] * .4))
            wait(lambda: ipc.get_input_state()["pointer_focused_window_id"] == src,
                 "pointer focuses the drag sender")
            ipc.pointer_button(272, True)
            try:
                # The client request is observable without assuming the compositor
                # sends wl_pointer.leave before the pointer crosses into the player.
                wait(lambda: ".start_drag(" in sender_log.read_text(), "client requests drag grab")
                # The Wayland sender and the IPC connection are independent.
                # Refresh drag motion if the first IPC move races start_drag.
                offset = 0
                def accepted():
                    nonlocal offset
                    if '.target("text/uri-list")' in sender_log.read_text():
                        return True
                    x, y = picture_point()
                    ipc.move_cursor(x + offset, y)
                    offset = 1 - offset
                    return False

                try:
                    wait(accepted, f"player accepts URI lists from {uri}")
                except AssertionError as error:
                    tail = "\n".join(sender_log.read_text().splitlines()[-30:])
                    raise AssertionError(
                        f"{error}; Video picture={picture_point()}; "
                        f"input state={ipc.get_input_state()}\n{tail}"
                    ) from error
            finally:
                ipc.pointer_button(272, False)
            wait(lambda: "transfer-sent" in sender_log.read_text(), "player receives the drop")
            if title:
                wait(lambda: "transfer-finished" in sender_log.read_text(), "copy completes")
                wait(lambda: next(v["title"] for v in ipc.get_windows() if v["id"] == win) == title, "drop handled in the same window")
                assert path.exists()
            else:
                wait(lambda: ".cancelled()" in sender_log.read_text(), "unusable drop refused")
                assert next(v["title"] for v in ipc.get_windows() if v["id"] == win) == initial
        finally:
            proc.terminate()
            proc.wait(5)
            wait(lambda: not any(v["app_id"] == "rediwm.desktop-transfer" for v in ipc.get_windows()), "drag source closed")
