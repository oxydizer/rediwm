"""Exercise the shipped Desktop App in the independent nested process."""
from array import array
from pathlib import Path
import shlex
import sys
import time

from PIL import Image, ImageChops

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from desktop_zoom import wait_for


def disable_clock(root, env):
    # Disable the clock so the idle check can cross a minute boundary.
    settings = root / "bar.toml"
    settings.write_text('[compositor]\ntaskbar_items = ["left:start","left:windows","right:tray","right:battery","right:wifi","right:volume","-right:clock"]\n')
    env["REDIWM_CONFIG"] = str(settings)


def launcher_commands(binary, root, wallpaper):
    from pdf_viewer import generate_fixture_pdf

    document = root / "sample.pdf"
    generate_fixture_pdf(document)
    args = {"rediwm-files": [root], "rediwm-images": [wallpaper], "rediwm-pdf": [document]}
    entries = binary.parent.parent / "share/applications"
    launched = set()
    for entry in sorted(entries.glob("*.desktop")):
        executable, = [line[5:] for line in entry.read_text().splitlines() if line.startswith("Exec=")]
        program, *options = shlex.split(executable)
        name = Path(program).name
        # The audio service publishes MPRIS without a window.
        if name == "rediwm-player":
            continue
        assert Path(program) == binary.with_name(name), entry
        assert name not in launched, entry
        launched.add(name)
        assert options in ([], ["%f"], ["%F"]), (entry, options)
        yield program, *args.get(name, [])
    programs = set((binary.parent.parent / "programs").read_text().splitlines())
    helpers = {"rediwm-native-desktop", "rediwm-native-session", "rediwm-player",
               "rediwm-files-terminal", "rediwm-keys", "rediwm-firewall-helper", "rediwm-share-picker", "rediwm-image-decode", "rediwm-recorder"}
    assert launched == programs - helpers, (launched, programs - helpers)


