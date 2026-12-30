"""Exercise the nested executable under an isolated RediWM headless session."""
from contextlib import ExitStack
from fixture_placement import place
from seat import Observer, exercise, exercise_grabs
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from desktop_zoom import wait_for
from ipc_client import IPCClient, stop_process

out = Path(sys.argv[1]).resolve()
desktop_binary = Path(sys.argv[sys.argv.index("--desktop") + 1]).resolve() if "--desktop" in sys.argv else None
binaries = desktop_binary.parent if "--bundled" in sys.argv else out.parent / "bin"
app = "rediwm-native-desktop" if desktop_binary else "rediwm-native-nested"
child = "native-inner"

with tempfile.TemporaryDirectory() as runtime, ExitStack() as stack:
    root = Path(runtime)
    config = root / "config.toml"
    config.write_text('[compositor]\nxwayland = false\nother_app_chrome = "never"\n'
                      # The host inherits Ctrl+period even with an empty bindings table.
                      # Pass it through to the nested emoji picker. Explicit lone Super
                      # no-ops keep Classic from opening its own Start while
                      # delivering the real nested keyboard gesture.
                      '[animations]\nenabled = false\n[keybinds]\n"Ctrl+period" = "noop"\n"Super+space" = "noop"\n"Super_L" = "noop"\n"Super_R" = "noop"\n'
                      # Classic closes a window with it, too: this whole desktop.
                      '"Alt+F4" = "noop"\n')
    x11_scale = sys.argv[sys.argv.index("--x11-scale") + 1] if "--x11-scale" in sys.argv else None
    if x11_scale:
        assert "--xwayland" in sys.argv
        with config.open("a") as settings:
            settings.write('[[outputs]]\nname = "HEADLESS-1"\nscale = 1.5\n')
    # EGL drivers can contact the system bus even with no session address.
    env = dict(PATH=os.environ["PATH"], HOME=runtime, XDG_CONFIG_HOME=runtime,
               DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={runtime}/no-system-bus",
               XDG_RUNTIME_DIR=runtime, TMPDIR=runtime)

    def launch(args, *, stderr=None, pass_fds=(), cwd=None, **extra):
        process = stack.enter_context(subprocess.Popen(
            args, env=dict(env, **extra), cwd=cwd, pass_fds=pass_fds, stderr=stderr, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True))
        stack.callback(stop_process, process)
        return process

    outer = launch([out.parent / "bin/rediwm"], WLR_BACKENDS="headless",
                   WLR_HEADLESS_OUTPUTS="1", WLR_RENDERER="gles2",
                   **({} if "--density" in sys.argv or x11_scale else {"REDIWM_SCALE": "1"}),
                   REDIWM_CONFIG=str(config), REDIWM_IPC_AUTOMATION="1", REDIWM_TEST_NO_AUDIO="1")
    ipc = stack.enter_context(IPCClient(root))
    parent, = [path.name for path in root.glob("wayland-*") if path.is_socket()]
    if desktop_binary:
        (root / "Desktop").mkdir()
        catalog = root / "data/applications"
        catalog.mkdir(parents=True)
        env["XDG_DATA_DIRS"] = str(root / "catalog")
        # The private app catalog also hides Vulkan driver discovery.
        # Expose just the ICD manifests, keeping the host launchers out.
        drivers = Path("/usr/share/vulkan/icd.d")
        if drivers.is_dir() and "--no-vulkan" not in sys.argv:
            target = root / "catalog/vulkan"
            target.mkdir(parents=True)
            (target / "icd.d").symlink_to(drivers)
        if "--no-vulkan" in sys.argv:
            env["VK_DRIVER_FILES"] = str(root / "no-vulkan-driver.json")
        elif "--vk-driver" in sys.argv:
            env["VK_DRIVER_FILES"] = str(Path(sys.argv[sys.argv.index("--vk-driver") + 1]).resolve(strict=True))
        binary = binaries / "rediwm-calculator"
        entry = catalog / "rediwm-calculator.desktop"
        if "--bundled" in sys.argv:
            installed = binaries.parent / "share/applications" / entry.name
            assert f"Exec={binary}" in installed.read_text().splitlines(), installed
            entry.write_bytes(installed.read_bytes())
        else:
            entry.write_text('[Desktop Entry]\nType=Application\nName=Calculator\n'
                             f'Exec="{binary}"\n')
        env.update(REDIWM_DESKTOP_BUILTINS="0", XDG_DATA_HOME=str(root / "data"),
                   XDG_CACHE_HOME=str(root / "cache"), XDG_STATE_HOME=str(root / "state"))
    if "--media-fixture" in sys.argv:
        assert desktop_binary
        from media_bus_restart import start_bus, stop
        from media_keyboard import PlayerLog
        address = "unix:path=" + str(root / "mpris-bus")
        daemon = start_bus(address)
        stack.callback(stop, daemon)
        binary = Path(sys.argv[sys.argv.index("--media-fixture") + 1]).resolve(strict=True)
        fixture = launch([binary], stderr=subprocess.STDOUT,
                         DBUS_SESSION_BUS_ADDRESS=address, REDIWM_TEST_MEDIA_FIXTURE="1")
        reader = PlayerLog(fixture)
        stack.callback(reader.close)
        reader.wait_ready()
        env.update(DBUS_SESSION_BUS_ADDRESS=address, REDIWM_FORCE_DBUS="1")
    if "--volume" in sys.argv:
        assert desktop_binary
        from hardware_keys import private_audio
        audio_env, pactl = stack.enter_context(private_audio(root))
        # Only the inner compositor sees the private PipeWire socket.
        env.update(PIPEWIRE_RUNTIME_DIR=audio_env["PIPEWIRE_RUNTIME_DIR"],
                   PULSE_SERVER=audio_env["PULSE_SERVER"],
                   REDIWM_NATIVE_AUDIO_TEST_PRIVATE="1")
    if "--notifications" in sys.argv:
        assert desktop_binary and os.environ.get("REDIWM_NATIVE_NOTIFICATION_TEST_PRIVATE") == "1", \
            "run this test with dbus-run-session and REDIWM_NATIVE_NOTIFICATION_TEST_PRIVATE=1"
        # The already-running outer compositor was started without this
        # address. Only the nested desktop may claim the private bus name.
        env.update(DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"],
                   REDIWM_FORCE_DBUS="1")
    if "--security" in sys.argv:
        assert desktop_binary
        rules = root / "security.toml"
        rules.write_text('[[sandbox_allow]]\napp_id = "org.example.List"\nengine = "org.rediwm.test"\nallow = ["windows"]\n[[sandbox_allow]]\napp_id = "org.example.Clipboard"\nengine = "org.rediwm.test"\nallow = ["clipboard"]\n')
        palette = ("10284d", "f6df26") if "--contrast" in sys.argv else ("753264", "36ffad")
        with rules.open("a") as settings:
            settings.write(f'[taskbar_theme]\ndanger = "#{palette[0]}"\nwindow_close_fg = "#{palette[1]}"\n')
        env["REDIWM_CONFIG"] = str(rules)
    recording = "--native-recording" in sys.argv
    picker = "--native-screenshot-picker" in sys.argv
    screenshot = picker or "--native-screenshot-output" in sys.argv or "--native-screenshot-clipboard-only" in sys.argv
    disk = "--native-screenshot-output" in sys.argv
    if screenshot or recording:
        assert desktop_binary
        native_config = root / "native.toml"
        native_config.write_text(f"[compositor]\nscreenshot_save_to_disk = {str(disk).lower()}\n"
                                 '[keybinds]\n"Print" = "screenshot_output"\n"Ctrl+Shift+s" = "screenshot_region"\n"Ctrl+Shift+r" = "record_screen"\n')
        env["REDIWM_CONFIG"] = str(native_config)
    if desktop_binary:
        # The overlay stays above the first client without taking its focus.
        # An ordinary second client covers what a new window does by itself.
        nested = Path(env.setdefault("REDIWM_CONFIG", str(root / "native.toml")))
        with nested.open("a") as settings:
            # The nested host exposes only its own client_box to parent IPC.
            # Keep the SHM hit, grab, density and lock probes on the same
            # logical pixel. Screenshot and recording pickers locate real
            # painted content themselves and should exercise the cascade.
            if not (recording or screenshot):
                place(settings, "sample", 40, 40)
            place(settings, "native.fixture.hole", 40, 40)
            settings.write('always_on_top = true\nfocus = false\n')
            if "--security" in sys.argv:
                for probe in ("capture.red", "capture.green"):
                    place(settings, probe, 0, 0)
            if "--interop" in sys.argv:
                for probe in ("native.popup", "rediwm.pointer-constraints",
                              "rediwm.desktop-transfer", "rediwm.single-pixel-fixture"):
                    place(settings, probe, 0, 0)
                # Keep the edge pixel outside the modal on the owner.
                # No placement override for the transient itself.
                settings.write('[[window_rules]]\napp_id = "native.popup"\ndialog = true\ndecorations = "client"\n')
            if "--dmabuf" in sys.argv:
                place(settings, "rediwm.presentation-fixture", 0, 0)
            # Only the expression probe samples a fixed right-aligned strip.
            # The running-app drill uses this ID with synthetic titles.
            place(settings, "rediwm-calculator", 0, 0)
            settings.write('title = "Calculator"\n')
    command = [desktop_binary or out / app, parent, child]
    if "--supervised" in sys.argv and "--owned-xwayland" not in sys.argv:
        import supervised
        supervised.exercise(root, launch, desktop_binary, parent, ipc, app, out)
        sys.exit(0)
    if "--auth" in sys.argv:
        import local_lock
        local_lock.exercise(root, launch, desktop_binary, parent, ipc, app, out)
        sys.exit(0)
    if "--owned-xwayland" in sys.argv:
        import rootless
        render = sys.argv[sys.argv.index("--glx-render") + 1] if "--glx-render" in sys.argv else None
        peer = sys.argv[sys.argv.index("--glx-peer") + 1] if "--glx-peer" in sys.argv else None
        rootless.owned(root, launch, command, ipc, app, child, out, "--supervised" in sys.argv, render, peer)
        sys.exit(0)
    if "--xwayland" in sys.argv:
        import rootless
        if x11_scale:
            native_config = root / "native.toml"
            selection = "xwayland_native_scaling = true" if x11_scale == "auto" else f"xwayland_scale = {float(x11_scale)}"
            native_config.write_text(f"[compositor]\n{selection}\n")
            env["REDIWM_CONFIG"] = str(native_config)
        rootless.exercise(root, launch, command, ipc, app, child, out, x11_scale)
        sys.exit(0)
    if "--isolated" in sys.argv[2:]:
        from isolated import isolated_command
        command = isolated_command(out / app, runtime, parent, child)
    if "--security" in sys.argv:
        reports, endpoint = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        stack.enter_context(reports)
        stack.enter_context(endpoint)
        reports.settimeout(6)
        server = launch(command, WAYLAND_DISPLAY="unused", REDIWM_SESSION_FD=str(endpoint.fileno()),
                        pass_fds=(endpoint.fileno(),))
        endpoint.close()
    elif "--build-run" in sys.argv:
        assert "--bundled" in sys.argv and desktop_binary
        prefix = binaries.parent
        command = ["zig", "build", "run", "-Dnative-desktop=pixman", "-Dnative-apps=true",
                   f"-Dinstall-prefix={prefix}", "--prefix", prefix, "--", parent, child]
        cache = os.environ.get("ZIG_GLOBAL_CACHE_DIR", str(Path.home() / ".cache/zig"))
        server = launch(command, WAYLAND_DISPLAY="unused", ZIG_GLOBAL_CACHE_DIR=cache,
                        cwd=Path(__file__).resolve().parents[2])
    elif "--render-node" in sys.argv:
        requested = sys.argv[sys.argv.index("--render-node") + 1]
        if not requested:
            raise ValueError("specify a render node with render=/dev/dri/renderD...")
        server = launch(command, WAYLAND_DISPLAY="unused", REDIWM_RENDER_DRM_DEVICE=requested)
    else:
        server = launch(command, WAYLAND_DISPLAY="unused")
    assert select.select([server.stdout], [], [], 240 if "--build-run" in sys.argv else 5)[0]
    assert server.stdout.readline().strip() == "ready " + child
    ipc.wait_for("window_mapped", app_id=app)
    window, = [item for item in ipc.get_windows() if item["app_id"] == app]
    identity = window["id"]

    if recording:
        import desktop
        import json
        import time
        from PIL import Image
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "recording test needs a larger viewport")
        box = ipc.get_window_debug(identity)["client_box"]
        clipboard = root / "recording-reference.png"
        peer = launch([out / "client", "interactive"], WAYLAND_DISPLAY=child,
                      REDIWM_TEST_CAPTURE_WINDOW="1", REDIWM_TEST_CLIPBOARD_PNG=str(clipboard))
        wait_for(lambda: len(desktop.window_ids(ui, identity)) == 1, "green test window did not map")
        ipc.key_down_up(99)
        wait_for(clipboard.exists, "reference screenshot missing")
        with Image.open(clipboard) as image:
            rgb = image.convert("RGB")
            green_points = [(x, y) for y in range(110, rgb.height, 5) for x in range(0, rgb.width, 5)
                            if rgb.getpixel((x, y)) == (0, 255, 0)]
        assert green_points, "green window was not painted"
        gx, gy = green_points[len(green_points) // 2]
        folder = root / "Videos/Recordings"

        def toolbar_control(name):
            return next((item for item in ui.client_snapshot(identity)["toolbar"] if item["id"] == name), None)

        def begin_recording():
            ipc.key(29, True)
            ipc.key(42, True)
            ipc.key_down_up(19)  # Ctrl+Shift+R
            ipc.key(42, False)
            ipc.key(29, False)
            wait_for(lambda: (ui.client_snapshot(identity).get("menu") or {}).get("kind") == "capture",
                     "recording picker did not open")
            assert any(row["id"] == "capture/video" for row in ui.client_snapshot(identity)["menu"]["rows"])

        def finish_recording(before, size_check, *, green=False):
            wait_for(lambda: toolbar_control("taskbar/recording_stop"), "managed stop control missing")
            wait_for(lambda: any(folder.glob("*.part-*")), "real encoder did not create staging video", timeout=20)
            time.sleep(1.0)
            ui.client_click(identity, "taskbar/recording_stop")
            wait_for(lambda: len(set(folder.glob("*.mp4")) - before) == 1,
                     "managed recorder did not publish final MP4", timeout=20)
            saved, = set(folder.glob("*.mp4")) - before
            info = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_streams",
                                                       "-of", "json", str(saved)], text=True))
            video, = [stream for stream in info["streams"] if stream["codec_type"] == "video"]
            assert size_check(video["width"], video["height"]), video
            if green:
                frame = subprocess.check_output(["ffmpeg", "-v", "error", "-i", str(saved),
                                                 "-vf", "scale=1:1", "-frames:v", "1",
                                                 "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
                assert len(frame) == 3 and frame[1] > 180 and frame[0] < 80 and frame[2] < 80, frame
            wait_for(lambda: toolbar_control("taskbar/capture_folder"), "published video receipt missing")
            wait_for(lambda: not list(folder.glob("*.part-*")), "staging video was left behind")
            time.sleep(.3)  # completed duration slot settles into the folder icon
            ui.client_click(identity, "taskbar/capture_dismiss")
            assert saved.exists()

        begin_recording()
        ui.client_click(identity, {"menu": "capture/monitor"})
        finish_recording(set(), lambda w, h: w > 320 and h > 100)
        before = set(folder.glob("*.mp4"))
        begin_recording()
        x, y = box["x"] + 40, box["y"] + 140
        ipc.move_cursor(x, y)
        ipc.pointer_button(0x110, True)
        ipc.move_cursor(x + 160, y + 120)
        ipc.pointer_button(0x110, False)
        finish_recording(before, lambda w, h: (w, h) == (160, 120))
        before = set(folder.glob("*.mp4"))
        begin_recording()
        ui.client_click(identity, {"menu": "capture/window"})
        ipc.click_at(box["x"] + gx, box["y"] + gy)
        finish_recording(before, lambda w, h: (w, h) == (320, 240), green=True)
        peer.terminate()
        peer.wait(timeout=5)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        print("PASS: real native recorder fullscreen, region and isolated window MP4, stop and dismissal")
        sys.exit(0)

    if screenshot:
        import desktop
        from PIL import Image
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "screenshot test needs a larger nested viewport")
        clipboard = root / "captured-clipboard.png"
        peer = launch([out / "client", "interactive"], WAYLAND_DISPLAY=child,
                      REDIWM_TEST_CLIPBOARD_PNG=str(clipboard))
        wait_for(lambda: len(desktop.window_ids(ui, identity)) == 1, "clipboard peer did not map")
        ipc.key_down_up(99)  # Print
        wait_for(clipboard.exists, "PNG selection did not reach focused Wayland client", timeout=10)
        with Image.open(clipboard) as image:
            assert image.format == "PNG" and image.width > 320 and image.height > 100
            image.load()
            assert image.getbbox()
        folder = root / "Pictures/Screenshots"
        if disk:
            wait_for(lambda: len(list(folder.glob("*.png"))) == 1,
                     "screenshot file not published", timeout=5)
            saved, = folder.glob("*.png")
            assert saved.read_bytes() == clipboard.read_bytes(), "clipboard differs from saved PNG"
            if "--native-capture-receipt" in sys.argv:
                wait_for(lambda: any(item["id"] == "taskbar/capture_folder" for item in ui.client_snapshot(identity)["toolbar"]),
                         "successful capture did not produce folder control")
                before_ids = desktop.window_ids(ui, identity)
                ui.client_click(identity, "taskbar/capture_folder")
                wait_for(lambda: bool(desktop.window_ids(ui, identity) - before_ids),
                         "capture folder did not open a real window", timeout=10)
                ui.client_click(identity, "taskbar/capture_dismiss")
                wait_for(lambda: not any(item["id"] in ("taskbar/capture_folder", "taskbar/capture_dismiss")
                                         for item in ui.client_snapshot(identity)["toolbar"]),
                         "capture receipt was not dismissed")
                assert saved.exists(), "dismissal removed the screenshot"
                print("PASS: native capture folder launches Files and dismissal retains saved screenshot")
        else:
            assert not (root / "Pictures").exists(), "clipboard-only created a destination"
        if picker:
            # Capture the settled scene before modal overlay, and find a
            # green pixel of the real SHM peer for isolated window picking.
            box = ipc.get_window_debug(identity)["client_box"]
            with Image.open(clipboard) as reference:
                rgb = reference.convert("RGB")
                green = next(((x, y) for y in range(110, rgb.height)
                              for x in range(rgb.width) if rgb.getpixel((x, y)) == (0, 255, 0)), None)
                if green is None:
                    green = next(((x, y) for y in range(rgb.height)
                                  for x in range(rgb.width) if rgb.getpixel((x, y)) == (0, 255, 0)), None)
            assert green, "real window content missing"
            def open_picker():
                ipc.key(29, True)
                ipc.key(42, True)
                ipc.key_down_up(31)
                ipc.key(42, False)
                ipc.key(29, False)
                wait_for(lambda: (ui.client_snapshot(identity).get("menu") or {}).get("kind") == "capture",
                         "capture picker did not open")
            def changed_size(pred):
                try:
                    with Image.open(clipboard) as image:
                        return pred(image.size)
                except (OSError, FileNotFoundError):
                    return False
            open_picker()
            ipc.key_down_up(1)
            wait_for(lambda: (ui.client_snapshot(identity).get("menu") or {}).get("kind") != "capture", "Escape did not dismiss picker")
            before = clipboard.read_bytes()
            open_picker()
            x, y = box["x"] + 40, box["y"] + 130
            ipc.move_cursor(x, y)
            ipc.pointer_button(0x110, True)
            ipc.move_cursor(x + 64, y + 48)
            ipc.pointer_button(0x110, False)
            wait_for(lambda: changed_size(lambda s: s == (64, 48)), "region PNG missing", timeout=10)
            assert clipboard.read_bytes() != before
            open_picker()
            ui.client_click(identity, {"menu": "capture/window"})
            ipc.click_at(box["x"] + green[0], box["y"] + green[1])
            wait_for(lambda: changed_size(lambda s: s[0] <= 18 and s[1] <= 14),
                     "isolated window PNG missing", timeout=10)
            with Image.open(clipboard) as image:
                assert (0, 255, 0) in list(image.convert("RGB").getdata()), "window capture lost green content"
            open_picker()
            ui.client_click(identity, {"menu": "capture/monitor"})
            wait_for(lambda: changed_size(lambda s: s[0] > 320 and s[1] > 100),
                     "picker fullscreen PNG missing", timeout=10)
            assert not (root / "Pictures").exists()
            print("PASS: native screenshot picker cancellation, region, isolated window and fullscreen")

            def destination(option, text):
                open_picker()
                ui.client_click(identity, {"menu": "capture/destination"})
                ui.client_click(identity, {"menu": "capture/" + option})
                wait_for(lambda: f"screenshot_save_to_disk = {text}" in native_config.read_text(),
                         "destination did not persist", timeout=5)
                wait_for(lambda: any(row["id"] == "capture/monitor" and row["enabled"]
                                     for row in ui.client_snapshot(identity)["menu"]["rows"]),
                         "destination write not acknowledged", timeout=5)
            destination("save_to_disk", "true")
            ui.client_click(identity, {"menu": "capture/monitor"})
            wait_for(lambda: len(list(folder.glob("*.png"))) == 1, "saved screenshot missing", timeout=10)
            destination("clipboard_only", "false")
            ipc.key_down_up(1)
            print("PASS: native screenshot split control publishes both preferences")
        peer.terminate()
        peer.wait(timeout=5)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        if picker:
            # Reopen a fresh desktop with the same config and prove Print
            # follows the saved clipboard-only choice, not an in-memory flag.
            clipboard.unlink()
            server = launch(command, WAYLAND_DISPLAY="unused")
            assert select.select([server.stdout], [], [], 5)[0]
            assert server.stdout.readline().strip() == "ready " + child
            ipc.wait_for("window_mapped", app_id=app)
            window, = [item for item in ipc.get_windows() if item["app_id"] == app]
            identity = window["id"]
            ipc.maximize(identity)
            wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                     "restarted desktop did not settle")
            peer = launch([out / "client", "interactive"], WAYLAND_DISPLAY=child,
                          REDIWM_TEST_CLIPBOARD_PNG=str(clipboard))
            wait_for(lambda: len(desktop.window_ids(ui, identity)) == 1, "restarted peer did not map")
            ipc.key_down_up(99)
            wait_for(clipboard.exists, "restarted screenshot not copied", timeout=10)
            assert len(list(folder.glob("*.png"))) == 1, "clipboard-only restart wrote a second file"
            peer.terminate()
            peer.wait(timeout=5)
            ipc.close_window(identity)
            assert server.wait(timeout=5) == 0
            print("PASS: native screenshot destination survives a real desktop restart")
        print("PASS: native Print screenshot and " + ("file plus clipboard" if disk else "clipboard-only"))
        sys.exit(0)

    if "--emoji-picker" in sys.argv:
        assert desktop_binary
        import time
        import desktop
        from ui_driver import UIDriver
        from emoji_picker import catalog_id
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "emoji test needs a larger nested viewport", timeout=5)
        path = root / "emoji.txt"
        path.write_bytes(b"")
        editor = launch([binaries / "rediwm-editor", path], WAYLAND_DISPLAY=child)
        wait_for(lambda: len(desktop.window_ids(ui, identity)) == 1, "Editor did not map")
        desktop.control(ipc, 52)  # Ctrl+period
        def emoji_menu():
            menu = ui.client_snapshot(identity).get("menu")
            return menu if menu and menu["kind"] == "emoji" else None
        wait_for(emoji_menu, "native emoji picker did not open")
        target = f"emoji/{catalog_id('😀')}"
        wait_for(lambda: any(row["id"] == target for row in emoji_menu()["rows"]),
                 "catalog emoji missing")
        ui.client_click(identity, {"menu": target})
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Emoji selection did not close picker")
        # Allow the actual Wayland clipboard transfer to finish before save.
        time.sleep(.6)
        desktop.control(ipc, 31)
        wait_for(lambda: path.read_text() == "😀", "native emoji paste did not reach the original Editor", timeout=5)
        editor.terminate()
        editor.wait(timeout=5)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        print("PASS: native emoji hotkey, shared picker, focused Editor insertion and saved UTF-8")
        sys.exit(0)

    if "--calendar" in sys.argv:
        assert desktop_binary
        import desktop
        from PIL import ImageChops
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "calendar test needs a larger nested viewport", timeout=5)
        ui.client_click(identity, "taskbar/clock")
        def calendar_menu():
            menu = ui.client_snapshot(identity).get("menu")
            return menu if menu and menu["kind"] == "calendar" else None
        rows = wait_for(calendar_menu, "native calendar did not open")["rows"]
        assert {r["id"] for r in rows} == {"calendar/today", "calendar/previous_month", "calendar/next_month"}
        before = desktop.picture(ipc, identity, root)
        ui.client_click(identity, {"menu": "calendar/next_month"})
        wait_for(lambda: ImageChops.difference(before, desktop.picture(ipc, identity, root)).getbbox(),
                 "next month did not repaint", timeout=5)
        ui.client_click(identity, {"menu": "calendar/today"})
        ipc.key_down_up(1)
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Escape did not close calendar")
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        print("PASS: native clock calendar, rendered month navigation, today and Escape")
        sys.exit(0)

    if "--power-menu" in sys.argv:
        assert desktop_binary
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "power menu test needs a larger nested viewport", timeout=5)
        ui.client_click(identity, "taskbar/start")
        wait_for(lambda: ui.client_snapshot(identity).get("menu"), "Start did not open")
        ui.client_click(identity, "start/power")
        def power_menu():
            menu = ui.client_snapshot(identity).get("menu")
            return menu if menu and menu["kind"] == "power" else None
        rows = wait_for(power_menu, "Start power action did not open the menu")["rows"]
        by_id = {row["id"]: row for row in rows}
        assert len(by_id) == 5, rows
        for action in ("restart", "suspend", "poweroff"):
            assert not by_id["power/" + action]["enabled"], by_id
        assert by_id["power/logout"]["enabled"]
        ipc.key_down_up(1)
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Escape did not close power")
        ui.client_click(identity, "taskbar/start")
        ui.client_click(identity, "start/power")
        wait_for(power_menu, "Power menu did not reopen")
        ui.client_click(identity, {"menu": "power/logout"})
        assert server.wait(timeout=5) == 0
        print("PASS: native Start Power, nested global power refusal, Escape and clean logout")
        sys.exit(0)

    if "--media-fixture" in sys.argv:
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "media test needs a larger nested viewport", timeout=5)
        ui.client_click(identity, "taskbar/volume")

        def rows():
            menu = ui.client_snapshot(identity).get("menu")
            return {r["id"]: r for r in menu["rows"]} if menu and menu["kind"] == "volume" else {}

        wait_for(lambda: rows().get("volume/media_seek", {}).get("enabled", False),
                 "private MPRIS player did not appear", timeout=10)
        ui.client_click(identity, {"menu": "volume/media_play_pause"})
        assert reader.wait_count(1), "Pause did not reach the private player"
        reader.expect(["Pause"])
        ui.client_click(identity, {"menu": "volume/media_next"})
        assert reader.wait_count(2), "Next did not reach the private player"
        reader.expect(["Pause", "Next"])

        seek = rows()["volume/media_seek"]
        first = ui.client_point(identity, seek, at={"x": .3})
        second = ui.client_point(identity, seek, at={"x": .7})
        ipc.move_cursor(*first)
        ipc.pointer_button(0x110, True)
        ipc.move_cursor(*second)
        reader.expect(["Pause", "Next"])
        ipc.pointer_button(0x110, False)
        assert reader.wait_count(3), "seek release did not reach the private player"
        reader.expect(["Pause", "Next", "SetPosition"])

        seek = rows()["volume/media_seek"]
        ipc.move_cursor(*ui.client_point(identity, seek, at={"x": .2}))
        ipc.pointer_button(0x110, True)
        ipc.key_down_up(1)
        ipc.pointer_button(0x110, False)
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Escape did not dismiss mixer")
        reader.expect(["Pause", "Next", "SetPosition"])
        ipc.key_down_up(164)
        assert reader.wait_count(4), "playback key did not reach private player"
        reader.expect(["Pause", "Next", "SetPosition", "PlayPause"])

        ui.client_click(identity, "taskbar/volume")
        wait_for(lambda: "volume/media_seek" in rows(), "media section did not reopen")
        reader.close()
        stop(fixture)
        wait_for(lambda: "volume/media_seek" not in rows(), "lost MPRIS owner left stale seek row")
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        print("PASS: native MPRIS mixer controls, single seek release, cancellation, hardware playback and player retirement")
        sys.exit(0)

    if "--volume" in sys.argv:
        import json
        import re
        from ui_driver import UIDriver
        ui = UIDriver(ipc)
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "volume test needs a larger nested viewport", timeout=5)
        ui.client_click(identity, "taskbar/volume")

        def rows():
            menu = ui.client_snapshot(identity).get("menu")
            return {r["id"]: r for r in menu["rows"]} if menu and menu["kind"] == "volume" else {}

        def live_control(name):
            return rows().get(name, {}).get("enabled", False)

        wait_for(lambda: live_control("volume/output_mute") and live_control("volume/input_mute"),
                 "private audio defaults not available", timeout=10)
        ui.client_click(identity, {"menu": "volume/output_mute"})
        wait_for(lambda: "yes" in pactl("get-sink-mute", "osd_test"), "output mute not confirmed")
        ui.client_click(identity, {"menu": "volume/output_volume"}, at={"x": .75})
        def output_level():
            values = [int(v) for v in re.findall(r"(\d+)%", pactl("get-sink-volume", "osd_test"))]
            return values and all(65 <= v <= 85 for v in values)
        wait_for(lambda: output_level() and "no" in pactl("get-sink-mute", "osd_test"),
                 "output slider did not set level and unmute")
        ui.client_click(identity, {"menu": "volume/input_mute"})
        wait_for(lambda: "yes" in pactl("get-source-mute", "osd_mic"), "microphone mute not confirmed")

        # Continuous silence creates a real playback stream only on the
        # private server. The inspected control must retain the stream index.
        player = launch(["paplay", "--raw", "--format=s16le", "--rate=48000", "--channels=2", "/dev/zero"])
        def playback():
            streams = json.loads(pactl("-f", "json", "list", "sink-inputs"))
            return streams[0] if len(streams) == 1 else None
        stream = wait_for(playback, "private playback stream did not appear", timeout=10)
        target = f"volume/stream_mute_{stream['index']}"
        wait_for(lambda: live_control(target), "stream mixer row missing")
        ui.client_click(identity, {"menu": target})
        wait_for(lambda: playback() and playback()["mute"], "stream mute not confirmed")
        player.terminate()
        player.wait(timeout=5)
        wait_for(lambda: target not in rows(), "retired stream remained in the mixer")
        ui.client_click(identity, {"menu": "volume/audio_settings"})
        def settings_rows():
            menu = ui.client_snapshot(identity).get("menu")
            return {r["id"]: r for r in menu["rows"]} if menu and menu["kind"] == "settings" else {}
        wait_for(lambda: settings_rows().get("settings/output_volume", {}).get("enabled"),
                 "Audio Settings did not open from the production mixer")
        ui.client_click(identity, {"menu": "settings/output_volume"}, at={"x": .35})
        def settings_level():
            values = [int(v) for v in re.findall(r"(\d+)%", pactl("get-sink-volume", "osd_test"))]
            return values and all(25 <= v <= 45 for v in values)
        wait_for(settings_level, "Settings output slider did not set the private device")
        ui.client_click(identity, {"menu": "settings/input_mute"})
        wait_for(lambda: "no" in pactl("get-source-mute", "osd_mic"), "Settings input mute did not toggle")
        settings_player = launch(["paplay", "--raw", "--format=s16le", "--rate=48000", "--channels=2", "/dev/zero"])
        settings_stream = wait_for(playback, "private Settings playback stream did not appear", timeout=10)
        settings_target = f"settings/stream_mute_{settings_stream['index']}"
        wait_for(lambda: settings_rows().get(settings_target, {}).get("enabled"), "Settings stream row missing")
        ui.client_click(identity, {"menu": settings_target})
        wait_for(lambda: playback() and playback()["mute"], "Settings stream mute not confirmed")
        settings_player.terminate()
        settings_player.wait(timeout=5)
        wait_for(lambda: settings_target not in settings_rows(), "retired stream remained in Settings")
        ui.client_click(identity, {"menu": "settings/general"})
        wait_for(lambda: "settings/output_volume" in settings_rows() and "settings/input_mute" not in settings_rows(),
                 "General Settings did not open")
        assert "settings/brightness" not in settings_rows(), "nested compositor exposed real host backlight"
        ui.client_click(identity, {"menu": "settings/close"})
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Settings did not close")
        ui.client_click(identity, "taskbar/start")
        ui.client_click(identity, "start/settings")
        wait_for(lambda: "settings/general" in settings_rows(), "Start Settings did not open")
        ipc.key_down_up(1)
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Escape did not close Settings")
        ui.client_click(identity, "taskbar/volume")
        wait_for(lambda: live_control("volume/output_mute"), "mixer did not reopen")
        ipc.key_down_up(1)
        wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Escape did not close mixer")
        # The OSD has its own noninteractive surface inside the work area.
        # desktop.picture excludes the taskbar, so a changed tray icon cannot
        # satisfy this check. Its visible pixels must also retire.
        import desktop
        from PIL import ImageChops
        before = desktop.picture(ipc, identity, root)
        ui.client_click(identity, "taskbar/volume", button=0x112)
        wait_for(lambda: "yes" in pactl("get-sink-mute", "osd_test"), "middle-click did not mute")
        assert ImageChops.difference(before, desktop.picture(ipc, identity, root)).getbbox(), \
            "confirmed hardware OSD did not paint"
        wait_for(lambda: ImageChops.difference(before, desktop.picture(ipc, identity, root)).getbbox() is None,
                 "hardware OSD failed to retire", timeout=5)
        ui.client_click(identity, "taskbar/volume", button=0x112)
        wait_for(lambda: "no" in pactl("get-sink-mute", "osd_test"), "middle-click did not unmute")
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        print("PASS: native volume tray, output slider/mute, input mute, live stream and retirement, real Audio Settings and Start routing, Escape, middle-click and OSD expiry")
        sys.exit(0)

    if "--notifications" in sys.argv:
        from notification_center import exercise_notifications
        ipc.maximize(identity)
        wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320,
                 "notification test needs a larger nested viewport", timeout=5)
        exercise_notifications(ipc, identity, env)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        sys.exit(0)

    if "--render-node" in sys.argv:
        import interop
        interop.render_node(launch, child, requested)
        print(f"Native render node passed: {requested}")

    if "--density" in sys.argv:
        client = Observer(launch([out / "client", "scaled"], WAYLAND_DISPLAY=child))
        client.expect("mapped")
        assert "density 120" in client.events and "logical NATIVE-1 320 240" in client.events, client.events
        output, = ipc.get_outputs()
        for scale in (1.5, 1.25, 1):
            before = len(client.events)
            ipc.request(query="set_output_config", params={"output": output["name"], "scale": scale})
            client.expect(f"density {round(120 * scale)}")
            changes = client.events[before:]
            assert f"mode NATIVE-1 0 {round(320 * scale)} {round(240 * scale)} 0" in changes, changes
            assert "logical NATIVE-1 320 240" in changes, changes
            ipc.wait_for("window_geometry_settled", window_id=identity)
            box = ipc.get_window_debug(identity)["client_box"]
            assert (box["width"], box["height"]) == (320, 240), box
            # The inset fixture places its red 4x3 input region at (40,40).
            # Derive parent coordinates again after each output change.
            x, y = box["x"] + 42, box["y"] + 41
            ipc.move_cursor(box["x"], box["y"])
            def painted_at_scale():
                ipc.wait_for_frame()
                px = round((x - output["x"]) * scale)
                py = round((y - output["y"]) * scale)
                return ipc.sample_pixels(px, py)["pixels"] == [0xffff0000]
            wait_for(painted_at_scale, f"missing red client pixel at {scale}x", timeout=4)
            ipc.move_cursor(x, y)
            client.expect("enter 2 1")
            ipc.click()
            client.expect("button 272 1")
            client.expect("button 272 0")
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        print("Nested density passed: physical modes, logical size and pointer routing across scale changes")
        sys.exit(0)

    if "--pacing" in sys.argv:
        import interop
        interop.pacing(launch, root, child)
        if "--vkcube" in sys.argv:
            interop.vulkan_fifo(launch, root, child, ipc, identity)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        sys.exit(0)

    if "--idle" in sys.argv:
        import inactivity
        inactivity.exercise(root, launch, child, ipc, identity)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        sys.exit(0)

    if "--color" in sys.argv:
        import color
        color.exercise(root, launch, child, ipc, identity)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        sys.exit(0)

    if "--security" in sys.argv:
        import security
        security.exercise(root, launch, child, out)
        security.exercise_lock(root, launch, child, out, ipc, identity, reports, palette)
        ipc.close_window(identity)
        assert server.wait(timeout=5) == 0
        assert not (root / child).exists()
        # Queue the supervisor's recovery command before the new desktop
        # starts. An external lock client cannot take over a built-in guard.
        reports, endpoint = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        stack.enter_context(reports)
        stack.enter_context(endpoint)
        reports.settimeout(6)
        reports.sendall(b"lock")
        recovered = launch(command, WAYLAND_DISPLAY="unused", REDIWM_SESSION_FD=str(endpoint.fileno()),
                           pass_fds=(endpoint.fileno(),))
        endpoint.close()
        assert reports.recv(32) == b"locked"
        assert recovered.stdout.readline().strip() == "ready " + child
        ipc.wait_for("window_mapped", app_id=app)
        window, = [item for item in ipc.get_windows() if item["app_id"] == app]
        ipc.wait_for("window_geometry_settled", window_id=window["id"])
        area = ipc.get_window_debug(window["id"])["client_box"]
        refusal = Observer(launch([root / "registry/fixture", "lock"], WAYLAND_DISPLAY=child))
        refusal.expect("finished")
        assert refusal.process.wait(timeout=5) == 0
        ipc.wait_for_frame()
        assert ipc.sample_pixels(area["x"] + area["width"] // 2,
                                 area["y"] + area["height"] // 2)["pixels"] == [0xff000000]
        ipc.close_window(window["id"])
        assert recovered.wait(timeout=5) == 0 and reports.recv(32) == b""
        print("Native startup guard passed: supervisor recovery before first frame")
        sys.exit(0)

    def observe(mode, *identity_args):
        observer = Observer(launch([out / "client", mode, *identity_args], WAYLAND_DISPLAY=child))
        observer.expect("mode 320 240")
        observer.expect("output-done")
        observer.expect("output-enter")
        observer.expect("mapped")
        assert "keymap" in observer.events and "repeat" in observer.events, observer.events
        return observer

    client = observe("inset")

    def capture():
        ipc.wait_for("window_geometry_settled", window_id=identity)
        box = ipc.get_window_debug(identity)["client_box"]
        print(box)
        def painted():
            ipc.wait_for_frame()
            return ipc.sample_pixels(box["x"] + 40, box["y"] + 40, 4, 3)["pixels"] == [0xffff0000] * 12
        wait_for(painted, "inner red rectangle missing", timeout=3)
        return box["width"], box["height"]

    assert capture() == (320, 240)
    work = None
    if desktop_binary:
        import desktop
        work = desktop.exercise_taskbar(ipc, identity, client)
        desktop.exercise_start(ipc, identity, client, root, child)
        desktop.exercise_running_choices(ipc, identity, client, observe)
    if desktop_binary:
        ipc.focus_window(identity)
        ordinary = observe("inset", "native.fixture.ordinary", "SHM sample")
        if "focus 0" not in ordinary.events:
            ordinary.expect("focus 0")
        client.expect("blur")
        ipc.key_down_up(67)  # F9, inert in the sample client.
        ordinary.expect("key 67 1")
        ordinary.expect("key 67 0")
        ordinary.process.terminate()
        ordinary.process.wait(timeout=5)
        client.expect("focus 0")
        print("Native normal map passed: new ordinary window received inert keyboard input without a click")
    overlay = observe("hole-no-focus" if desktop_binary else "hole")

    # The first client still owns keyboard focus underneath the overlay.
    # Taking focus out of the nested window must suspend delivery, then
    # restore that child even though a newer surface is above it.
    before_sibling = len(client.events)
    sibling = launch([binaries / "rediwm-calculator"], WAYLAND_DISPLAY=parent)
    ipc.wait_for("window_mapped", app_id="rediwm-calculator")
    client.expect("blur")
    ipc.key_down_up(9)
    ipc.focus_window(identity)
    client.expect("focus 0")
    assert not any(line.startswith("key ") for line in client.events[before_sibling:]), client.events[before_sibling:]
    sibling.terminate()
    sibling.wait(timeout=5)
    exercise(ipc, identity, client, overlay, lambda: observe("hole"))
    exercise_grabs(ipc, identity, observe("interactive"), root, launch, parent, child, work)
    ipc.maximize(identity)
    wait_for(lambda: ipc.get_window_debug(identity)["client_box"]["width"] > 320, "resize missing", timeout=3)
    width, height = capture()
    assert (width, height) != (320, 240)
    client.expect(f"mode {width} {height}")
    client.expect("output-done")
    membership = [event for event in client.events if event in ("output-enter", "output-leave")]
    # The taskbar test minimizes and restores by chip, keyboard and menu.
    expected = ["output-enter"] + ["output-leave", "output-enter"] * 3 if desktop_binary else ["output-enter"]
    assert membership == expected, membership
    if desktop_binary:
        import desktop
        desktop.exercise_input(ipc, identity, client, root, launch, parent)
    client.process.terminate()
    client.process.wait(timeout=5)
    box = ipc.get_window_debug(identity)["client_box"]

    # Sample the right-aligned expression in the default 360-wide app
    # window. Keep each read below the IPC message size limit.
    def display():
        ipc.wait_for_frame()
        return [pixel for y in range(36, 132, 24)
                for pixel in ipc.sample_pixels(box["x"] + 308, box["y"] + y, 40, 24)["pixels"]]

    wait_for(lambda: len(set(display())) == 1, "client did not clear", timeout=3)
    binary = binaries / "rediwm-calculator"
    if desktop_binary:
        entry = desktop.launch_calculator(ipc, identity, root)
    else:
        calculator = launch([binary], WAYLAND_DISPLAY=child)
    wait_for(lambda: len(set(display())) > 1, "Calculator did not paint", timeout=4)
    initial = display()
    ipc.key_down_up(8)  # 7
    wait_for(lambda: display() != initial, "Calculator did not render input", timeout=3)
    ipc.key_down_up(1)  # Escape clears the expression.
    wait_for(lambda: display() == initial, "Calculator did not clear input", timeout=3)
    ipc.key(29, True)
    ipc.key_down_up(16)  # Ctrl+Q
    ipc.key(29, False)
    if desktop_binary:
        wait_for(lambda: len(set(display())) == 1, "desktop-launched Calculator did not close", timeout=5)
        entry.unlink()
        desktop.launch_from_start(ipc, identity)
        wait_for(lambda: len(set(display())) > 1, "Start did not launch Calculator", timeout=5)
        ipc.key(29, True)
        ipc.key_down_up(16)
        ipc.key(29, False)
        wait_for(lambda: len(set(display())) == 1, "Start-launched Calculator did not close", timeout=5)
        desktop.exercise_clipboard(ipc, identity, root, launch, child, binaries / "rediwm-editor")
        desktop.exercise_activation(ipc, identity, root, launch, child, binaries)
        desktop.exercise_ime(ipc, identity, root, launch, child, parent, binaries)
        if "--toolkits" in sys.argv:
            import toolkits
            toolkits.exercise(ipc, identity, root, launch, child)
        print("Desktop launcher passed: real Calculator focused on the child socket")
    else:
        assert calculator.wait(timeout=5) == 0
    print("Calculator passed: paint, digit, clear and Ctrl+Q")
    if "--interop" in sys.argv[2:]:
        import interop
        interop.pointer_protocols(launch, root, child, ipc, box)
        interop.drop(launch, root, child, ipc, box, out)
        interop.popups(launch, root, child, ipc, box, identity if desktop_binary else None)
        interop.presentation(launch, root, child, out)
        interop.pixels(launch, root, child, ipc, box)
        interop.video(launch, root, child, ipc, box, binaries / "rediwm-video", identity if desktop_binary else None)
    if "--dmabuf" in sys.argv[2:]:
        import interop
        interop.dmabuf(launch, root, child, ipc, box)
    if "--timelines" in sys.argv[2:]:
        import interop
        interop.timelines(launch, root, child, out)
    ipc.close_window(identity)
    assert server.wait(timeout=5) == 0
    assert not (root / child).exists()
    print("RediWM parent passed: capture, resize and close")