def check(binary, path, env, launch, send, expect):
    root = path.parent
    desktop = root / "Desktop"
    desktop.mkdir()
    config = root / "rediwm-desktop"
    config.mkdir()
    wallpaper = root / "background.png"
    width, height = 320, 240
    background = 0xff305070
    Image.new("RGB", (width, height), (48, 80, 112)).save(wallpaper)
    # Legacy desktop-local wallpaper must not override compositor selection.
    legacy = root / "legacy.png"
    Image.new("RGB", (width, height), (255, 0, 0)).save(legacy)
    (config / "config.toml").write_text(f'wallpaper = "{legacy}"\nbottom_exclusion = 0\n')
    env.update(XDG_DATA_HOME=str(root / "data"), XDG_STATE_HOME=str(root / "state"),
               XDG_CACHE_HOME=str(root / "cache"), REDIWM_DESKTOP_BUILTINS="0")
    disable_clock(root, env)
    case = sys.argv[sys.argv.index("--wallpaper-case") + 1] if "--wallpaper-case" in sys.argv else "absolute"
    user_wallpapers = root / "data/rediwm/wallpapers"
    user_wallpapers.mkdir(parents=True)
    fallback = user_wallpapers / "default.png"
    # Different fallback color detects silent use in the named/theme cases.
    fallback_color = (48, 80, 112) if case in ("default", "unset", "invalid", "corrupt") else (255, 0, 0)
    Image.new("RGB", (width, height), fallback_color).save(fallback)
    settings = Path(env["REDIWM_CONFIG"])
    with settings.open("a") as file:
        if case == "absolute":
            file.write(f'wallpaper = "{wallpaper}" # inline comment\n')
        elif case == "tilde":
            file.write('wallpaper = "~/background.png"\n')
        elif case == "name":
            Image.open(wallpaper).save(user_wallpapers / "named.png")
            file.write('wallpaper = "named.png"\n')
        elif case == "invalid":
            file.write('wallpaper = "/nonexistent/native-wallpaper.png"\n')
        elif case == "corrupt":
            broken = root / "broken.png"
            broken.write_bytes(b"not an image")
            file.write(f'wallpaper = "{broken}"\n')
        elif case == "default":
            file.write('wallpaper = ""\n')
        elif case == "unset":
            pass
        elif case in ("theme", "override"):
            pack = root / "data/rediwm/themes/native-wallpaper-fixture"
            (pack / "wallpapers").mkdir(parents=True)
            color = (48, 80, 112) if case == "theme" else (255, 0, 0)
            Image.new("RGB", (width, height), color).save(pack / "wallpapers/pack.png")
            (pack / "theme.toml").write_text('[meta]\nname = "Wallpaper fixture"\n[assets]\nwallpaper = "pack.png"\n')
            if case == "override":
                file.write(f'wallpaper = "{wallpaper}"\n')
            file.write('[theme]\nbase = "native-wallpaper-fixture"\n')
        else:
            raise AssertionError(f"unknown wallpaper case {case}")
        # Exercise the cascade while comparing the raw 4x3 SHM pixels.
        file.write('[[window_rules]]\napp_id = "sample"\ndecorations = "client"\n')
    if "--session" in sys.argv:
        from supervised import ready_socket
        env["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={root}/no-user-bus"
        server = launch(str(binary.with_name("rediwm-native-session")), None, path.stem)

        child = wait_for(lambda: ready_socket(server, root, root / "state"),
                         "supervisor did not publish a private socket", timeout=10)
        env["WAYLAND_DISPLAY"] = child
    else:
        child = env["WAYLAND_DISPLAY"]
        server = launch(str(binary), "ready " + child, path.stem, child)
    # The default bar occupies a bottom strip. Compare the entire exposed
    # desktop and account for the window chip below it.
    def background_rows():
        frame = array("I", path.read_bytes())
        return next((i // width for i, pixel in enumerate(frame) if pixel != background), height)

    wait_for(lambda: 0 < background_rows() < height, "wallpaper or taskbar did not appear", timeout=5)
    rows = background_rows()
    assert rows > height // 2, rows
    empty = array("I", [background]) * (width * rows)

    def exposed():
        return path.read_bytes()[:len(empty) * empty.itemsize]
    entry = desktop / "Native desktop.txt"
    entry.write_text("Native scene integration\n")

    def painted():
        pixels = array("I", exposed())
        return sum(color != background for color in pixels) > 150

    wait_for(painted, "worker did not paint the new desktop entry", timeout=5)
    entry.unlink()
    wait_for(lambda: exposed() == empty.tobytes(), "removed desktop entry stayed visible", timeout=5)
    client = launch("client", "mapped", "base")
    expected = empty[:]
    # The first window opens at the start of Classic's cascade, whatever
    # offset its client attached the buffer with.
    cascade = 50
    for y in range(3):
        for x in range(4):
            expected[(y + cascade) * width + x + cascade] = 0xff000000 | (y << 8) | x
    wait_for(lambda: exposed() == expected.tobytes(), "client did not cover desktop", timeout=3)
    send(client, "u")
    expect(client, "unmapped")
    send(client, "q")
    assert client.wait(timeout=5) == 0
    wait_for(lambda: exposed() == empty.tobytes(), "desktop did not recover on unmap", timeout=3)
    wait_for(lambda: background_rows() == rows, "taskbar moved after client unmap", timeout=3)
    if "--bundled" in sys.argv:
        # No outer compositor, host PATH launcher or test input is needed.
        # Observe the application through the independent parent's output.
        commands = [(str(binary.with_name(name)),) for name in ("rediwm-calculator", "rediwm-editor")]
        if "--launchers" in sys.argv:
            env.update(SHELL="/usr/bin/bash", REDIWM_FILES_DEVICES="0")
            commands = launcher_commands(binary, root, wallpaper)
        for program, *args in commands:
            process = launch(program, None, *args)

            def mapped():
                assert process.poll() is None, (program, process.returncode)
                return painted()

            wait_for(mapped, f"{program} did not paint over the wallpaper", timeout=6)
            process.terminate()
            process.wait(timeout=5)
            wait_for(lambda: exposed() == empty.tobytes(), f"{program} left stale pixels", timeout=5)
            print(f"Bundled {Path(program).name} passed: native display, paint and disconnect", flush=True)
    # Allow the chip removal and final child frame callback to reach the parent.
    time.sleep(0.15)
    before = path.stat()
    time.sleep(0.4)
    after = path.stat()
    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns), "idle desktop republished"
    server.terminate()
    assert server.wait(timeout=5) == 0
    assert not (root / child).exists(), "desktop socket survived shutdown"
    print("Native desktop passed: wallpaper, worker rescan, client stacking, unmap and idle")


def picture(ipc, identity, root):
    from ui_driver import UIDriver
    area = UIDriver(ipc).client_snapshot(identity)["viewport"]
    ipc.wait_for_frame()
    path = root / "desktop.png"
    path.unlink(missing_ok=True)
    ipc.screenshot(path=str(path), window_id=identity)
    with Image.open(path) as image:
        x, y = round(area["x"]), round(area["y"])
        return image.crop((x, y, x + round(area["w"]), y + round(area["h"]))).convert("RGB")


def control(ipc, code):
    ipc.key(29, True)
    ipc.key_down_up(code)
    ipc.key(29, False)


def window_controls(ui, identity):
    return [item for item in ui.client_snapshot(identity)["toolbar"]
            if item["id"].startswith("taskbar/window/")]


def window_ids(ui, identity):
    return {item["id"] for item in window_controls(ui, identity)}


def exercise_input(ipc, identity, client, root, launch, parent):
    # The sole SHM child covers a 4x3 rectangle near the top left plus
    # a one-pixel overhang. The desktop is empty. Verify focus on exposed
    # background using the center of the settled client area.
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2
    assert not any((root / "Desktop").iterdir())
    ipc.move_cursor(x, y)
    ipc.click()
    client.expect("blur")

    blank = picture(ipc, identity, root)
    original = root / "Desktop/alpha"
    original.write_bytes(b"desktop input fixture")
    wait_for(lambda: picture(ipc, identity, root) != blank, "file did not appear after worker wake", timeout=5)

    control(ipc, 30)
    ipc.key_down_up(60)  # F2
    control(ipc, 30)
    ipc.key_down_up(48)  # b
    # Switch to the parent fixture's Latin American keymap. A dead acute
    # followed by A must arrive as one composed character on the desktop.
    from dead_keys import ACUTE, A, ENTER, compile_client
    from seat import Observer

    compile_client(root)
    keyboard = Observer(launch([root / "virtual-keyboard-client", "latam", ""], WAYLAND_DISPLAY=parent))
    keyboard.expect("ready")
    for key in (ACUTE, A, ENTER):
        for state in (1, 0):
            command = f"key {key} {state}"
            keyboard.process.stdin.write(command + "\n")
            keyboard.process.stdin.flush()
            keyboard.expect("ack " + command)
    keyboard.process.stdin.write("quit\n")
    keyboard.process.stdin.flush()
    assert keyboard.process.wait(timeout=5) == 0
    renamed = original.with_name("bá")
    wait_for(renamed.exists, "desktop did not rename its selected file", timeout=5)
    assert not original.exists() and renamed.read_bytes() == b"desktop input fixture"
    renamed.unlink()
    wait_for(lambda: picture(ipc, identity, root) == blank, "desktop did not recover after removing the file", timeout=5)
    print("Native desktop input passed: background focus, selection, composed F2 rename and rescan")


def launch_calculator(ipc, identity, root):
    # Populate a private desktop with exactly one controlled application.
    # Publish the complete, executable entry atomically before selecting it.
    entry = root / "rediwm-calculator.desktop"
    entry.write_bytes((root / "data/applications" / entry.name).read_bytes())
    entry.chmod(0o700)
    destination = root / "Desktop" / entry.name
    assert not any(destination.parent.iterdir())
    blank = picture(ipc, identity, root)
    entry.rename(destination)
    wait_for(lambda: picture(ipc, identity, root) != blank, "launcher did not appear", timeout=5)
    control(ipc, 30)
    ipc.key_down_up(28)  # Enter opens the selected launcher.
    return destination


def window_menu(ui, identity):
    menu = ui.client_snapshot(identity).get("menu")
    if menu is None:
        return None
    assert menu["kind"] == "window_menu", menu
    return [row["id"] for row in menu["rows"]]


def exercise_window_menu(ipc, identity, window, left, top):
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    show_menu, invalid_menu = 0x115, 0x116
    # The raw client requests the menu from a press inside its committed
    # surface. A fabricated serial must leave input with that client.
    ipc.move_cursor(left + 1, top + 1)
    ipc.click(invalid_menu)
    window.expect(f"button {invalid_menu} 0")
    assert window_menu(ui, identity) is None

    def choose(action):
        ipc.click(show_menu)
        wait_for(lambda: action in (window_menu(ui, identity) or []),
                 f"missing XDG window action {action}")
        ui.client_click(identity, {"menu": action})
        wait_for(lambda: window_menu(ui, identity) is None, "XDG menu stayed open")

    def on_top():
        return any(row["app_id"] == target["app_id"] and row.get("is_always_on_top") for row in ipc.get_windows())

    target = next(row for row in ipc.get_windows() if row["is_focused"])
    for wanted in (True, False):
        choose("always_on_top")
        wait_for(lambda: on_top() == wanted, "Always on Top did not change")
        ipc.move_cursor(left + 1, top + 1)
    choose("close")
    window.expect("close requested")
    print("XDG window menu passed: invalid serial, Always on Top and close")


def exercise_taskbar(ipc, identity, client):
    from ui_driver import UIDriver

    ui = UIDriver(ipc)

    wait_for(lambda: len(window_controls(ui, identity)) == 1, "missing taskbar control for the single client", timeout=5)
    chip, = window_controls(ui, identity)
    assert chip["enabled"] and chip["rect"]["w"] > 0 and chip["rect"]["h"] > 0, chip
    ui.client_click(identity, chip["id"])
    client.expect("blur")
    client.expect("inactive")
    box = ipc.get_window_debug(identity)["client_box"]

    def visible():
        ipc.wait_for_frame()
        return ipc.sample_pixels(box["x"] + 40, box["y"] + 40)["pixels"] == [0xffff0000]

    wait_for(lambda: not visible(), "minimized window still covered the desktop")
    ui.client_click(identity, chip["id"])
    client.expect("active")
    client.expect("focus 0")
    wait_for(visible, "taskbar did not restore the window")
    ui.client_click(identity, chip["id"])
    client.expect("blur")
    wait_for(lambda: not visible(), "second minimization did not hide the window")
    ipc.key(56, True)  # Alt+Tab restores a minimized window even without a visible chip.
    ipc.key_down_up(15)
    ipc.key(56, False)
    client.expect("focus 1")
    client.expect("key 56 0")
    assert not any(event.startswith("key 15 ") for event in client.events)
    wait_for(visible, "keyboard cycling did not restore the window")
    # Resolve the same mapping after every menu transition, including
    # while minimized. Escape must return keyboard focus without acting.
    secondary = 0x111
    ui.client_click(identity, chip["id"], button=secondary)
    rows = ["always_on_top", "close", "force_close"]
    wait_for(lambda: window_menu(ui, identity) == rows,
             "taskbar window actions missing")
    ipc.key_down_up(1)
    wait_for(lambda: window_menu(ui, identity) is None, "Escape did not dismiss window actions")
    client.expect("focus 0")
    assert visible()
    ui.client_click(identity, chip["id"])
    wait_for(lambda: not visible(), "the taskbar did not minimize the target")
    ui.client_click(identity, chip["id"], button=secondary)
    wait_for(lambda: window_menu(ui, identity) == rows, "a minimized target has other actions")
    ipc.key_down_up(108)  # Down
    ipc.key_down_up(28)  # Enter
    wait_for(lambda: window_menu(ui, identity) is None, "the keyboard did not choose a row")
    assert not visible(), "Always on Top restored a minimized window"
    ui.client_click(identity, chip["id"])
    wait_for(visible, "the taskbar did not restore the target")
    client.expect("focus 0")
    work = ui.client_snapshot(identity)["viewport"]
    assert 0 < work["h"] < box["height"], work
    print("Native taskbar passed: live controls, window actions, Escape and keyboard focus")
    return work


CALCULATOR_ROW = "start/app/rediwm-calculator.desktop"


def exercise_start(ipc, identity, client, root, child):
    from ui_driver import UIDriver
    ui = UIDriver(ipc)

    def menu():
        return ui.client_snapshot(identity).get("menu")

    def rows():
        current = menu()
        return [row["id"] for row in current["rows"]] if current else None

    def kind():
        current = menu()
        return current["kind"] if current else None

    def toggle_launcher():
        ipc.key(125, True)  # Left Super
        ipc.key_down_up(57)  # Space
        ipc.key(125, False)

    ui.client_click(identity, "taskbar/start")
    client.expect("blur")
    wait_for(lambda: rows() == [CALCULATOR_ROW] and kind() == "start", "missing anchored Start result", timeout=5)
    ipc.key_down_up(44)  # z
    wait_for(lambda: rows() == [], "query did not filter Start results")
    ipc.key_down_up(14)  # Backspace
    wait_for(lambda: rows() == [CALCULATOR_ROW], "Backspace did not restore results")
    ipc.key_down_up(1)  # Escape
    wait_for(lambda: rows() is None, "Escape did not dismiss Start")
    client.expect("focus 0")
    # Real parent keyboard events: a lone Super is not a chord. The
    # focused application receives its press and release before Start
    # takes focus. Both left and right Super toggle only on release.
    for super_key in (125, 126):
        ipc.key(super_key, True)
        client.expect(f"key {super_key} 1")
        assert kind() is None, "Super press opened Start before release"
        ipc.key(super_key, False)
        client.expect(f"key {super_key} 0")
        client.expect("blur")
        wait_for(lambda: kind() == "start" and rows() == [CALCULATOR_ROW],
                 "lone Super did not open anchored Start", timeout=5)
        ipc.key(super_key, True)
        assert kind() == "start", "Super press closed Start before release"
        ipc.key(super_key, False)
        wait_for(lambda: kind() is None, "lone Super did not close Start")
        client.expect("focus 0")
    # A non-Super key in the gesture cancels the tap, while the
    # application's ordinary input pair remains intact.
    ipc.key(125, True)
    ipc.key_down_up(37)  # K, unbound in both default keymaps.
    ipc.key(125, False)
    client.expect("key 125 1")
    client.expect("key 37 1")
    client.expect("key 37 0")
    client.expect("key 125 0")
    assert kind() is None, "Super+K incorrectly toggled Start"

    # The configured shortcut opens the centered launcher, not anchored
    # Start. Repeating it dismisses that same mode; a held Super does not
    # turn a newly opened menu into a client keyboard event.
    toggle_launcher()
    client.expect("blur")
    wait_for(lambda: kind() == "launcher" and rows() == [CALCULATOR_ROW],
             "Win+Space did not open the launcher", timeout=5)
    toggle_launcher()
    wait_for(lambda: kind() is None, "Win+Space did not dismiss launcher")
    client.expect("focus 0")

    from ipc_client import IPCClient
    # Connect to the actual inner native IPC, not the outer Classic
    # automation socket that injects keyboard and pointer events.
    with IPCClient(root / f"rediwm-{child}.sock") as native:
        native.action("open_launcher")
        client.expect("blur")
        wait_for(lambda: kind() == "launcher" and rows() == [CALCULATOR_ROW],
                 "native IPC did not open launcher", timeout=5)
        ipc.key_down_up(44)  # z: filter the single private application.
        wait_for(lambda: rows() == [], "launcher query did not filter")
        native.action("open_launcher")
        assert kind() == "launcher" and rows() == [], "IPC re-open changed the search"
        ipc.key_down_up(1)  # Escape clears the query before closing launcher.
        wait_for(lambda: kind() == "launcher" and rows() == [CALCULATOR_ROW],
                 "first Escape did not clear launcher search")
        native.action("open_start_menu")
        wait_for(lambda: kind() == "start" and rows() == [CALCULATOR_ROW],
                 "native IPC did not change to anchored Start")
        native.action("open_start_menu")
        assert kind() == "start", "idempotent Start IPC closed menu"

    # Ctrl+Q must reach the actual new process, then focus returns without
    # leaking the triggering Enter. Test the original Start route as well
    # as the newly added launcher route against the same private app.
    ipc.key_down_up(28)
    client.expect("focus 0")  # Enter closes the menu.
    client.expect("blur")  # The directly launched process took focus.
    wait_for(lambda: len(window_controls(ui, identity)) == 2,
             "Start did not map a second window", timeout=5)
    control(ipc, 16)
    wait_for(lambda: len(window_controls(ui, identity)) == 1,
             "the newly launched app did not get keyboard focus", timeout=5)
    # A fast exit can return focus before Ctrl is released. Drain that
    # transition through an explicit input round trip on the old window.
    client.expect("focus")
    ipc.key_down_up(48)
    client.expect("key 48 1")
    client.expect("key 48 0")
    assert not any(event.startswith(("key 28 ", "key 1 ", "key 57 ")) for event in client.events), client.events

    toggle_launcher()
    client.expect("blur")
    wait_for(lambda: kind() == "launcher" and rows() == [CALCULATOR_ROW],
             "launcher did not restore the private app after Start launch")
    ipc.key_down_up(28)
    client.expect("focus 0")
    client.expect("blur")
    wait_for(lambda: len(window_controls(ui, identity)) == 2,
             "launcher did not map a second window", timeout=5)
    control(ipc, 16)
    wait_for(lambda: len(window_controls(ui, identity)) == 1,
             "launcher app did not get keyboard focus", timeout=5)
    client.expect("focus")
    ipc.key_down_up(48)
    client.expect("key 48 1")
    client.expect("key 48 0")
    assert not any(event.startswith(("key 28 ", "key 1 ", "key 57 ")) for event in client.events), client.events
    print("Native Start and launcher passed: shortcut toggle, IPC mode, search, dismissal and actual app launch focus")


def exercise_running_choices(ipc, identity, client, observe):
    """The actual catalog's running-app drill must choose specific mappings."""
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    initial = window_ids(ui, identity)
    assert len(initial) == 1, initial

    def mapped(title):
        before = window_ids(ui, identity)
        peer = observe("inset", "rediwm-calculator", title)
        added = wait_for(lambda: window_ids(ui, identity) - before,
                         "missing mapped app window", timeout=5)
        chip, = added
        return "start/window/" + chip.rsplit("/", 1)[1], peer

    windows = dict((mapped("Alpha"), mapped("Beta")))
    before = window_ids(ui, identity)
    assert len(before) == 3, before

    def menu_rows():
        menu = ui.client_snapshot(identity).get("menu")
        return [row["id"] for row in menu["rows"]] if menu else None

    def visible_windows():
        return [row for row in menu_rows() or [] if row.startswith("start/window/")]

    def start_drill():
        ui.client_click(identity, "taskbar/start")
        wait_for(lambda: CALCULATOR_ROW in (menu_rows() or []),
                 "missing running app result")
        ui.client_click(identity, {"menu": CALCULATOR_ROW})
        wait_for(visible_windows, "click launched a copy instead of opening choices")

    start_drill()
    first_row = wait_for(visible_windows, "no visible window card")[0]
    assert first_row in windows, visible_windows()
    assert window_ids(ui, identity) == before
    ui.client_click(identity, {"menu": first_row})
    wait_for(lambda: menu_rows() is None, "window choice did not close Start")
    ipc.key_down_up(48)
    windows[first_row].expect("key 48 1")
    windows[first_row].expect("key 48 0")

    # The centered launcher uses the same drill and real selection. The
    # tiny nested output clips cards, so Down must reveal the other row.
    ipc.key(125, True)
    ipc.key_down_up(57)
    ipc.key(125, False)
    wait_for(lambda: CALCULATOR_ROW in (menu_rows() or []), "launcher did not open")
    ipc.key_down_up(28)
    wait_for(visible_windows, "Enter did not open running app choices")
    assert window_ids(ui, identity) == before
    other, = set(windows) - {first_row}
    ipc.key_down_up(108)  # Down
    wait_for(lambda: other in visible_windows(), "other window was not revealed")
    ipc.key_down_up(28)
    wait_for(lambda: menu_rows() is None, "keyboard window choice did not close launcher")
    ipc.key_down_up(46)
    windows[other].expect("key 46 1")
    windows[other].expect("key 46 0")

    # Hold a real pointer press on a painted choice, retire that mapping,
    # then release over the rebuilt drill with two surviving same-app
    # mappings. No stale focus, fallthrough launch or retargeted click.
    gamma_row, gamma_peer = mapped("Gamma")
    windows[gamma_row] = gamma_peer
    start_drill()
    retiring = wait_for(visible_windows, "no painted row to retire")[0]
    item = ui.client_locate(identity, {"menu": retiring})
    x, y = ui.client_point(identity, item)
    ipc.move_cursor(x, y)
    ipc.pointer_button(0x110, True)
    try:
        windows[retiring].process.terminate()
        windows[retiring].process.wait(timeout=5)
        wait_for(lambda: len(window_ids(ui, identity)) == 3 and
                 visible_windows() and retiring not in visible_windows(),
                 "retired mapping remained in the drill")
    finally:
        ipc.pointer_button(0x110, False)
    del windows[retiring]
    assert menu_rows() is not None and visible_windows(), "stale release closed chooser"
    assert len(window_ids(ui, identity)) == 3, "stale release spawned another instance"
    ui.client_click(identity, {"menu": "start/drill/new"})
    wait_for(lambda: menu_rows() is None and len(window_ids(ui, identity)) == 4,
             "explicit New Window did not map the real catalog app", timeout=5)
    control(ipc, 16)
    wait_for(lambda: len(window_ids(ui, identity)) == 3,
             "new real app did not receive focus and exit", timeout=5)
    for peer in windows.values():
        peer.process.terminate()
        peer.process.wait(timeout=5)
    wait_for(lambda: window_ids(ui, identity) == initial, "fixture left stale windows")
    ipc.key_down_up(48)
    client.expect("key 48 1")
    client.expect("key 48 0")
    print("Native running-app chooser passed: two mappings, pointer/keyboard focus, stale held release and explicit launch")


def launch_from_start(ipc, identity, row=CALCULATOR_ROW):
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    ui.client_click(identity, "taskbar/start")
    ui.client_click(identity, {"menu": row})
    wait_for(lambda: not ui.client_snapshot(identity).get("menu"), "Start did not close after launch")


def exercise_clipboard(ipc, identity, root, launch, child, binary):
    """Use two real Editor processes so the local copy buffer cannot satisfy paste."""
    from ui_driver import UIDriver
    ui = UIDriver(ipc)

    def editor(path):
        # Editor forwards another open in the same runtime to its primary.
        runtime = root / ("runtime-" + path.stem)
        runtime.mkdir(mode=0o700)
        before = window_ids(ui, identity)
        process = launch([binary, path], XDG_RUNTIME_DIR=str(runtime), XDG_STATE_HOME=str(runtime / "state"),
                         WAYLAND_DISPLAY=str(root / child))
        added = wait_for(lambda: window_ids(ui, identity) - before, f"Editor did not map for {path.name}", timeout=6)
        control, = added
        return process, control

    wait_for(lambda: not window_ids(ui, identity), "unexpected clients before clipboard test")
    source = root / "source.txt"
    target = root / "target.txt"
    content = "Native clipboard — café 雪\n" * 4096
    source.write_text(content)
    target.write_text("replace me")
    owner, owner_chip = editor(source)
    control(ipc, 30)  # Select all
    control(ipc, 46)  # Copy
    receiver, _ = editor(target)  # It has the keyboard as it opens.
    control(ipc, 30)
    before = picture(ipc, identity, root)
    control(ipc, 47)  # Paste through the offered UTF-8 pipe

    # Another shortcut cancels an outstanding Editor paste. Wait for the
    # large block of text to appear, ignoring caret and selection changes.
    def filled():
        after = picture(ipc, identity, root)
        diff = ImageChops.difference(before, after)
        min_text_pixels = 10000
        return sum(diff.convert("L").histogram()[1:]) > min_text_pixels

    wait_for(filled, "Editor did not paint the pasted text", timeout=6)
    control(ipc, 31)
    wait_for(lambda: target.read_bytes() == source.read_bytes(), "cross-process Editor clipboard did not match", timeout=6)
    owner.terminate()
    owner.wait(timeout=5)
    wait_for(lambda: owner_chip not in window_ids(ui, identity), "clipboard owner did not unmap")
    control(ipc, 17)  # Close the saved receiver after source destruction.
    assert receiver.wait(timeout=5) == 0
    wait_for(lambda: not window_ids(ui, identity), "clipboard receiver did not unmap")
    print("Native clipboard passed: two Editors, UTF-8 pipe, owner exit and saved bytes")


def exercise_activation(ipc, identity, root, launch, child, binaries):
    """Files passes the input-authorized activation token to the Editor singleton."""
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    directory = root / "Documents"
    directory.mkdir()
    document = directory / "handoff.txt"
    document.write_text("opened from Files")
    trace = root / "editor-protocol.log"
    with trace.open("w") as log:
        editor = launch([binaries / "rediwm-editor"], WAYLAND_DISPLAY=child, WAYLAND_DEBUG="client", stderr=log)
        wait_for(lambda: len(window_ids(ui, identity)) == 1, "initial Editor did not map", timeout=5)
        original = window_ids(ui, identity)
        files = launch([binaries / "rediwm-files", directory], WAYLAND_DISPLAY=child, GIO_USE_VFS="local", REDIWM_FILES_DEVICES="0", XDG_DATA_DIRS="/usr/share")
        added = wait_for(lambda: window_ids(ui, identity) - original, "Files did not map", timeout=5)
        # Files opened with the keyboard: a click on its chip would minimize it.
        ipc.key_down_up(102)  # Home gives the sole document keyboard focus.
        ipc.key_down_up(57)  # Open the selected text document with the bundled editor.

        def activated():
            events = trace.read_text()
            return ('set_title("handoff.txt' in events and '.activate(' in events and
                    sum('wl_keyboard' in line and '.enter(' in line for line in events.splitlines()) >= 2)

        wait_for(activated, "Files did not activate the existing Editor", timeout=7)
        assert window_ids(ui, identity) == original | added, "opening the document created another window"
        control(ipc, 30)
        ipc.key_down_up(48)  # b
        control(ipc, 31)
        wait_for(lambda: document.read_text() == "b", "the reactivated Editor did not save keyboard input")
        files.terminate()
        editor.terminate()
        files.wait(timeout=5)
        editor.wait(timeout=5)
    wait_for(lambda: not window_ids(ui, identity), "Files or Editor stayed mapped")
    print("Native activation passed: Files to running Editor, raised focus and saved typing")


def exercise_ime(ipc, identity, root, launch, child, parent, binaries):
    """The input method is a peer of the outer seat only."""
    import os
    from input_protocols import Peer, compile_client
    from ipc_client import stop_process
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    directory = root / "method"
    directory.mkdir()
    compile_client(directory)
    document = directory / "composition.txt"
    document.write_text("hello")
    clients = []
    try:
        ime = Peer(directory, dict(PATH=os.environ["PATH"], HOME=str(root), XDG_RUNTIME_DIR=str(root),
                                   WAYLAND_DISPLAY=parent), clients, "input", "ime")
        ime.send("method")
        editor = launch([binaries / "rediwm-editor", document], WAYLAND_DISPLAY=child)
        wait_for(lambda: len(window_ids(ui, identity)) == 1, "IME Editor did not map")
        editor_chip, = window_ids(ui, identity)
        ime.expect("activate\n")
        ipc.key_down_up(102)  # Home
        for _ in range(3):
            ipc.key_down_up(106)  # Right
        ime.expect("surround hello 3 3\n")
        ime.send("compose")
        ime.expect("surround hcomposedo 9 9\n")
        ime.send("commit-text 雪")
        ime.expect("surround hcomposed雪o 12 12\n")
        control(ipc, 31)
        wait_for(lambda: document.read_text() == "hcomposed雪o", "composed text not saved")
        deactivated = ime.text().splitlines().count("deactivate")
        ui.client_click(identity, editor_chip)
        wait_for(lambda: ime.text().splitlines().count("deactivate") > deactivated,
                 "minimizing Editor did not deactivate the input method")
        activated = ime.text().splitlines().count("activate")
        ui.client_click(identity, editor_chip)
        wait_for(lambda: ime.text().splitlines().count("activate") > activated,
                 "restoring Editor did not reactivate the input method")
        ime.send("commit-only")
        ime.expect("surround hcomposed雪finalo")
        control(ipc, 31)
        wait_for(lambda: document.read_text() == "hcomposed雪finalo", "IME edit after restore not saved")
        control(ipc, 17)
        assert editor.wait(timeout=5) == 0
        wait_for(lambda: not window_ids(ui, identity), "IME Editor did not close")
    finally:
        for process in clients:
            stop_process(process)
    print("Native IME passed: surrounding text, preedit, deletion, UTF-8 commit and refocus")
