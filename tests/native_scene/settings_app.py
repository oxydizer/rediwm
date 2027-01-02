"""The real rediwm-settings against Clint, on simulated displays and pointers."""
import errno
import fcntl
import json
import os
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time
import tomllib

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from desktop_zoom import build_client
from ipc_client import IPCClient
from ipc_automation import check_empty_desktop
from seat import Observer
from touch_mapping import TouchPeer

ROOT = Path(__file__).resolve().parents[2]
SEGMENT = 8 << 20  # one scanout slot, as in kms_fixture.c
PITCH = 1280 * 4 + 64
KEYBOARD, MOUSE, TOUCHPAD, TOUCHSCREEN = range(4)
LEFT, MIDDLE = 0x110, 0x112
KEY_ESCAPE, KEY_DOWN, KEY_UP, KEY_ENTER, KEY_BACKSPACE = 1, 108, 103, 28, 14
KEY_A, KEY_1, KEY_2, KEY_SUPER, KEY_ALT, KEY_TAB = 30, 2, 3, 125, 56, 15
LIMIT = "charge_control_end_threshold"
INHERITED_PROXY = "http://inherited.test:1"
# Files that make the display fixture refuse: an errno, and how many times.
REFUSE_COLOR, REFUSE_REQUEST, REFUSE_FLIP = "refuse color", "refuse request", "refuse flip"
REFUSE_VRR, REFUSE_VRR_TEST = "refuse variable refresh", "refuse variable refresh test"
REFUSE_ATOMIC, REFUSE_ASYNC = "refuse atomic", "refuse async"
# And one that keeps the config worker busy: "staged" or "saved".
HOLD_SAVE = "hold save"
REFUSALS = {"REDIWM_TEST_REFUSE_COLOR": REFUSE_COLOR, "REDIWM_TEST_REFUSE_REQUEST": REFUSE_REQUEST,
            "REDIWM_TEST_REFUSE_FLIP": REFUSE_FLIP, "REDIWM_TEST_REFUSE_VRR": REFUSE_VRR, "REDIWM_TEST_HOLD_SAVE": HOLD_SAVE,
            "REDIWM_TEST_REFUSE_VRR_TEST": REFUSE_VRR_TEST, "REDIWM_TEST_REFUSE_ATOMIC": REFUSE_ATOMIC,
            "REDIWM_TEST_REFUSE_ASYNC": REFUSE_ASYNC}
KEY_F = 33

TITLEBAR = 32  # app_kit's, above the content that the widget tree describes
# Continues the harness's [input] section.
CONFIG = """pointer_speed = 0.25
key_repeat_rate = 30
[animations]
reduced_motion = "on"
[power]
charge_limit = 90
"""
# A frame would take a pixel from each side of the window's tile.
FRAMELESS = """
[[window_rules]]
app_id = "rediwm-settings"
decorations = "client"
"""


WINDOW_WAITS = os.environ.get("REDIWM_TEST_WINDOW_WAITS") == "1"
MOTION_IPC = os.environ.get("REDIWM_TEST_MOTION_IPC") == "1"
SCREENSHOT_IPC = os.environ.get("REDIWM_TEST_SCREENSHOT_IPC") == "1"


def pending(ipc, request_id, predicate):
    request = {"version": 1, "id": request_id, "command": "wait_for",
               "params": {"condition": predicate, "timeout_ms": 30000}}
    ipc.sock.sendall((json.dumps(request) + "\n").encode())
    # A correlated version reply proves registration without a sleep.
    reply = ipc.send_raw('{"version":1,"id":"barrier","command":"version"}')
    assert reply == {"id": "barrier", "Ok": {"Version": "0.1.0"}}, reply


def completed(ipc, request_id, condition):
    reply = json.loads(ipc.reader.readline())
    assert reply["id"] == request_id and reply["Ok"]["WaitFor"]["condition"] == condition, reply


# In place of rediwm-gsettings, which would need GTK's schemas. Storing takes
# its time, so whoever reads before it is done gets the old setting.
HELPER = """#!%s
import os, sys, time
store = %r
if os.path.exists(store + ".broken"):
    sys.exit(1)
if sys.argv[1] == "read-proxy":
    print(open(store).read() if os.path.exists(store) else "{}")
elif sys.argv[1] == "write-proxy":
    text = sys.stdin.read()
    time.sleep(.5)
    with open(store + ".new", "w") as file:
        file.write(text)
    os.rename(store + ".new", store)
"""


def stage(root, binary):
    """The programs beside a helper of ours. They find each other by the
    folder they really are in, so a link to these two would not do."""
    folder = root / "prefix/bin"
    folder.mkdir(parents=True)
    for other in binary.parent.parent.iterdir():
        if other.name != "bin":
            (folder.parent / other.name).symlink_to(other)
    for program in binary.parent.iterdir():
        if program.name in (binary.name, "rediwm-settings"):
            shutil.copy2(program, folder)
        elif program.name != "rediwm-gsettings":
            (folder / program.name).symlink_to(program)
    helper = folder / "rediwm-gsettings"
    helper.write_text(HELPER % (sys.executable, str(root / "proxy.json")))
    helper.chmod(0o755)
    return folder / binary.name


def prepare(directory, env):
    # Settings' own socket has a longer name. In a deep build directory it
    # would not fit into a socket address (108 bytes).
    runtime = directory.parent / "r"
    runtime.mkdir(mode=0o700, exist_ok=True)
    env["XDG_RUNTIME_DIR"] = str(runtime)
    env["HTTP_PROXY"] = INHERITED_PROXY
    config = Path(env["REDIWM_CONFIG"])
    text = config.read_text()
    assert text.startswith("[compositor]\n") and "\n[input]\n" in text, text
    # One window fills the display above the taskbar.
    text = text.replace("[compositor]\n", '[compositor]\ndesktop_mode = "tiling"\nwindow_gap = 0\n')
    if WINDOW_WAITS:
        from PIL import Image
        wallpaper = directory / "ipc-wallpaper.png"
        Image.new("RGB", (16, 16), (42, 83, 129)).save(wallpaper)
        text = text.replace("[compositor]\n", f'[compositor]\nwallpaper = "{wallpaper}"\n')
    config.write_text(text + CONFIG + ("\n[ipc]\nautomation = true\n" if WINDOW_WAITS or MOTION_IPC or SCREENSHOT_IPC else "") + FRAMELESS)


def laptop(root, driver, env):
    """A battery whose firmware can stop charging early."""
    hook = driver.with_name("battery_hook.so")
    subprocess.run(["cc", "-shared", "-fPIC", "-Wall", "-Wextra", "-Werror",
                    Path(__file__).resolve().parent.parent / "battery_hook.c", "-ldl", "-o", hook], check=True)
    battery = root / "power_supply/BAT0"
    battery.mkdir(parents=True)
    (battery / "type").write_text("Battery\n")
    (battery / "uevent").write_text("POWER_SUPPLY_NAME=BAT0\nPOWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_PRESENT=1\n"
                                    "POWER_SUPPLY_STATUS=Not charging\nPOWER_SUPPLY_CAPACITY=64\n")
    (battery / LIMIT).write_text("100\n")
    env.update(LD_PRELOAD=f"{driver} {hook}", REDIWM_TEST_BATTERY_DIR=str(battery.parent))


def wait(predicate, description, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.02)
    raise AssertionError(f"timed out: {description}")


class Displays(threading.Thread):
    """Finishes each page flip and records what the hardware was asked."""

    def __init__(self, control):
        super().__init__(daemon=True)
        self.control = control
        self.events = []
        self.sequence = 0
        # Cleared: the display takes a frame but does not show it yet.
        self.showing = threading.Event()
        self.showing.set()
        self.now = time.monotonic_ns

    def run(self):
        self.control.settimeout(None)
        while True:
            try:
                message = self.control.recv(128).decode()
            except OSError:
                return
            if not message:
                return
            action, value = message.split()
            # Record the received request before the flip reply can wake
            # a WaitForFrame observer. Presentation is checked separately.
            self.events.append((action, int(value)))
            if action in ("queued", "async"):
                self.showing.wait()
                self.sequence += 1
                seconds, ns = divmod(self.now(), 1_000_000_000)
                try:
                    self.control.sendall(struct.pack("=IIII", self.sequence, seconds, ns // 1000, int(value) // 10))
                except OSError:
                    return

    def count(self, *actions):
        return sum(action in actions for action, _ in self.events)


class Settings:
    """The Settings window: its widget tree, and real pointer and key events."""

    def __init__(self, path, source, launch, command, env):
        self.compositor = path
        self.path = path.with_name("settings." + path.name)
        self.source = source
        self.motion_client = None
        self.key_client = None
        # What Clint tells it, to see when a keymap really arrives.
        self.log = path.with_name("settings.log")
        with self.log.open("w") as log:
            self.process = launch(command, env=dict(env, WAYLAND_DEBUG="client"), stderr=log)
        self.fills(1280)
        # Drawn is not mapped yet: until then a click goes to the desktop.
        wait(self.takes_input, "the window takes input", 30)

    def fills(self, width):
        """Settled at the size of the display, so its boxes are where they will stay."""
        wait(lambda: (self.settled() or {}).get("width") == width, f"Settings {width} wide", 30)

    def floats(self):
        """Settled at its own size, which is narrower than the display."""
        wait(lambda: 0 < (self.settled() or {}).get("width", 0) < 1280, "Settings floats", 30)

    def on_screen(self, x, y):
        """A place in the window's content, where Clint shows it now."""
        def window():
            with IPCClient(self.compositor) as ipc:
                shown = next(w for w in ipc.get_windows() if w["pid"] == self.process.pid)
            return shown if shown["width"] == self.tree().get("width") else None
        shown = wait(window, "Clint and Settings agree on the size")
        return shown["x"] + x, shown["y"] + TITLEBAR + y

    def takes_input(self):
        self.click("settings_search")
        time.sleep(.1)
        return self.widget("settings_search")["is_focused"]

    def keymaps(self):
        return sum("wl_keyboard" in line and ".keymap(" in line for line in self.log.read_text(errors="replace").splitlines())

    def tree(self):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(5)
                sock.connect(str(self.path))
                sock.sendall(b"inspect\n")
                data = b"".join(iter(lambda: sock.recv(1 << 20), b""))
        except OSError:
            data = b""
        assert self.process.poll() is None, "Settings ended"
        return json.loads(data) if data else {"settled": False, "widgets": [], "page": None}

    def settled(self):
        tree = self.tree()
        return tree if tree["settled"] else None

    def inject(self, kind, first=0, second=0):
        self.source.sendall(struct.pack("=iii", ord(kind), first, second))

    def find(self, name, role=None):
        for widget in self.tree()["widgets"]:
            if widget["name"] == name and (role is None or widget["role"] == role):
                return widget
        return None

    def widget(self, name, role=None):
        return wait(lambda: self.find(name, role), f"widget {name}")

    def reveal(self, name, role=None):
        """Scrolls the page until the whole widget shows."""
        for _ in range(60):
            wait(self.settled, "Settings settled")
            widget = self.widget(name, role)
            if widget["visible"] and not widget["clipped"]:
                return widget
            view = self.widget("nav" if role == "row" else "settings_content", "scroll_container")["box"]
            self.inject("p", *self.on_screen(view["x"] + 6, view["y"] + view["height"] // 2))
            below = widget["box"]["y"] + widget["box"]["height"] - view["y"] - view["height"]
            # Below the view, or under its upper edge, which can cover a little more.
            above = min(0, widget["box"]["y"] - view["y"])
            pixels = min(200, below + 12) if below > 0 else max(-200, above - 24)
            self.inject("w", pixels, pixels * 8)
            wait(lambda: self.widget(name, role)["box"] != widget["box"], f"the page scrolled towards {name}")
        raise AssertionError(f"could not scroll to {name}")

    def point(self, name, role=None, fraction=.5):
        box = self.reveal(name, role)["box"]
        return self.on_screen(round(box["x"] + box["width"] * fraction), round(box["y"] + box["height"] / 2))

    def click(self, name, role=None, fraction=.5):
        x, y = self.point(name, role, fraction)
        if self.motion_client is not None and name == "scale":
            # Start well outside the scale widget. Only the IPC absolute
            # and relative actions can bring the pointer to its target.
            assert self.motion_client.move_cursor(4, 4, "NATIVE-1") == "Handled"
            assert self.motion_client.move_cursor_relative(x - 4, y - 4) == "Handled"
            self.motion_client = None
        else:
            self.inject("p", x, y)
        self.inject("b", LEFT, 1)
        self.inject("b", LEFT, 0)

    def key(self, code):
        # Confirming a mode can asynchronously replace focus/layout before
        # the separate release arrives. Leave that fixture event atomic.
        if self.key_client is not None and code != KEY_ENTER:
            self.key_client.key_down_up(code)
            return
        self.inject("k", code, 1)
        self.inject("k", code, 0)

    def choose(self, name, option):
        """Picks an option of a select by its label, with the keyboard."""
        widget = self.widget(name)
        target = next(i for i, label in enumerate(widget["options"]) if label.startswith(option))
        steps = target - (widget["selected_index"] or 0)
        self.click(name)
        wait(lambda: self.widget(name)["open"], f"{name} opened")
        for _ in range(abs(steps)):
            self.key(KEY_DOWN if steps > 0 else KEY_UP)
        self.key(KEY_ENTER)

    def chosen(self, name):
        widget = self.widget(name)
        return widget["options"][widget["selected_index"] or 0]

    def page(self, name):
        self.click(name, "row")
        wait(lambda: self.tree()["page"] == name and self.settled(), f"page {name}")

    def drag(self, name, dx, dy, role=None):
        x, y = self.point(name, role)
        self.inject("p", x, y)
        self.inject("b", LEFT, 1)
        for step in range(1, 9):
            self.inject("p", x + dx * step // 8, y + dy * step // 8)
        self.inject("b", LEFT, 0)


class Clint:
    """A second client on Clint's socket, to see what Settings brought about."""

    def __init__(self, path, config):
        self.path = path
        self.config = config
        self.ipc = IPCClient(path).connect()
        # Subscribed like Settings, on its own connection.
        self.events = IPCClient(path).connect()
        reply = self.events.request(raw_cmd={"version": 1, "id": 1, "command": "event_stream",
                                             "params": {"events": ["settings_changed"]}})
        assert reply == "Handled", reply

    def state(self):
        return self.ipc.request(raw_cmd={"version": 1, "id": 2, "command": "get_settings_state"})

    def ask(self, action, ipc=None):
        reply = (ipc or self.ipc).send_raw(json.dumps({"version": 1, "id": 7, "command": "settings_action",
                                                       "params": {"action": action}}))
        # A request that cannot be read has no id to repeat.
        assert reply.get("id", 7) == 7 and ("Ok" in reply) != ("Err" in reply), (action, reply)
        return reply.get("Err")

    def output(self, name):
        return next(output for output in self.state()["outputs"] if output["name"] == name)

    def pointer(self, name):
        return next(pointer for pointer in self.state()["pointers"] if pointer["name"] == name)

    def saved(self):
        return tomllib.loads(self.config.read_text())

    def saved_output(self, name):
        return next((output for output in self.saved().get("outputs", []) if output["name"] == name), {})

    def edit(self, old, new):
        """Another program saves the file: complete, by replacing it."""
        text = self.config.read_text()
        assert text.count(old) == 1, (old, text)
        self.write(text.replace(old, new))

    def write(self, text):
        temporary = self.config.with_name("edit.tmp")
        temporary.write_text(text)
        temporary.replace(self.config)

    def ready(self):
        """No display change is under way. A saved file does not mean that: the
        compositor hears of it later, and refuses another change until then."""
        places = [{"name": output["name"], "x": output["x"], "y": output["y"]} for output in self.state()["outputs"] if output["enabled"]]
        wait(lambda: self.ask({"arrange": places}) is None, "the last display change is over")

    def next_change(self, locked=False):
        while True:
            event = json.loads(self.events.reader.readline())["SettingsChanged"]
            if event["locked"] == locked:
                return event


def check_state(clint):
    state = clint.state()
    assert [output["name"] for output in state["outputs"]] == ["NATIVE-1", "NATIVE-2"], state["outputs"]
    first, second = state["outputs"]
    assert state["primary_output"] == state["default_output"] == "NATIVE-1"
    assert (first["width"], first["height"], first["refresh_mhz"], first["scale"]) == (1280, 800, 60000, 1), first
    assert [(mode["width"], mode["height"], mode["refresh_mhz"]) for mode in first["modes"]] == [
        (1280, 800, 60000), (1280, 800, 75000), (1024, 768, 60000), (800, 600, 60000)], first["modes"]
    assert (second["x"], second["y"], second["logical_width"]) == (1280, 0, 1024), second
    pointers = {pointer["name"]: pointer for pointer in state["pointers"]}
    assert set(pointers) == {"Fixture mouse", "Fixture touchpad"}, pointers
    assert pointers["Fixture mouse"]["values"]["pointer_speed"] == .25
    assert pointers["Fixture mouse"]["values"]["tap_to_click"] is None, "a mouse cannot tap"
    assert pointers["Fixture touchpad"]["values"]["tap_to_click"] is not None
    assert len({pointer["persistent_id"] for pointer in pointers.values()}) == 2
    assert [screen["name"] for screen in state["touchscreens"]] == ["Fixture touchscreen"]
    assert state["workspaces"]["active"] and state["temporary_mode"] is None


def check_native_rendering_status(clint, ui):
    """Clint's launcher owns renderer selection; the actual renderer is read-only."""
    state = clint.state()
    assert state["renderer_launcher_controlled"] is True, state
    assert state.get("diagnostics") is None, "ordinary state must not request diagnostics"
    before = clint.config.read_bytes()
    if ui.find("renderer_gles2", "radio") is None:
        ui.click("display_advanced")
    wait(lambda: (ui.find("renderer_gles2", "radio") or {}).get("is_disabled") and ui.settled(), "launcher-controlled rendering controls")
    choices = {name: ui.widget("renderer_" + name, "radio") for name in ("auto", "vulkan", "gles2")}
    assert all(row["is_disabled"] for row in choices.values()), choices
    assert choices["gles2"]["selected"] and not choices["vulkan"]["selected"] and not choices["auto"]["selected"], choices
    labels = [widget.get("label") for widget in ui.tree()["widgets"]]
    assert "The native session launcher selects the renderer." in labels, labels
    assert "Vulkan has not been tested in this session." in labels, labels
    assert "Not available on this system" not in labels, labels
    ui.click("renderer_vulkan", "radio")
    wait(ui.settled, "read-only rendering controls remain settled")
    assert ui.widget("renderer_gles2", "radio")["selected"]
    assert clint.config.read_bytes() == before, "native renderer click wrote a Classic setting"
    ui.click("display_advanced")
    wait(lambda: ui.find("renderer_gles2", "radio") is None and ui.settled(), "rendering disclosure closed")
    print("PASS: native renderer status is current and read-only")


def check_displays(clint, ui, displays):
    """Mode, scale and position, chosen in Settings: hardware first, then the file."""
    check_native_rendering_status(clint, ui)
    enabled = displays.count("enabled")
    ui.choose("scale", "125%")
    wait(lambda: clint.saved_output("NATIVE-1").get("scale") == 1.25, "scale saved")
    output = clint.output("NATIVE-1")
    assert (output["scale"], output["logical_width"], output["logical_height"]) == (1.25, 1024, 640), output
    assert displays.count("enabled") == enabled, "a scale change blanked the display"
    wait(lambda: ui.settled() and ui.chosen("scale") == "125%", "Settings shows the scale")
    # The window followed the smaller display, and its widgets still answer.
    ui.fills(1024)
    ui.choose("scale", "100%")
    wait(lambda: clint.saved_output("NATIVE-1").get("scale") == 1, "scale back")
    wait(lambda: clint.output("NATIVE-1")["logical_width"] == 1280, "scale back in effect")
    ui.fills(1280)

    ui.choose("refresh_rate", "75")
    wait(lambda: clint.saved_output("NATIVE-1").get("refresh_mhz") == 75000, "refresh rate saved")
    assert clint.output("NATIVE-1")["refresh_mhz"] == 75000
    assert displays.count("enabled") > enabled, "a mode change needs the hardware"

    before = clint.config.read_bytes()
    refused = displays.count("refused")
    ui.choose("resolution", "800")
    wait(lambda: displays.count("refused") > refused, "the driver was asked")
    wait(lambda: (clint.output("NATIVE-1")["width"], clint.output("NATIVE-1")["refresh_mhz"]) == (1280, 75000), "the display that worked is back")
    assert clint.output("NATIVE-2")["placed"]
    assert clint.config.read_bytes() == before, "a refused mode was saved"
    wait(lambda: ui.settled() and ui.chosen("resolution").startswith("1280"), "Settings shows the mode in use")

    # Drag the second display under the first.
    first, second = ui.widget("NATIVE-1", "arrangement_item"), ui.widget("NATIVE-2", "arrangement_item")
    ui.drag("NATIVE-2", first["box"]["x"] - second["box"]["x"], first["box"]["height"] + 4, "arrangement_item")
    wait(lambda: clint.saved_output("NATIVE-2").get("y") == 800, "arrangement saved")
    assert (clint.output("NATIVE-2")["x"], clint.output("NATIVE-2")["y"]) == (0, 800), clint.output("NATIVE-2")


def check_display_switch(clint, ui, monitor):
    """Off and on in Settings, which stays on the page of that display."""
    enabled = lambda: (clint.output("NATIVE-1")["enabled"], clint.output("NATIVE-2")["enabled"])
    toggle = lambda: ui.widget("display_enabled", "toggle")
    ui.choose("monitor", "NATIVE-2")
    wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-2", "second display")
    ui.click("display_enabled")
    wait(lambda: enabled() == (True, False) and clint.saved_output("NATIVE-2").get("enabled") is False, "off and saved")
    wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-2", "still its page")
    # The other one is the last that is on.
    ui.choose("monitor", "NATIVE-1")
    wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-1" and toggle()["is_disabled"], "the last one stays on")
    ui.choose("monitor", "NATIVE-2")
    wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-2", "second display again")
    ui.click("display_enabled")
    wait(lambda: enabled() == (True, True) and clint.saved_output("NATIVE-2").get("enabled") is not False, "on again")
    # Unplugged just before the click: it must not reach the one that is left.
    point = ui.point("display_enabled")
    monitor.sendall(b"1")
    ui.inject("p", *point)
    ui.inject("b", LEFT, 1)
    ui.inject("b", LEFT, 0)
    wait(lambda: len(clint.state()["outputs"]) == 1 and ui.settled(), "unplugged")
    time.sleep(.3)
    assert clint.output("NATIVE-1")["enabled"] and clint.saved_output("NATIVE-1").get("enabled") is not False
    monitor.sendall(b"2")
    wait(lambda: len(clint.state()["outputs"]) == 2, "plugged in again")
    # The click may have been in time for the one it was meant for.
    if not clint.output("NATIVE-2")["enabled"]:
        assert clint.ask({"output": {"output": "NATIVE-2", "enabled": True}}) is None
    wait(ui.settled, "both displays")
    ui.choose("monitor", "NATIVE-1")
    wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-1", "first display")


def check_output_requests(clint, displays):
    # A change is on disk before it is over, and until then there is no other.
    clint.ready()
    clint.hold.write_text("saved")
    for x in (8, 0):
        with IPCClient(clint.path) as other:
            other.sock.sendall((json.dumps({"version": 1, "id": 7, "command": "settings_action", "params": {
                "action": {"arrange": [{"name": "NATIVE-2", "x": x, "y": 800}]}}}) + "\n").encode())
            wait(lambda: clint.saved_output("NATIVE-2").get("x") == x, "saved")
            if x:
                assert clint.ask({"output": {"output": "NATIVE-1", "scale": 1.5}}) == "ConfigTransactionBusy"
                threading.Timer(.2, clint.hold.unlink).start()
            assert "Ok" in json.loads(other.reader.readline())
    clint.ready()
    before = clint.config.read_bytes()
    big = 2**31 - 1
    for patch, error in (
        ({"output": "NATIVE-9", "scale": 1}, "UnknownOutput"),
        ({"output": "NATIVE-1", "width": 1000, "height": 700}, "RejectedMode"),
        ({"output": "NATIVE-1", "width": 800, "height": 600}, "RejectedMode"),
        ({"output": "NATIVE-1", "refresh_mhz": big}, "RejectedMode"),
        ({"output": "NATIVE-1", "scale": 0}, None), ({"output": "NATIVE-1", "scale": -1}, None),
        ({"output": "NATIVE-1", "x": big, "y": big}, None), ({"output": "NATIVE-1"}, None)):
        reply = clint.ask({"output": patch})
        assert reply == error if error else reply, (patch, reply)
        assert clint.config.read_bytes() == before, patch
    # A name that is wrong from the start stops all of it, not only its part.
    place = clint.output("NATIVE-1")["x"], clint.output("NATIVE-1")["y"]
    assert clint.ask({"arrange": [{"name": "NATIVE-1", "x": 64, "y": 32}, {"name": "NATIVE-9", "x": 0, "y": 0}]}) == "UnknownOutput"
    assert (clint.output("NATIVE-1")["x"], clint.output("NATIVE-1")["y"]) == place, "part of a wrong arrangement was applied"
    for placements in ([], [{"name": "NATIVE-9", "x": 0, "y": 0}], [{"name": "NATIVE-1", "x": 0, "y": 0}] * 33):
        assert clint.ask({"arrange": placements}), placements
    assert clint.config.read_bytes() == before
    # Off and on again: the other display keeps the session.
    assert clint.ask({"output": {"output": "NATIVE-2", "enabled": False}}) is None
    assert not clint.output("NATIVE-2")["enabled"] and clint.output("NATIVE-1")["placed"]
    assert clint.output("NATIVE-2")["modes"], "a display that is off still lists its modes"
    assert clint.ask({"output": {"output": "NATIVE-1", "enabled": False}}) == "LastOutput"
    assert clint.ask({"output": {"output": "NATIVE-2", "enabled": True}}) is None
    assert clint.output("NATIVE-2")["y"] == 800
    # Two at once: the second waits for its answer, and nothing is lost.
    with IPCClient(clint.path) as one, IPCClient(clint.path) as two:
        for ipc, name, x in ((one, "NATIVE-1", 0), (two, "NATIVE-2", 40)):
            ipc.sock.sendall((json.dumps({"version": 1, "id": 7, "command": "settings_action", "params": {
                "action": {"arrange": [{"name": name, "x": x, "y": 800 if name == "NATIVE-2" else 0}]}}}) + "\n").encode())
        replies = [json.loads(ipc.reader.readline()) for ipc in (one, two)]
        assert "Ok" in replies[0], replies
        if "Err" in replies[1]:
            assert replies[1]["Err"] == "ConfigTransactionBusy", replies
        else:
            assert clint.output("NATIVE-2")["x"] == 40


def check_save_failure(clint, displays):
    """A change that cannot be saved does not stay on the display either."""
    directory = clint.config.parent
    mode = directory.stat().st_mode & 0o777
    before = clint.config.read_bytes()
    directory.chmod(0o500)
    try:
        assert clint.ask({"output": {"output": "NATIVE-1", "scale": 1.5}}) == "OutputSaveFailed"
    finally:
        directory.chmod(mode)
    assert clint.config.read_bytes() == before
    assert clint.output("NATIVE-1")["scale"] == 1


def check_display_tool(clint, displays, launch, env, locker, monitor, directory):
    """tests/display_tool_client.c sees and changes the displays like wlr-randr."""
    directory.mkdir()
    protocol = ROOT / "protocol/wlr-output-management-unstable-v1.xml"
    for mode, name in (("client-header", "wlr-output-management-client-protocol.h"), ("private-code", "wlr-output-management.c")):
        subprocess.run(["wayland-scanner", mode, protocol, directory / name], check=True)
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{directory}", ROOT / "tests/display_tool_client.c",
                    directory / "wlr-output-management.c", "-lwayland-client", "-lm", "-o", directory / "tool"], check=True)

    def another():
        peer = Observer(launch([directory / "tool"], env=env))
        peer.expect("sync")
        return peer

    def send(peer, line):
        peer.process.stdin.write(line + "\n")
        peer.process.stdin.flush()

    tool = another()
    shown = {}

    def learn(start):
        for line in tool.events[start:]:
            what, *rest = line.split(" ")
            if len(rest) > 1:
                shown[what, rest[0]] = " ".join(rest[1:])

    def ask(line):
        start = len(tool.events)
        send(tool, line)
        tool.expect("sync")
        learn(start)
        return next((event for event in tool.events[start:] if event in ("succeeded", "failed", "cancelled")), None)

    def until(what, name, value):
        wait(lambda: ask("sync") or shown.get((what, name)) == value, f"{what} {name} {value}, not {shown}", timeout=5)

    learn(0)
    names = ("NATIVE-1", "NATIVE-2")
    keys = ("enabled", "width", "height", "refresh_mhz", "x", "y", "scale")
    live = lambda: [[clint.output(name)[key] for key in keys] for name in names]
    before = {name: clint.output(name) for name in names}
    original = clint.config.read_bytes()

    def agrees():
        for name in names:
            output = clint.output(name)
            assert shown["enabled", name] == str(int(output["enabled"])), (name, shown)
            if not output["enabled"]:
                continue
            assert shown["mode", name] == f"{output['width']} {output['height']} {output['refresh_mhz']}", (name, shown)
            assert shown["position", name] == f"{output['x']} {output['y']}", (name, shown)
            assert float(shown["scale", name]) == round(output["scale"] * 256) / 256, (name, shown)

    def untouched(state, saved):
        assert live() == state and clint.config.read_bytes() == saved, (live(), state)
        assert not list(clint.config.parent.glob("*.display-save.tmp"))

    agrees()
    assert shown["model", "NATIVE-1"] == "Fixture 27" and shown["serial_number", "NATIVE-1"] == "SN42", shown
    assert shown["make", "NATIVE-1"] in ("Dell Inc.", "DEL"), shown  # with hwdata, and without
    assert shown["description", "NATIVE-1"].endswith("Fixture 27 SN42 (NATIVE-1)"), shown
    assert ("make", "NATIVE-2") not in shown and shown["description", "NATIVE-2"] == "Unknown Unknown (NATIVE-2)", shown

    # Tests, refusals, and what is in effect already change nothing.
    state, hardware = live(), lambda: [displays.count(action) for action in ("enabled", "refused", "variable", "fixed")]
    asked = hardware()
    for line, answer in (
        ("test NATIVE-1 on scale 1.5 ; NATIVE-2 off", "succeeded"),
        ("test NATIVE-1 on mode 640 400 60000 ; NATIVE-2 on", "failed"),  # not one of its modes
        ("test NATIVE-1 on scale 9 ; NATIVE-2 on", "failed"),
        ("test NATIVE-1 on pos 2000000 0 ; NATIVE-2 on", "failed"),
        ("test NATIVE-1 on ; NATIVE-2 on vrr 1", "failed"),  # it cannot
        ("test NATIVE-1 off ; NATIVE-2 off", "failed"),
        ("apply NATIVE-1 off ; NATIVE-2 off", "failed"),
        ("stale NATIVE-1 on scale 1.5 ; NATIVE-2 on", "cancelled"),
        ("foreign NATIVE-1 on scale 1.5 ; NATIVE-2 on", "failed"),
        ("apply NATIVE-1 on ; NATIVE-2 on", "succeeded")):
        assert ask(line) == answer, line
        untouched(state, original)
    assert hardware() == asked, "a test asked the driver"
    for line, code in (("apply NATIVE-1 on scale 1.5", 2),  # one is missing
                       ("apply NATIVE-1 on ; NATIVE-2 on ; NATIVE-1 off", 1),
                       ("apply NATIVE-1 on scale 1.5 scale 1.5 ; NATIVE-2 on", 1),
                       ("apply NATIVE-1 on modeof NATIVE-2 ; NATIVE-2 on", 2),
                       ("apply NATIVE-1 on turn 9 ; NATIVE-2 on", 4),
                       ("apply NATIVE-1 on scale 0 ; NATIVE-2 on", 5)):
        peer = another()
        send(peer, line)
        assert peer.expect("error") == f"error {code}", line
        assert peer.process.wait(timeout=5) == 0
        untouched(state, original)

    # Applied, saved, and told to everyone, Settings' socket included.
    assert ask("apply NATIVE-1 on scale 1.25 pos 0 0 ; NATIVE-2 on mode 640 480 60000 pos 1024 0") == "succeeded"
    assert shown["mode", "NATIVE-2"] == "640 480 60000" and shown["position", "NATIVE-2"] == "1024 0", "the news comes before the answer"
    agrees()
    monitors = {output["name"]: output for output in clint.saved()["outputs"]}
    assert monitors["NATIVE-1"]["scale"] == 1.25 and (monitors["NATIVE-2"]["width"], monitors["NATIVE-2"]["x"]) == (640, 1024), monitors
    # A change from Settings reaches the tool as well.
    assert clint.ask({"output": {"output": "NATIVE-1", "scale": 1}}) is None
    until("scale", "NATIVE-1", "1.000")
    # A variable rate, and nothing else with it.
    assert shown["vrr", "NATIVE-1"] == "0"
    answer = ask("apply NATIVE-1 on vrr 1 ; NATIVE-2 on")
    assert answer == "succeeded", (answer, tool.events[-12:])
    assert clint.saved_output("NATIVE-1")["adaptive_sync"] == "always"
    until("vrr", "NATIVE-1", "1")
    assert ask("apply NATIVE-1 on vrr 1 ; NATIVE-2 on vrr 0") == "succeeded"
    assert ask("apply NATIVE-1 on vrr 0 ; NATIVE-2 on") == "succeeded"
    assert clint.saved_output("NATIVE-1")["adaptive_sync"] == "off"
    until("vrr", "NATIVE-1", "0")

    # The driver refuses the mode of one: none of it stays.
    state, saved = live(), clint.config.read_bytes()
    refused = displays.count("refused")
    assert ask("apply NATIVE-1 on mode 800 600 60000 ; NATIVE-2 on scale 1.5") == "failed"
    assert displays.count("refused") > refused
    untouched(state, saved)
    agrees()

    # Success means that every display shows it, and that it is saved.
    send(tool, "sync")
    tool.expect("sync")
    displays.showing.clear()
    start = len(tool.events)
    send(tool, "start NATIVE-1 on scale 1.5 ; NATIVE-2 on scale 1.5")
    tool.expect("started")
    send(tool, "await")
    wait(lambda: clint.output("NATIVE-2")["scale"] == 1.5, "in effect")
    assert clint.config.read_bytes() == saved, "saved before it was seen"
    peer = another()
    send(peer, "apply NATIVE-1 on scale 2 ; NATIVE-2 on")
    assert peer.expect("failed"), "one at a time"
    peer.expect("sync")
    displays.showing.set()
    tool.expect("succeeded")
    tool.expect("sync")
    learn(start)
    agrees()
    assert clint.saved_output("NATIVE-2")["scale"] == 1.5
    # Never seen: all of it goes back.
    state, saved = live(), clint.config.read_bytes()
    displays.showing.clear()
    send(tool, "start NATIVE-1 on scale 1 ; NATIVE-2 on scale 1")
    tool.expect("started")
    send(tool, "await")
    tool.expect("failed")
    displays.showing.set()
    tool.expect("sync")
    untouched(state, saved)
    # Nor does it stay if it cannot be saved.
    displays.showing.clear()
    send(tool, "start NATIVE-1 on scale 1 ; NATIVE-2 on scale 1")
    tool.expect("started")
    send(tool, "await")
    wait(lambda: clint.output("NATIVE-2")["scale"] == 1, "in effect")
    clint.write(saved.decode() + "# somebody else\n")
    displays.showing.set()
    tool.expect("failed")
    tool.expect("sync")
    assert live() == state and clint.config.read_text().endswith("# somebody else\n")

    # A tool that gives up, or is gone, changes nothing any more.
    saved = clint.config.read_bytes()
    ask("dropped NATIVE-1 on scale 1 ; NATIVE-2 on scale 1")
    time.sleep(.3)
    untouched(state, saved)
    send(peer, "sync")
    peer.expect("sync")
    displays.showing.clear()
    send(peer, "start NATIVE-1 on scale 1 ; NATIVE-2 on scale 1")
    peer.expect("started")
    wait(lambda: clint.output("NATIVE-2")["scale"] == 1, "in effect")
    peer.process.kill()
    displays.showing.set()
    wait(lambda: clint.saved_output("NATIVE-2").get("scale") == 1, "finished without it")
    assert ask("sync") is None
    agrees()

    # Not while somebody else sits there. As in Classic.
    state, saved = live(), clint.config.read_bytes()
    screen = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    for verb in ("test", "apply"):
        assert ask(f"{verb} NATIVE-1 on scale 1.5 ; NATIVE-2 on") == "failed"

    def unlock():
        assert screen.poll() is None
        screen.stdin.write("unlock\n")
        screen.stdin.flush()
        assert screen.wait(timeout=5) == 0
        clint.next_change()

    unlock()
    untouched(state, saved)
    # Accepted before, and the lock came first: nothing is changed.
    request = "start NATIVE-1 on scale 1.5 ; NATIVE-2 on scale 1.5"
    clint.hold.write_text("staged")
    send(tool, request)
    tool.expect("started")
    send(tool, "await")
    wait(lambda: list(clint.config.parent.glob("*.display-save.tmp")), "prepared")
    screen = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    clint.hold.unlink()
    tool.expect("failed")
    tool.expect("sync")
    unlock()
    untouched(state, saved)
    # In effect, and the lock came before anybody saw it: all of it goes back,
    # and the screen stays locked.
    displays.showing.clear()
    send(tool, request)
    tool.expect("started")
    send(tool, "await")
    wait(lambda: clint.output("NATIVE-2")["scale"] == 1.5, "in effect")
    screen = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    displays.showing.set()
    tool.expect("failed")
    tool.expect("sync")
    assert clint.config.read_bytes() == saved
    unlock()
    untouched(state, saved)
    # Seen and on disk: it is done, as in Classic, whoever hears of it when.
    displays.showing.clear()
    send(tool, request)
    tool.expect("started")
    send(tool, "await")
    wait(lambda: clint.output("NATIVE-2")["scale"] == 1.5, "in effect")
    clint.hold.write_text("saved")
    displays.showing.set()
    wait(lambda: clint.saved_output("NATIVE-2")["scale"] == 1.5, "on disk")
    screen = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    clint.hold.unlink()
    tool.expect("succeeded")
    tool.expect("sync")
    learn(0)
    unlock()
    agrees()
    assert [clint.output(name)["scale"] for name in names] == [1.5, 1.5]
    clint.ready()
    state, saved = live(), clint.config.read_bytes()

    # Another display has the name now. The tool did not look since.
    assert ask("sync") is None
    monitor.sendall(b"1")
    wait(lambda: len(clint.state()["outputs"]) == 1, "unplugged")
    monitor.sendall(b"2")
    wait(lambda: len(clint.state()["outputs"]) == 2, "back")
    time.sleep(.3)
    start = len(tool.events)
    assert ask("apply NATIVE-1 on ; NATIVE-2 on scale 1") == "cancelled"
    assert "finished NATIVE-2" in tool.events[start:] and "head NATIVE-2" in tool.events[start:], tool.events[start:]
    untouched(state, saved)

    # A swap, as with a lid and a dock.
    assert ask("apply NATIVE-1 on ; NATIVE-2 off") == "succeeded"
    assert ask("apply NATIVE-1 off ; NATIVE-2 off") == "failed"
    assert ask("apply NATIVE-1 off ; NATIVE-2 on mode 1024 768 60000") == "succeeded"
    assert not clint.output("NATIVE-1")["enabled"] and clint.output("NATIVE-2")["placed"]
    agrees()
    assert ask("apply NATIVE-1 on ; NATIVE-2 off") == "succeeded"  # windows follow
    # As it was.
    parts = [f"{name} on mode {old['width']} {old['height']} {old['refresh_mhz']} pos {old['x']} {old['y']} scale {old['scale']}"
             for name, old in before.items()]
    assert ask("apply " + " ; ".join(parts)) == "succeeded"
    agrees()
    assert live() == [[before[name][key] for key in keys] for name in names]
    clint.write(original.decode())
    wait(lambda: clint.saved() == tomllib.loads(original.decode()), "the file as it was")
    time.sleep(.5)
    assert live() == [[before[name][key] for key in keys] for name in names]
    tool.process.stdin.close()
    assert tool.process.wait(timeout=5) == 0

    # A sandboxed app has no such thing.
    private = Path(env["XDG_RUNTIME_DIR"]) / "tool-sandbox"
    broker = launch([locker, "security-context", str(private), "org.rediwm.test", "org.example.Displays"], env=env)
    assert broker.stdout.readline().strip() == "listening"
    inside = launch([directory / "tool"], env=dict(env, WAYLAND_DISPLAY=str(private)))
    assert inside.communicate(timeout=5)[0].split("\n")[0] == "no manager"
    broker.stdin.write("exit\n")
    broker.stdin.flush()
    broker.wait(timeout=5)


def check_pointers(clint, ui):
    ui.page("input")
    # Strict DWT is a global native policy, not a selected-device libinput
    # property. Exercise the real standalone Settings row and saved reload.
    assert clint.state()["strict_disable_while_typing"] is False
    # The global strict policy must sit immediately below normal DWT,
    # above the unrelated click-lock and tap-mapping controls.
    wait(ui.settled, "pointer rows settled")
    toggles = {w["name"]: w["box"]["y"] for w in ui.tree()["widgets"] if w["role"] == "toggle"}
    assert toggles["disable_while_typing"] < toggles["strict_disable_while_typing"] < toggles["click_lock"], toggles
    ui.choose("pointer_device", "Fixture touchpad")
    wait(lambda: ui.settled() and ui.chosen("pointer_device").startswith("Fixture touchpad"), "touchpad selected for independent DWT")
    normal_dwt = lambda: clint.pointer("Fixture touchpad")["values"]["disable_while_typing"]
    previous_normal = normal_dwt()
    assert isinstance(previous_normal, bool), previous_normal
    if previous_normal:
        ui.click("disable_while_typing")
        # It applies before it is saved; the comparison below needs both.
        wait(lambda: normal_dwt() is False and clint.saved().get("input_device"), "normal DWT disabled and saved")
    records = clint.saved().get("input_device", [])
    for enabled in (True, False):
        ui.click("strict_disable_while_typing")
        wait(lambda: clint.saved()["input"].get("strict_disable_while_typing", False) is enabled
             and clint.state()["strict_disable_while_typing"] is enabled,
             f"strict DWT saved and accepted: {enabled}")
        assert clint.saved().get("input_device", []) == records
        assert normal_dwt() is False, "strict policy changed normal DWT"
    if previous_normal:
        ui.click("disable_while_typing")
        wait(lambda: normal_dwt() is True, "normal DWT restored")
    assert clint.state()["strict_disable_while_typing"] is False
    mouse = clint.pointer("Fixture mouse")
    for name in ("Fixture touchpad", "Fixture mouse"):
        ui.choose("pointer_device", name)
        wait(lambda: ui.settled() and ui.chosen("pointer_device").startswith(name), name)
    ui.drag("pointer_speed", 60, 0)
    wait(lambda: clint.pointer("Fixture mouse")["values"]["pointer_speed"] > mouse["values"]["pointer_speed"], "speed on the device")
    speed = clint.pointer("Fixture mouse")["values"]["pointer_speed"]
    record = lambda: next((entry for entry in clint.saved().get("input_device", []) if entry["id"] == mouse["persistent_id"]), {})
    wait(lambda: abs(record().get("pointer_speed", 9) - speed) < .01, "speed saved for this mouse")
    assert clint.pointer("Fixture touchpad")["values"]["pointer_speed"] != speed, "the touchpad has its own"

    # This mouse has no left-handed mode, though it says so. Nothing is saved.
    before = clint.config.read_bytes()
    ui.click("left_handed")
    wait(ui.settled, "the refusal arrived")
    assert not clint.pointer("Fixture mouse")["values"]["left_handed"]
    assert clint.config.read_bytes() == before
    return record


def check_pointer_requests(clint, ui, record):
    mouse = clint.pointer("Fixture mouse")
    values = lambda: clint.pointer("Fixture mouse")["values"]
    speed, natural = mouse["values"]["pointer_speed"], mouse["values"]["natural_scroll"]
    # All or none: what was set before the refusal goes back.
    reply = clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": -.5, "natural_scroll": not natural, "left_handed": True}}})
    assert reply == "DeviceRefused", reply
    assert (values()["pointer_speed"], values()["natural_scroll"]) == (speed, natural), values()
    assert clint.ask({"pointer": {"id": mouse["id"], "values": {"tap_to_click": True}}}) == "DeviceUnsupported"
    assert clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": 9}}}), "outside the range"
    assert clint.ask({"pointer": {"id": 999, "values": {"pointer_speed": 0}}}) == "UnknownDevice"
    # The save after `pointer` failed: back to what the file says.
    assert clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": -.5}}}) is None
    assert values()["pointer_speed"] == -.5
    # Settings may just have saved. Once a later save is in effect, Clint has
    # read that one too, and a single request restores it.
    for rate in (31, 30):
        clint.edit(f"key_repeat_rate = {61 - rate}", f"key_repeat_rate = {rate}")
        wait(lambda: clint.state()["key_repeat_rate"] == rate, "a later save")
    # Those saves can have restored it already.
    assert clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": -.5}}}) is None
    assert values()["pointer_speed"] == -.5
    assert clint.ask({"pointer_restore": mouse["id"]}) is None
    assert abs(values()["pointer_speed"] - record()["pointer_speed"]) < .001
    # Never under a held button. Hold it where it clicks nothing: Settings must
    # not save while this test edits the file.
    view = ui.widget("settings_content", "scroll_container")["box"]
    ui.inject("p", *ui.on_screen(view["x"] + 6, view["y"] + 6))
    ui.inject("b", LEFT, 1)
    wait(lambda: clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": 0}}}) == "Busy", "a held button refuses")
    # Nor its undo. Settings asks for that once, so the release does it.
    ui.inject("b", LEFT, 0)
    wait(lambda: clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": -.5}}}) is None, "released")
    ui.inject("b", LEFT, 1)
    wait(lambda: clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": -.5}}}) == "Busy", "held again")
    assert clint.ask({"pointer_restore": mouse["id"]}) == "Busy"
    assert values()["pointer_speed"] == -.5, "restored under a held button"
    ui.inject("b", LEFT, 0)
    wait(lambda: abs(values()["pointer_speed"] - record()["pointer_speed"]) < .001, "restored after the release")
    assert clint.ask({"pointer_restore": mouse["id"]}) is None
    ui.inject("b", LEFT, 1)
    wait(lambda: clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": 0}}}) == "Busy", "held once more")
    # A saved change waits for the release instead.
    clint.edit("key_repeat_rate = 30", "key_repeat_rate = 30\npointer_speed_touchpad = 0.75")
    wait(lambda: clint.state()["key_repeat_rate"] == 30, "read")
    time.sleep(.3)
    assert clint.pointer("Fixture touchpad")["values"]["pointer_speed"] != .75
    ui.inject("b", LEFT, 0)
    wait(lambda: clint.pointer("Fixture touchpad")["values"]["pointer_speed"] == .75, "applied after the release")
    # Unplugged: its id is gone for good, also when it comes back.
    ui.inject("r", MOUSE)
    wait(lambda: all(pointer["name"] != "Fixture mouse" for pointer in clint.state()["pointers"]), "mouse gone")
    assert clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": 0}}}) == "UnknownDevice"
    ui.inject("a", MOUSE)
    again = wait(lambda: next((p for p in clint.state()["pointers"] if p["name"] == "Fixture mouse"), None), "mouse back")
    assert again["id"] != mouse["id"] and again["persistent_id"] == mouse["persistent_id"]
    assert abs(again["values"]["pointer_speed"] - record()["pointer_speed"]) < .001, "its saved speed came back with it"


def check_workspaces(clint, ui):
    ui.page("desktop")
    # Classic, Canvas, Tiling, Scrolling: saved by Settings, followed by Clint.
    ui.click("desktop_mode", fraction=1 / 8)
    wait(lambda: not clint.state()["workspaces"]["active"], "Classic from the page")
    assert clint.saved()["compositor"]["desktop_mode"] == "classic"
    ui.floats()
    ui.click("desktop_mode", fraction=5 / 8)
    wait(lambda: clint.state()["workspaces"]["active"], "Tiling from the page")
    assert clint.state()["temporary_mode"] is None
    ui.fills(1280)
    # The active workspace, floating for now: only Clint knows, nothing is saved.
    before = clint.config.read_bytes()
    ui.choose("workspace_layout", "Floating")
    wait(lambda: clint.state()["workspaces"]["items"][0]["layout"] == "floating", "layout from the page")
    ui.floats()
    ui.choose("workspace_layout", "Automatic")
    wait(lambda: clint.state()["workspaces"]["items"][0]["layout"] == "split", "back to split")
    ui.fills(1280)
    assert clint.ask({"workspace_layout": {"workspace": 2, "layout": "floating"}}) is None
    assert clint.state()["workspaces"]["items"][1]["layout"] == "floating"
    assert clint.state()["workspaces"]["items"][0]["layout"] == "split"
    assert clint.ask({"workspace_layout": {"workspace": 2, "layout": None}}) is None
    assert clint.state()["workspaces"]["items"][1]["layout"] == "split"
    assert clint.ask({"workspace_layout": {"workspace": 1, "layout": "scrolling"}}) is None
    assert clint.state()["workspaces"]["items"][0]["layout"] == "scrolling"
    assert clint.ask({"workspace_layout": {"workspace": 1, "layout": None}}) is None
    for workspace in (0, 33, 255):
        assert clint.ask({"workspace_layout": {"workspace": workspace, "layout": "floating"}}), workspace
    # For now, not for good; and an unrelated save does not end it.
    assert clint.ask({"desktop_mode": "classic"}) is None
    state = clint.state()
    assert state["temporary_mode"] == "classic" and not state["workspaces"]["active"]
    assert clint.config.read_bytes() == before
    clint.edit("key_repeat_rate = 30", "key_repeat_rate = 31")
    wait(lambda: clint.state()["key_repeat_rate"] == 31, "unrelated save")
    assert clint.state()["temporary_mode"] == "classic"
    # The file changing its mind does.
    clint.edit('desktop_mode = "tiling"', 'desktop_mode = "classic"')
    wait(lambda: clint.state()["temporary_mode"] is None, "saved mode is in effect")
    clint.edit('desktop_mode = "classic"', 'desktop_mode = "tiling"')
    wait(lambda: clint.state()["workspaces"]["active"], "split windows from the file")
    ui.fills(1280)
    for action in ({"desktop_mode": "canvas"}, {"toggle_panorama": {}},
                   {"zone_arrangement": {"workspace": 1, "choice": 0}}):
        assert clint.ask(action) == "Unsupported", action


def check_outside_changes(clint, ui, displays):
    """Whoever saves the file, the displays and the open Settings page follow."""
    ui.page("displays")
    if ui.chosen("monitor") != "NATIVE-1":
        ui.choose("monitor", "NATIVE-1")
        wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-1", "first display selected")
    clint.next_change()
    clint.write(clint.config.read_text().replace("scale = 1", "scale = 1.25", 1))
    wait(lambda: clint.output("NATIVE-1")["scale"] == 1.25, "scale from an editor")
    clint.next_change()
    wait(lambda: ui.settled() and ui.chosen("scale") == "125%", "Settings shows the editor's scale")
    ui.fills(1024)
    clint.write(clint.config.read_text().replace("scale = 1.25", "scale = 1", 1))
    wait(lambda: clint.output("NATIVE-1")["scale"] == 1, "scale back")
    ui.fills(1280)
    # A broken file changes nothing; the next good one does.
    good = clint.config.read_text()
    clint.write(good + "\n[[outputs]\nscale = = 3\n")
    clint.write(good.replace("key_repeat_rate = 31", "key_repeat_rate = 32"))
    wait(lambda: clint.state()["key_repeat_rate"] == 32, "good file after a broken one")
    # A mode the hardware refuses: keep a picture, and do not try again for
    # each later save.
    refused = displays.count("refused")
    mode = "width = 1280\nheight = 800\nrefresh_mhz = 75000"
    clint.edit(mode, "width = 800\nheight = 600\nrefresh_mhz = 60000")
    wait(lambda: displays.count("refused") > refused, "refused mode tried")
    wait(lambda: clint.output("NATIVE-1")["width"] == 1280 and clint.output("NATIVE-1")["refresh_mhz"] == 75000, "previous mode kept")
    refused = displays.count("refused")
    clint.edit("key_repeat_rate = 32", "key_repeat_rate = 33")
    wait(lambda: clint.state()["key_repeat_rate"] == 33, "later save applied")
    assert displays.count("refused") == refused, "the refused mode was tried again"
    clint.edit("width = 800\nheight = 600\nrefresh_mhz = 60000", "width = 1024\nheight = 768\nrefresh_mhz = 60000")
    wait(lambda: clint.output("NATIVE-1")["width"] == 1024, "a mode it does have")
    clint.edit("width = 1024\nheight = 768\nrefresh_mhz = 60000", mode)
    wait(lambda: clint.output("NATIVE-1")["refresh_mhz"] == 75000, "file as before")
    ui.fills(1280)


def taskbar_color(clint, displays, storage):
    """A pixel of the first display's empty taskbar end, as scanned out."""
    slot = next(value for action, value in reversed(displays.events) if action in ("queued", "async", "enabled") and value > 10) % 10
    offset = (slot - 1) * SEGMENT + 790 * PITCH + 1275 * 4
    return struct.unpack("<I", os.pread(storage.fileno(), 4, offset))[0] & 0xffffff


def check_live_look(clint, ui, displays, storage):
    """Theme, taskbar, keymap and cursor size, without starting anything again."""
    before = taskbar_color(clint, displays, storage)
    text = clint.config.read_text()
    clint.write(text + '\n[taskbar_theme]\ntaskbar_bg = "#123456"\ntaskbar_surface = "#123456"\n')
    wait(lambda: taskbar_color(clint, displays, storage) != before, "new taskbar color on the screen")
    clint.write(text)
    wait(lambda: taskbar_color(clint, displays, storage) == before, "old taskbar color back")

    # On a German keyboard the key right of T types Z, and the one left of X
    # types Y: these keys spell "displays" there and nothing elsewhere.
    ui.page("general")
    clint.edit("key_repeat_rate = 33", 'key_repeat_rate = 33\nxkb_layout = "de"\ncursor_size = 48')
    def found():
        ui.click("settings_search")
        for code in (32, 23, 31, 25, 38, 30, 44, 31):
            ui.key(code)
        for _ in range(20):
            if ui.tree()["page"] == "displays":
                return True
            time.sleep(.05)
        for _ in range(8):
            ui.key(KEY_BACKSPACE)
        return False
    wait(found, "Settings types with the new layout")
    for _ in range(8):
        ui.key(KEY_BACKSPACE)
    clint.edit('\nxkb_layout = "de"\ncursor_size = 48', "")


def check_private_screenshot(clint, root):
    first_path = root / "ipc-first.png"
    second_path = root / "ipc-second.png"
    first = clint.ipc.screenshot(str(first_path), output="NATIVE-1")
    second = clint.ipc.screenshot(str(second_path), output="NATIVE-1")
    for reply, path in ((first, first_path), (second, second_path)):
        data = path.read_bytes()
        assert data[:8] == b"\x89PNG\r\n\x1a\n", path
        assert struct.unpack(">II", data[16:24]) == (1280, 800), reply
        assert reply["width"] == 1280 and reply["height"] == 800, reply
        assert reply["output_name"] == "NATIVE-1" and reply["capture_mode"] == "output", reply
        assert reply["frame_seq"] > 0 and reply["path"] == str(path), reply
    assert second["frame_seq"] > first["frame_seq"], (first, second)
    before = first_path.read_bytes()
    for args in ({"output": "nonexistent"}, {"mode": "isolated-window"}, {"include_cursor": True},
                 {"path": "relative.png"}, {"path": str(first_path)}):
        reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": 43, "command": "screenshot", "params": args}))
        assert "Err" in reply, reply
    assert first_path.read_bytes() == before, "an existing capture was overwritten"


def check_private_keyboard(path, ui):
    def ask(peer, code, pressed):
        return peer.send_raw(json.dumps({"version": 1, "id": 42, "command": "key",
            "params": {"keycode": code, "pressed": pressed}}))

    with IPCClient(path) as observer:
        with IPCClient(path) as owner:
            assert ask(owner, KEY_ALT, True) == {"id": 42, "Ok": "Handled"}
            assert ask(owner, KEY_ALT, True) == {"id": 42, "Err": "KeyAlreadyHeld"}
            assert ask(observer, KEY_ALT, False) == {"id": 42, "Err": "Busy"}
            assert ask(observer, 768, True) == {"id": 42, "Err": "InvalidKey"}
        # The owner disconnected while Alt was held. A new lease must become
        # available without accepting a switcher or sending a foreign release.
        def acquire():
            reply = ask(observer, KEY_ALT, True)
            if reply == {"id": 42, "Err": "Busy"}:
                return False
            assert reply == {"id": 42, "Ok": "Handled"}, reply
            return True
        wait(acquire, "private keyboard owner retired")
        assert ask(observer, KEY_ALT, False) == {"id": 42, "Ok": "Handled"}
        assert ask(observer, KEY_ALT, False) == {"id": 42, "Err": "KeyNotHeld"}
        # A real fixture keyboard event wins over the private lease. The
        # other peer can take a lease only after the real key is released.
        with IPCClient(path) as owner:
            assert ask(owner, KEY_ALT, True) == {"id": 42, "Ok": "Handled"}
            ui.inject("k", KEY_ALT, 1)
            ui.inject("k", KEY_ALT, 0)
            wait(acquire, "physical input retired the private chord")
            assert ask(observer, KEY_ALT, False) == {"id": 42, "Ok": "Handled"}
            assert ask(owner, KEY_ALT, False) == {"id": 42, "Err": "KeyNotHeld"}


def check_held_keys(clint, ui, commands):
    """A new keymap waits for the last key to come up, whoever consumed it."""
    base = clint.config.read_text()
    rate = clint.state()["key_repeat_rate"]

    def hold_consumed():
        # Super+2 belongs to Clint. With Super up again no client holds a key.
        ui.inject("k", KEY_SUPER, 1)
        ui.inject("k", KEY_2, 1)
        ui.inject("k", KEY_SUPER, 0)
        wait(lambda: clint.state()["active_workspace"] == 2, "Clint took the shortcut")

    def layout(name):
        # The other value shows when the file has been applied.
        nonlocal rate
        rate += 1
        text = base.replace(next(line for line in base.splitlines() if line.startswith("key_repeat_rate")),
                            f'key_repeat_rate = {rate}\nxkb_layout = "{name}"')
        before = ui.keymaps()
        clint.write(text)
        wait(lambda: clint.state()["key_repeat_rate"] == rate, "file applied")
        time.sleep(.3)
        assert ui.keymaps() == before, "the keymap changed under a held key"
        return before

    def back():
        ui.inject("k", KEY_SUPER, 1)
        ui.inject("k", KEY_1, 1)
        ui.inject("k", KEY_1, 0)
        ui.inject("k", KEY_SUPER, 0)
        wait(lambda: clint.state()["active_workspace"] == 1, "first workspace")

    hold_consumed()
    before = layout("de")
    ui.inject("k", KEY_2, 0)
    # Nothing else happens here: the release itself has to bring it.
    wait(lambda: ui.keymaps() > before, "new keymap after the consumed release")
    back()
    # Unplugged with the key down, and no release ever reported.
    hold_consumed()
    before = layout("gb")
    ui.inject("r", KEYBOARD)
    ui.inject("a", KEYBOARD)
    wait(lambda: ui.keymaps() > before, "new keymap with the keyboard back")
    back()
    # Another session comes to the front with the key down.
    hold_consumed()
    before = layout("es")
    commands.sendall(b"d")
    assert commands.recv(32) == b"paused"
    commands.sendall(b"e")
    wait(lambda: ui.keymaps() > before, "new keymap after the return")
    wait(lambda: len(clint.state()["pointers"]) == 2, "devices after the return")
    back()
    if MOTION_IPC:
        # Exercise the same genuine compositor shortcut and the consumed-key
        # keymap fence with IPC, not synthetic state in the query response.
        clint.ipc.key(KEY_SUPER, True)
        clint.ipc.key(KEY_2, True)
        clint.ipc.key(KEY_SUPER, False)
        wait(lambda: clint.state()["active_workspace"] == 2, "IPC shortcut routed")
        before = layout("gb")
        clint.ipc.key(KEY_2, False)
        wait(lambda: ui.keymaps() > before, "keymap after IPC release")
        back()
    clint.write(base)
    wait(lambda: clint.saved()["input"]["key_repeat_rate"] == clint.state()["key_repeat_rate"], "file as before")


class Window:
    """A client that prints the keys and buttons it gets."""

    def __init__(self, binary, launch, env, log, app_id, fullscreen=False):
        self.log = log
        with log.open("w") as out:
            self.process = launch([binary, "--app-id", app_id], stderr=out, env=dict(
                env, WAYLAND_DEBUG="client", REDIWM_TEST_COMMANDS="1", REDIWM_TEST_NO_CHILD="1",
                **({"REDIWM_TEST_INITIAL_STATE": "fullscreen"} if fullscreen else {})))
        # Its content has been on the display's path, seen or not.
        wait(lambda: self.got(".release()") or self.got(".done("), f"{app_id} drew")
        time.sleep(.3)

    def got(self, event):
        return sum(event in line and "->" not in line for line in self.log.read_text(errors="replace").splitlines())

    def close(self):
        self.process.terminate()
        self.process.wait(timeout=5)


def check_new_windows(clint, ui, launch, env, directory):
    """A new window takes the keyboard, but not from a game, nor against a rule."""
    windows = []
    built = directory / "new-windows"
    built.mkdir()
    build_client(built)
    binary = built / "client"

    def opened(name, fullscreen=False):
        windows.append(Window(binary, launch, env, directory / f"{name}.log", f"test.{name}", fullscreen))
        return windows[-1]

    def typed():
        """The windows that got a key."""
        before = [window.got(".key(") for window in windows]
        ui.key(KEY_ESCAPE)
        time.sleep(.3)
        return [window for window, count in zip(windows, before) if window.got(".key(") > count]

    base = clint.config.read_text()
    first = opened("first")
    assert typed() == [first], "a new window did not get the keyboard"
    game = opened("game", fullscreen=True)
    assert typed() == [game], "a game that opens by itself did not get the keyboard"
    # Another program's window waits behind it, out of sight and out of reach.
    launcher = opened("launcher")
    assert typed() == [game], "a launcher took the keyboard from the game"
    clicks = game.got(".button("), launcher.got(".button(")
    ui.inject("p", 640, 400)
    ui.inject("b", LEFT, 1)
    ui.inject("b", LEFT, 0)
    wait(lambda: game.got(".button(") > clicks[0], "the game is still in front")
    assert launcher.got(".button(") == clicks[1]
    game.close()
    windows.remove(game)
    rate = clint.state()["key_repeat_rate"] + 1
    line = next(line for line in base.splitlines() if line.startswith("key_repeat_rate"))
    clint.write(base.replace(line, f"key_repeat_rate = {rate}") + '\n[[window_rules]]\napp_id = "test.quiet"\nfocus = false\n')
    wait(lambda: clint.state()["key_repeat_rate"] == rate, "file applied")
    before = typed()
    opened("quiet")
    assert typed() == before != [], "a window took the keyboard against its rule"
    for window in windows:
        window.close()
    clint.write(base)
    ui.fills(1280)
    wait(ui.takes_input, "Settings has the keyboard back")


def check_game_rate(clint, ui, displays, server, launch, env, directory):
    """Automatic, for a game that fills the display without fullscreen, and
    only while it has the keyboard."""
    def rate():
        return next((action for action, value in reversed(displays.events) if value == 1 and action in ("variable", "fixed")), "fixed")

    def other_window():
        ui.inject("k", KEY_ALT, 1)
        ui.key(KEY_TAB)
        ui.inject("k", KEY_ALT, 0)

    base = clint.config.read_text()
    repeat = clint.state()["key_repeat_rate"] + 1
    line = next(line for line in base.splitlines() if line.startswith("key_repeat_rate"))
    clint.write(base.replace(line, f"key_repeat_rate = {repeat}") +
                '\n[[window_rules]]\napp_id = "test.borderless"\nx = 0\ny = 0\nwidth = 1280\nheight = 800\nfloating = true\ndecorations = "client"\n')
    wait(lambda: clint.state()["key_repeat_rate"] == repeat, "file applied")
    assert clint.output("NATIVE-1")["adaptive_sync"] == "auto" and rate() == "fixed"
    game = Window(directory / "new-windows" / "client", launch, env, directory / "borderless.log", "test.borderless")
    wait(lambda: rate() == "variable", "a borderless game fills the display")
    switches = displays.count("variable", "fixed")
    # A look at another window is too short to switch for.
    other_window()
    time.sleep(.2)
    other_window()
    time.sleep(.8)
    assert displays.count("variable", "fixed") == switches and rate() == "variable"
    other_window()
    began = time.monotonic()
    wait(lambda: rate() == "fixed", "the game lost the keyboard")
    assert time.monotonic() - began > .3, "not at once"
    check_idle(server, displays)
    assert displays.count("variable", "fixed") == switches + 1
    game.close()
    clint.write(base)
    ui.fills(1280)
    wait(ui.takes_input, "Settings has the keyboard back")


def check_held_touch(clint, ui, runtime):
    """Assigning a touchscreen to another display ends the contacts it holds."""
    base = clint.config.read_text()
    screen = clint.state()["touchscreens"][0]
    target = lambda: clint.state()["touchscreens"][0]["target"]
    peer = TouchPeer(runtime, "native-kms")
    try:
        peer.wait("ready")
        peer.wait("touch-bound")
        # Tiled beside Settings: find a point that reaches it.
        x = next(x for x in (1100, 200, 640) if touches(ui, peer, x))
        downs, ups, cancels = (peer.text().count(kind) for kind in ("touch-down", "touch-up", "touch-cancel"))
        ui.inject("d", x, 300)
        wait(lambda: peer.text().count("touch-down") == downs + 1, "contact")
        clint.write(base + f'\n[[input_device]]\nid = "{screen["persistent_id"]}"\noutput = "ABSENT-1"\n')
        wait(lambda: target() == "suspended", "assigned to a display that is not there")
        wait(lambda: peer.text().count("touch-cancel") == cancels + 1, "the held contact ended")
        # The finger lifts: nothing is left to end, for this client or the seat.
        ui.inject("u")
        peer.sync()
        assert peer.text().count("touch-up") == ups and peer.text().count("touch-cancel") == cancels + 1
        # An assigned screen that is away takes no new contacts.
        ui.inject("d", x, 300)
        ui.inject("u")
        peer.sync()
        assert peer.text().count("touch-down") == downs + 1
        clint.write(base)
        wait(lambda: target() != "suspended", "assignment removed")
        ui.inject("d", x, 300)
        ui.inject("u")
        wait(lambda: peer.text().count("touch-up") == ups + 1, "a later contact is whole")
        assert peer.text().count("touch-down") == downs + 2
    finally:
        peer.close()
    ui.fills(1280)


def touches(ui, peer, x):
    before = peer.text().count("touch-up")
    ui.inject("d", x, 300)
    ui.inject("u")
    time.sleep(.3)
    return peer.text().count("touch-up") == before + 1


def check_preview_theme(clint, displays, storage):
    """A display change saved during a preview ends it, its colors included."""
    before = taskbar_color(clint, displays, storage)
    x = clint.output("NATIVE-2")["x"]
    with IPCClient(clint.path) as other:
        # `[taskbar_theme]` comes with the preferences, `[theme]` on its own.
        text = clint.config.read_text() + '\n[theme]\ntaskbar_bg = "#123456"\ntaskbar_surface = "#123456"\n'
        assert clint.ask({"preview": text}, other) is None
        wait(lambda: taskbar_color(clint, displays, storage) != before, "previewed color")
        assert clint.ask({"arrange": [{"name": "NATIVE-2", "x": x + 8, "y": 800}]}) is None
        wait(lambda: taskbar_color(clint, displays, storage) == before, "saved color after the display change")
    assert clint.ask({"arrange": [{"name": "NATIVE-2", "x": x, "y": 800}]}) is None


def check_preview_race(clint, runtime):
    """A step that was still being read when another client took over is dropped."""
    text = clint.config.read_text()
    rate = clint.state()["key_repeat_rate"]
    line = f"key_repeat_rate = {rate}"
    assert text.count(line) == 1
    with IPCClient(clint.path) as first, IPCClient(clint.path) as second, (runtime / "rediwm-config.lock").open("a") as lock:
        # Clint's worker reads the config under this lock, so both queue behind it.
        fcntl.flock(lock, fcntl.LOCK_EX)
        assert clint.ask({"preview": text.replace(line, "key_repeat_rate = 77")}, first) is None
        # The newer one cannot be read, so it does not hide the older one.
        assert clint.ask({"preview": "[input\nkey_repeat_rate = = 9"}, second) is None
        fcntl.flock(lock, fcntl.LOCK_UN)
        deadline = time.monotonic() + 1.5
        while time.monotonic() < deadline:
            assert clint.state()["key_repeat_rate"] == rate, "a preview nobody holds any more was shown"
            time.sleep(.01)
    wait(lambda: clint.state()["key_repeat_rate"] == rate, "saved settings")


def check_preview_owner(clint, runtime):
    """What a preview shows goes away, whatever becomes of the ones after it."""
    text = clint.config.read_text()
    rate = clint.state()["key_repeat_rate"]
    line = f"key_repeat_rate = {rate}"
    shown = text.replace(line, "key_repeat_rate = 77")
    now = lambda: clint.state()["key_repeat_rate"]
    # Replaced by text that cannot be read, while its owner is still there.
    with IPCClient(clint.path) as first, IPCClient(clint.path) as second:
        assert clint.ask({"preview": shown}, first) is None
        wait(lambda: now() == 77, "first preview")
        assert clint.ask({"preview": "[input\nkey_repeat_rate = = 9"}, second) is None
        wait(lambda: now() == rate, "saved settings after an unreadable preview")
        assert clint.ask({"preview": shown}, second) is None
        wait(lambda: now() == 77, "a readable one after it")
        # A slip in one's own drag keeps the last good step, and the owner.
        assert clint.ask({"preview": "[input"}, second) is None
        time.sleep(.3)
        assert now() == 77
    wait(lambda: now() == rate, "saved settings when it left")
    # Refused, since the queue is full: the first one still owns the screen. Its
    # end does not fit in the queue either, and must not be forgotten.
    with IPCClient(clint.path) as second, (runtime / "rediwm-config.lock").open("a") as lock:
        with IPCClient(clint.path) as first:
            assert clint.ask({"preview": shown}, first) is None
            wait(lambda: now() == 77, "preview before the full queue")
            fcntl.flock(lock, fcntl.LOCK_EX)
            for _ in range(200):
                if clint.ask({"preview": shown}, first):
                    break
            else:
                raise AssertionError("the queue never filled up")
            assert clint.ask({"preview": shown}, second), "refused"
        time.sleep(.1)
        fcntl.flock(lock, fcntl.LOCK_UN)
        wait(lambda: now() == rate, "saved settings after a full queue")


def check_lost_keyboard(clint, ui, runtime):
    """Unplugging a keyboard with Alt down does not accept the window switcher."""
    def focused():
        lines = [line for line in ui.log.read_text(errors="replace").splitlines() if "wl_keyboard" in line]
        return next((".enter(" in line for line in reversed(lines) if ".enter(" in line or ".leave(" in line), False)

    def switch():
        ui.inject("k", KEY_ALT, 1)
        ui.inject("k", KEY_TAB, 1)
        ui.inject("k", KEY_TAB, 0)
        time.sleep(.3)

    peer = TouchPeer(runtime, "native-kms")
    try:
        peer.wait("ready")
        time.sleep(.5)  # mapped and drawn
        first = focused()
        switch()
        assert focused() == first, "chosen before Alt came up"
        ui.inject("k", KEY_ALT, 0)
        wait(lambda: focused() != first, "a real release chooses the other window")
        # The first window is selected now, and nobody lets go of Alt.
        switch()
        ui.inject("r", KEYBOARD)
        time.sleep(.3)
        ui.inject("a", KEYBOARD)
        time.sleep(.5)
        assert focused() != first, "the lost keyboard chose a window"
    finally:
        peer.close()
    ui.fills(1280)


def check_night_light(clint, ui, displays, server, commands, root):
    """The color of the displays, which is in their controllers and in no frame."""
    WHITE = (65535, 65535, 65535)

    def color(name):
        # The first controller can only drive the second display.
        controller = {"NATIVE-1": 1, "NATIVE-2": 0}[name]
        events = list(displays.events)
        at = next((i for i in range(len(events) - 5, -1, -1) if events[i] == ("gamma", controller)), None)
        return WHITE if at is None else tuple(value for _, value in events[at + 1:at + 4])

    def middle():
        return next(value for action, value in reversed(displays.events) if action == "middle")

    base = clint.config.read_text()
    warm = lambda name: color(name)[0] == 65535 and color(name)[0] > color(name)[1] > color(name)[2] > 0
    # On without a word in the file, as in the classic session.
    assert "night_light" not in base and warm("NATIVE-1") and warm("NATIVE-2")
    ui.page("displays")
    ui.click("night_light")
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") == WHITE, "off")
    assert clint.saved()["night_light"]["enabled"] is False
    wait(ui.settled, "Displays page")
    ui.click("night_light")
    wait(lambda: warm("NATIVE-1") and warm("NATIVE-2"), "both displays are warm")
    assert color("NATIVE-1") == color("NATIVE-2") and clint.saved()["night_light"]["enabled"]
    wait(ui.settled, "Displays page")
    soft = color("NATIVE-1")
    on = base + '\n[night_light]\nschedule = "always"\ntemperature = 3400\n'
    clint.write(on)
    wait(lambda: color("NATIVE-1")[2] < soft[2] and color("NATIVE-2") == color("NATIVE-1"), "warmer")
    # A running display is never waited for: each table came with a frame.
    waited = displays.count("waited")
    assert displays.count("carried") >= 6 and displays.count("gamma") == waited + displays.count("carried")
    refuse, before = root / REFUSE_COLOR, color("NATIVE-1")
    # Busy for two frames, and then the newest color.
    refuse.write_text(f"{errno.EBUSY} 2 ")
    clint.write(on.replace("temperature = 3400", "temperature = 3000"))
    wait(lambda: color("NATIVE-1")[2] < before[2] and color("NATIVE-2") == color("NATIVE-1"), "after two busy frames")
    # Refused: the frames go on without it, and it is not asked again.
    refuse.write_text(f"{errno.EINVAL} 2 ")
    count = displays.count("gamma")
    clint.write(on.replace("temperature = 3400", "temperature = 2500"))
    wait(lambda: refuse.read_text().split()[1] == "0", "both displays refused")
    check_idle(server, displays)
    assert displays.count("gamma") == count
    clint.write(on)
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") == before, "the next color is taken")
    # No memory for the request: given up as well, and quiet after it.
    (root / REFUSE_REQUEST).write_text(f"{errno.ENOMEM} 2 ")
    count = displays.count("gamma")
    clint.write(on.replace("temperature = 3400", "temperature = 2500"))
    wait(lambda: (root / REFUSE_REQUEST).read_text().split()[1] == "0", "both displays without memory")
    check_idle(server, displays)
    assert displays.count("gamma") == count
    # At work for the ordinary flip as well: that frame is offered again until
    # it is taken, and no other goes before it.
    refuse.write_text(f"{errno.EBUSY} 1 ")
    (root / REFUSE_FLIP).write_text(f"{errno.EBUSY} 5 ")
    clint.write(on.replace("temperature = 3400", "temperature = 3000"))
    wait(lambda: displays.count("flip-busy") == 5, "a frame was offered again")
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") != before, "and the color came with a later one")
    clint.write(on)
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") == before, "the first color again")
    assert displays.count("waited") == waited
    # The same color again is no work for the controller, and no timer runs.
    count = displays.count("gamma")
    clint.write(on.replace("temperature = 3400", "temperature = 3401"))
    check_idle(server, displays)
    assert displays.count("gamma") == count
    # Saved together with a mode that the driver refuses: the display keeps its
    # mode, and has the new color. The way back needs no new mode, either.
    def with_mode(text, width, height):
        head, name, rest = text.partition('name = "NATIVE-1"\n')
        entry, rest = (rest.split("\n[", 1) + [""])[:2]
        entry = [line for line in entry.splitlines() if line.split(" ")[0] not in ("width", "height", "refresh_mhz")]
        return head + name + "\n".join([*entry, f"width = {width}", f"height = {height}", "refresh_mhz = 60000"]) + "\n[" + rest

    size = lambda: (clint.output("NATIVE-1")["width"], clint.output("NATIVE-1")["height"])
    refused, was = displays.count("refused"), size()
    clint.write(with_mode(on, 800, 600).replace("temperature = 3400", "temperature = 2800"))
    wait(lambda: displays.count("refused") > refused, "the mode is refused")
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") and color("NATIVE-1")[2] < before[2], "its color is not")
    assert size() == was
    clint.write(on)
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") == before and size() == was, "the previous file")
    # The way back to neutral is refused, too. The next session still gets it,
    # because leaving asks once more.
    refuse.write_text(f"{errno.EINVAL} 2 ")
    clint.write(base + '\n[night_light]\nschedule = "always"\ntemperature = 6500\n')
    wait(lambda: refuse.read_text().split()[1] == "0", "neutral refused")
    check_idle(server, displays)
    assert color("NATIVE-1") == color("NATIVE-2") == before
    # A session change takes the card before it says so: we can set nothing
    # any more. The other session sets its own colors, and ours come back.
    count = displays.count("gamma")
    commands.sendall(b"d")
    assert commands.recv(32) == b"paused"
    wait(lambda: displays.events[-1] == ("released", 0), "card closed")
    assert displays.count("gamma") == count + 2 and color("NATIVE-1") == color("NATIVE-2") == WHITE, "only the other session's"
    clint.write(on)
    commands.sendall(b"e")
    wait(lambda: warm("NATIVE-1") and warm("NATIVE-2"), "warm again")
    # One display is never tinted, and has its own gamma.
    assert on.count('name = "NATIVE-2"') == 1
    clint.write(on.replace('name = "NATIVE-2"', 'name = "NATIVE-2"\nnight_light = false'))
    wait(lambda: color("NATIVE-2") == WHITE, "excluded display")
    assert warm("NATIVE-1")
    clint.write(on.replace('name = "NATIVE-2"', 'name = "NATIVE-2"\nnight_light = false\ngamma = 2.0'))
    wait(lambda: middle() > 45000, "brighter middle tones")
    assert color("NATIVE-2") == WHITE and warm("NATIVE-1")
    # A preview follows the slider, and ends with its client.
    before = color("NATIVE-1")
    with IPCClient(clint.path) as other:
        assert clint.ask({"preview": on.replace("temperature = 3400", "temperature = 2000")}, other) is None
        wait(lambda: color("NATIVE-1")[2] < before[2], "previewed color")
    wait(lambda: color("NATIVE-1") == before, "saved color")
    clint.write(base)
    wait(lambda: color("NATIVE-1") == color("NATIVE-2") == soft, "as at the start")
    wait(ui.settled, "Displays page")


def check_adaptive_sync(clint, ui, displays, server, commands, root):
    """A variable rate: for a window that fills the display, always, or never."""
    def rate():
        return next((action for action, value in reversed(displays.events) if value == 1 and action in ("variable", "fixed")), "fixed")

    def active():
        return clint.output("NATIVE-1")["adaptive_sync_active"]

    def fullscreen():
        ui.inject("k", KEY_SUPER, 1)
        ui.key(KEY_F)
        ui.inject("k", KEY_SUPER, 0)

    def pick(label):
        ui.choose("adaptive_sync", label)
        wait(lambda: clint.saved_output("NATIVE-1").get("adaptive_sync") == label.lower() and
             ui.settled() and ui.chosen("adaptive_sync") == label, f"{label} saved and shown")

    base = clint.config.read_bytes()
    first, second = clint.output("NATIVE-1"), clint.output("NATIVE-2")
    assert first["adaptive_sync"] == "auto" and first["adaptive_sync_supported"] and not second["adaptive_sync_supported"]
    assert clint.ask({"output": {"output": "NATIVE-2", "adaptive_sync": "always"}}) == "Unsupported"
    assert rate() == "fixed" and not active()
    ui.page("displays")
    if ui.chosen("monitor") != "NATIVE-1":
        ui.choose("monitor", "NATIVE-1")
        wait(lambda: ui.settled() and ui.chosen("monitor") == "NATIVE-1", "first display selected")
    enabled = displays.count("enabled")
    # Automatic: for as long as the window with the keyboard fills it.
    fullscreen()
    wait(lambda: rate() == "variable" and active(), "a window fills the display")
    fullscreen()
    # Nothing is touched from here on, so the switch back asks for its own frame.
    began = time.monotonic()
    wait(lambda: rate() == "fixed" and not active(), "back on the desktop")
    assert time.monotonic() - began > .3, "not at once"
    check_idle(server, displays)
    pick("Always")
    wait(lambda: rate() == "variable" and active(), "always")
    check_idle(server, displays)
    pick("Off")
    wait(lambda: rate() == "fixed" and not active(), "off")
    check_idle(server, displays)
    left = lambda file: int((root / file).read_text().split()[1])
    # At work, for the question and for the frame: the next frames ask again.
    (root / REFUSE_VRR_TEST).write_text(f"{errno.EBUSY} 1 ")
    (root / REFUSE_VRR).write_text(f"{errno.EBUSY} 1 ")
    pick("Always")
    wait(lambda: rate() == "variable" and active(), "after two busy answers")
    assert left(REFUSE_VRR_TEST) == left(REFUSE_VRR) == 0
    pick("Off")
    wait(lambda: rate() == "fixed" and not active(), "off again")
    # At work for the question and then for the ordinary flip as well: the frame
    # is offered again until it is taken, and the next one asks once more.
    (root / REFUSE_VRR_TEST).write_text(f"{errno.EBUSY} 1 ")
    (root / REFUSE_FLIP).write_text(f"{errno.EBUSY} 4 ")
    count = displays.count("flip-busy")
    pick("Always")
    wait(lambda: rate() == "variable" and active(), "after a frame that had to wait")
    assert displays.count("flip-busy") == count + 4 and left(REFUSE_VRR_TEST) == left(REFUSE_FLIP) == 0
    pick("Off")
    wait(lambda: rate() == "fixed" and not active(), "off once more")
    # Accepted as a question, refused with the frame: given up, and quiet.
    (root / REFUSE_VRR).write_text(f"{errno.ENOMEM} 9 ")
    pick("Always")
    wait(lambda: left(REFUSE_VRR) == 8, "refused with the frame")
    check_idle(server, displays)
    assert left(REFUSE_VRR) == 8 and not active() and not clint.output("NATIVE-1")["adaptive_sync_needs_modeset"]
    (root / REFUSE_VRR).unlink()
    pick("Off")
    # A driver that needs a new mode for it: said once, and the frames go on.
    (root / REFUSE_VRR_TEST).write_text(f"{errno.EINVAL} 9 ")
    pick("Always")
    wait(lambda: clint.output("NATIVE-1")["adaptive_sync_needs_modeset"], "refused")
    check_idle(server, displays)
    assert left(REFUSE_VRR_TEST) == 8 and rate() == "fixed" and not active()
    (root / REFUSE_VRR_TEST).unlink()
    assert displays.count("enabled") == enabled, "no display went dark for it"
    pick("Off")
    # A driver without atomic commits, after a session switch: the setting is
    # saved for the next mode, and no frame is drawn for it over and over.
    def switch():
        commands.sendall(b"d")
        assert commands.recv(32) == b"paused"
        commands.sendall(b"e")
        wait(lambda: displays.count("enabled") >= enabled + 2, "both displays are back")
        return displays.count("enabled")

    (root / REFUSE_ATOMIC).write_text(f"{errno.EOPNOTSUPP} 1000000 ")
    enabled = switch()
    check_idle(server, displays)
    pick("Always")
    assert clint.output("NATIVE-1")["adaptive_sync_needs_modeset"]
    check_idle(server, displays)
    assert rate() == "fixed" and not active() and displays.count("enabled") == enabled
    enabled = switch()
    wait(lambda: rate() == "variable" and active(), "on with the next mode")
    check_idle(server, displays)
    (root / REFUSE_ATOMIC).unlink()
    enabled = switch()
    wait(lambda: rate() == "variable" and active(), "still on")
    clint.write(base.decode())
    wait(lambda: clint.output("NATIVE-1")["adaptive_sync"] == "auto", "as before")
    wait(ui.settled, "Displays page")


class Dock:
    """tests/dock_client.c, and what it knows of each window."""

    def __init__(self, launch, env, directory, *options):
        if not directory.exists():
            directory.mkdir()
            shell = Path(subprocess.check_output(["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
            protocols = {"wlr-foreign-toplevel": ROOT / "protocol/wlr-foreign-toplevel-management-unstable-v1.xml",
                         "wlr-layer-shell": ROOT / "protocol/wlr-layer-shell-unstable-v1.xml",
                         "ext-workspace": shell / "staging/ext-workspace/ext-workspace-v1.xml",
                         "xdg-shell-types": shell / "stable/xdg-shell/xdg-shell.xml"}
            for name, protocol in protocols.items():
                for mode, suffix in (("client-header", "-client-protocol.h"), ("private-code", ".c")):
                    subprocess.run(["wayland-scanner", mode, protocol, directory / (name + suffix)], check=True)
            subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{directory}", ROOT / "tests/dock_client.c",
                            *(directory / f"{name}.c" for name in protocols), "-lwayland-client", "-o", directory / "dock"], check=True)
        self.states, self.outputs, self.parents, self.events, self.displays = {}, {}, {}, [], set()
        self.workspaces = {}
        self.process = launch([directory / "dock", *options], env=env)
        self.read()

    def read(self):
        """Everything up to the next answer to a roundtrip."""
        while True:
            line = self.process.stdout.readline()
            assert line, self.events[-20:]
            kind, _, rest = line.strip().partition(" ")
            if kind == "sync":
                return
            app, *values = rest.split(" ") if rest else [""]
            # The dock's displays are its own, also while locked.
            if kind == "display":
                self.displays.add(app)
                continue
            if kind in ("gone", "released"):
                name = app.removeprefix("old-")
                self.displays.discard(name if kind == "gone" else app)
                for outputs in self.outputs.values():
                    if kind == "gone" and name in outputs:
                        outputs.add(app)
                        outputs.remove(name)
                    elif kind == "released":
                        outputs.discard(app)
                continue
            self.events.append(line.strip())
            if kind == "state":
                self.states[app] = set(values)
            elif kind == "enter":
                self.outputs.setdefault(app, set()).add(values[0])
            elif kind == "leave":
                self.outputs[app].remove(values[0])
            elif kind == "parent":
                self.parents[app] = values[0]
            elif kind == "closed":
                self.states.pop(app, None)
            elif kind == "workspace":
                self.workspaces[app] = values[0] == "active"
            elif kind == "workspace-removed":
                del self.workspaces[app]

    def ask(self, command="sync"):
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()
        self.read()

    def until(self, predicate, description):
        def seen():
            self.ask()
            return predicate()
        try:
            wait(seen, description, timeout=5)
        except AssertionError as error:
            raise AssertionError(f"{error}: {self.states} {self.outputs} {self.workspaces} {self.events[-20:]}") from None

    def on(self, workspace):
        self.until(lambda: [name for name, active in self.workspaces.items() if active] == [workspace], f"on workspace {workspace}")

    def shows(self, app, *states):
        self.until(lambda: self.states.get(app) == set(states), f"{app} is {states}")


def check_dock_locked_displays(clint, dock, launch, env, directory, locker, monitor):
    """Displays come and go while the screen is locked. The docks hear of the
    windows on them afterwards, and then all of it."""
    settings = "rediwm-settings"
    late = Dock(launch, env, directory / "dock", "--late")
    late.until(lambda: "test.peer" in late.states, "the windows are listed")
    assert not late.outputs and not late.displays

    def locked(steps):
        process = launch([locker, "lock"], env=env)
        clint.next_change(locked=True)
        for one in (dock, late):
            one.ask()
        counts = len(dock.events), len(late.events)
        steps()
        for command in (f"activate {settings}", "maximize test.peer", "minimize test.peer", "fullscreen test.peer NATIVE-1", "close test.peer", "workspace 2", "workspace-ask 2"):
            dock.ask(command)
        for one in (dock, late):
            one.ask()
        assert (len(dock.events), len(late.events)) == counts, (dock.events[counts[0]:], late.events[counts[1]:])
        process.stdin.write("unlock\n")
        process.stdin.flush()
        clint.next_change()
        assert process.wait(timeout=5) == 0

    def on(output, *docks):
        for one in docks or (dock, late):
            one.until(lambda: one.outputs.get("test.peer") == {output}, f"on {output} alone")

    def group(*outputs):
        """The workspaces are on every display there is."""
        for one in (dock, late):
            one.until(lambda: one.outputs.get("(group)", set()) == set(outputs), f"workspaces on {outputs}")
            one.on("1")

    def unplugged():
        monitor.sendall(b"1")
        for one in (dock, late):
            one.until(lambda: "NATIVE-2" not in one.displays, "the display went away")

    def replugged():
        monitor.sendall(b"2")
        dock.until(lambda: "NATIVE-2" in dock.displays, "the display is back")
        late.ask()  # It hears of it, too.
        late.ask("bind")
        late.until(lambda: "NATIVE-2" in late.displays, "the display is back")

    dock.ask("fullscreen test.peer NATIVE-2")
    on("NATIVE-2", dock)
    # Bound late, with the window already there.
    late.ask("workspace-ask 2")
    locked(lambda: late.ask("bind"))
    on("NATIVE-2")
    group("NATIVE-1", "NATIVE-2")
    # Asked for while locked, or before that: void.
    for one in (dock, late):
        one.ask("workspace-commit")
        time.sleep(.1)
    group("NATIVE-1", "NATIVE-2")

    # Gone, and back in the same place. One dock drops the old object first.
    def swap():
        unplugged()
        late.ask("release old-NATIVE-2")
        replugged()
    locked(swap)
    on("NATIVE-1")
    group("NATIVE-1", "NATIVE-2")
    assert not any(event.startswith("leave test.peer") for event in late.events), "an object the dock gave back"

    # The same for one out of view, and with the display still away.
    dock.ask("fullscreen test.peer NATIVE-2")
    on("NATIVE-2")
    dock.ask("minimize test.peer")
    dock.until(lambda: "minimized" in dock.states["test.peer"], "minimized")
    locked(unplugged)
    on("NATIVE-1")
    group("NATIVE-1")
    # And without a lock.
    replugged()
    group("NATIVE-1", "NATIVE-2")
    dock.ask("activate test.peer")
    dock.ask("fullscreen test.peer NATIVE-2")
    on("NATIVE-2")
    dock.ask("minimize test.peer")
    dock.until(lambda: "minimized" in dock.states["test.peer"], "minimized")
    unplugged()
    on("NATIVE-1")
    replugged()
    dock.ask("activate test.peer")
    dock.ask("unfullscreen test.peer")
    dock.shows("test.peer", "activated")
    on("NATIVE-1")

    # Something else than a seat ends the client, and moves no focus.
    late.process.stdin.write(f"activate-output {settings} NATIVE-1\n")
    late.process.stdin.flush()
    assert late.process.wait(timeout=5) == 1
    dock.ask()
    dock.shows("test.peer", "activated")


def check_dock_refusals(clint, ui, dock, launch, env, directory, locker, monitor):
    """What a dock may not do, and that the same works once the reason is gone."""
    settings = "rediwm-settings"
    other = Dock(launch, env, directory / "dock")
    focused = lambda: (clint.ipc.get_focused_window() or {}).get("app_id")

    def nothing(description, *commands):
        """None of these has an effect."""
        dock.ask()
        before = dict(dock.states), focused(), len(dock.events)
        for command in commands or (f"activate {settings}", "maximize test.peer", "fullscreen test.peer", "minimize test.peer", "workspace 2"):
            dock.ask(command)
        time.sleep(.2)
        dock.ask()
        assert (dock.states, focused(), len(dock.events)) == before, (description, before, dock.states, focused(), dock.events[-8:])

    dock.ask("activate test.peer")
    dock.shows("test.peer", "activated")
    moved = lambda: next(window for window in clint.ipc.get_windows() if window["app_id"] == "test.peer")
    box = moved()
    x, y = box["x"] + box["width"] // 2, box["y"] + box["height"] // 2

    # A button is down in some window.
    ui.inject("p", x, y)
    ui.inject("b", 0x110, 1)
    nothing("a held button")
    # What it asked for then does not count later either.
    dock.ask("workspace-ask 2")
    ui.inject("b", 0x110, 0)
    nothing("asked under a held button", "workspace-commit")
    # Nor what it asked for before the user did something else.
    dock.ask("workspace-ask 2")
    ui.inject("b", 0x110, 1)
    ui.inject("b", 0x110, 0)
    nothing("asked before a click", "workspace-commit")
    dock.ask(f"activate {settings}")
    dock.shows(settings, "activated")
    dock.ask("activate test.peer")
    dock.shows("test.peer", "activated")

    # The user drags the window over to the other tile, and it still arrives.
    ui.inject("k", KEY_SUPER, 1)
    ui.inject("b", 0x110, 1)
    ui.inject("p", x - 40, y + 20)
    nothing("a drag")
    ui.inject("p", 200, y)
    ui.inject("b", 0x110, 0)
    ui.inject("k", KEY_SUPER, 0)
    wait(lambda: moved()["x"] < box["x"] - 300, "the tiles changed places")

    # Somebody else's prompt has the keyboard, and keeps it.
    def prompt():
        other.ask("panel")
        other.until(lambda: focused() is None, "the prompt has the keyboard")

    prompt()
    dock.shows("test.peer")
    nothing("another one's prompt")
    # Not even when the dock has a panel of its own under it.
    other.ask("unpanel")
    dock.shows("test.peer", "activated")
    dock.ask("panel")
    dock.shows("test.peer")
    other.ask("panel")
    other.ask()
    time.sleep(.2)
    nothing("another one's prompt over the dock's own")
    other.ask("unpanel")
    other.ask()
    dock.ask(f"activate {settings}")
    dock.ask("unpanel")
    dock.shows(settings, "activated")
    dock.ask("activate test.peer")
    dock.shows("test.peer", "activated")
    prompt()
    # The one who shows it may choose a window, as a window switcher does. The
    # window has the keyboard when the switcher is gone.
    other.ask(f"activate {settings}")
    dock.shows("test.peer")
    assert focused() is None
    other.ask("unpanel")
    dock.shows(settings, "activated")
    # Also from another workspace, and out of the taskbar.
    dock.ask("minimize test.peer")
    dock.until(lambda: "minimized" in dock.states["test.peer"], "minimized")
    ui.inject("k", KEY_SUPER, 1)
    ui.key(KEY_2)
    ui.inject("k", KEY_SUPER, 0)
    dock.shows(settings)
    prompt()
    other.ask("activate test.peer")
    other.ask("unpanel")
    dock.shows("test.peer", "activated")
    # A bar that has the keyboard itself may switch as well.
    prompt()
    other.ask("workspace 2")
    dock.on("2")
    other.ask("workspace 1")
    dock.on("1")
    other.ask("unpanel")
    dock.shows("test.peer", "activated")
    # An object that is gone asks for nothing.
    other.ask("workspace-ask 2")
    other.ask("workspace-destroy 2")
    nothing("asked through an object that is gone", "sync")
    other.ask("workspace-commit")
    nothing("asked through an object that is gone", "sync")
    other.process.stdin.close()
    assert other.process.wait(timeout=5) == 0

    # Locked: no news, and no commands.
    process = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    count = len(dock.events)
    for command in (f"activate {settings}", "maximize test.peer", "minimize test.peer", "close test.peer"):
        dock.ask(command)
    dock.ask()
    assert len(dock.events) == count, dock.events[count:]
    process.stdin.write("unlock\n")
    process.stdin.flush()
    clint.next_change()
    dock.shows("test.peer", "activated")
    assert process.wait(timeout=5) == 0

    check_dock_locked_displays(clint, dock, launch, env, directory, locker, monitor)

    # A sandboxed app does not see the windows at all.
    private = Path(env["XDG_RUNTIME_DIR"]) / "dock-sandbox"
    broker = launch([locker, "security-context", str(private), "org.rediwm.test", "org.example.Dock"], env=env)
    assert broker.stdout.readline().strip() == "listening"
    inside = launch([directory / "dock/dock"], env=dict(env, WAYLAND_DISPLAY=str(private)))
    lines = inside.communicate(timeout=5)[0].splitlines()
    assert sorted(lines) == ["display NATIVE-1", "display NATIVE-2", "no manager", "no workspaces"] and inside.returncode == 0, lines
    broker.stdin.write("exit\n")
    broker.stdin.flush()
    broker.wait(timeout=5)


def check_bar(clint, ui, dock):
    """A bar from outside shows the workspaces and switches between them."""
    def press(key):
        ui.inject("k", KEY_SUPER, 1)
        ui.key(key)
        ui.inject("k", KEY_SUPER, 0)

    assert dock.outputs["(group)"] == {"NATIVE-1", "NATIVE-2"}, dock.outputs
    assert {"workspace-id 1 rediwm-workspace-1", "workspace-id 2 rediwm-workspace-2", "in-group 1", "in-group 2"} <= set(dock.events), dock.events
    assert set(dock.workspaces) == {"1", "2"}, dock.workspaces
    dock.on("1")
    press(KEY_2)
    dock.on("2")
    # Only the commit counts, and the last of several.
    dock.ask("workspace-ask 1")
    time.sleep(.2)
    dock.on("2")
    dock.ask("workspace-commit")
    dock.on("1")
    dock.ask("workspace-commit")
    dock.on("1")
    # The user chose something else in between.
    dock.ask("workspace-ask 2")
    press(KEY_2 + 1)
    dock.on("3")
    count = len(dock.events)
    dock.ask("workspace-commit")
    time.sleep(.2)
    dock.ask()
    assert len(dock.events) == count, dock.events[count:]
    assert set(dock.workspaces) == {"1", "2", "3"}, dock.workspaces
    dock.ask("workspace 1")
    dock.on("1")
    assert sum(event.startswith("workspace-id 1 ") for event in dock.events) == 1, "announced again"


def check_dock_x11(clint, ui, dock, launch, env, directory, locker):
    """X11 windows are windows like others, and their menus are none."""
    info = wait(lambda: (lambda info: info["xwayland_enabled"] and info)(clint.ipc.get_runtime()), "Xwayland")
    from rootless import build_client as build_x11
    authority, = Path(env["XDG_RUNTIME_DIR"]).glob("native-xauth-*")
    app, settings = "XwaylandFixture", "rediwm-settings"
    client = launch([build_x11(directory / "dock"), "--title", "X11 words"],
                    env=dict(env, DISPLAY=info["xwayland_display"], XAUTHORITY=str(authority)))
    dock.until(lambda: app in dock.states and dock.outputs.get(app) == {"NATIVE-1"}, "the X11 window is listed")
    assert f"title {app} X11 words" in dock.events or "title - X11 words" in dock.events, dock.events[-12:]

    def send(line):
        client.stdin.write(line + "\n")
        client.stdin.flush()

    dock.ask(f"activate {app}")
    dock.shows(app, "activated")
    count = sum(event.startswith("app ") for event in dock.events)
    send("popup")
    time.sleep(.3)
    dock.ask()
    assert sum(event.startswith("app ") for event in dock.events) == count, "a menu is listed"
    send("close-popup")
    for command, *states in (("maximize", "activated", "maximized"), ("unmaximize", "activated"),
                             ("fullscreen", "activated", "fullscreen"), ("unfullscreen", "activated"), ("minimize", "minimized")):
        dock.ask(f"{command} {app}")
        dock.shows(app, *states)
    dock.ask(f"activate {app}")
    dock.shows(app, "activated")

    # A held button, and the lock.
    box = next(window for window in clint.ipc.get_windows() if window["app_id"] == app)
    ui.inject("p", box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)
    ui.inject("b", 0x110, 1)
    dock.ask()
    count = len(dock.events)
    for command in (f"activate {settings}", f"maximize {app}", f"minimize {app}"):
        dock.ask(command)
    time.sleep(.2)
    dock.ask()
    assert len(dock.events) == count, dock.events[count:]
    ui.inject("b", 0x110, 0)
    process = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    dock.ask()
    count = len(dock.events)
    send("title Secret")
    for command in (f"activate {settings}", f"maximize {app}", f"minimize {app}", f"close {app}"):
        dock.ask(command)
    time.sleep(.3)
    dock.ask()
    assert len(dock.events) == count, dock.events[count:]
    process.stdin.write("unlock\n")
    process.stdin.flush()
    clint.next_change()
    dock.until(lambda: f"title {app} Secret" in dock.events, "the title of now")
    dock.shows(app, "activated")
    assert process.wait(timeout=5) == 0
    dock.ask(f"close {app}")
    dock.until(lambda: f"closed {app}" in dock.events, "closed")
    client.stdin.close()
    client.wait(timeout=5)
    print("a dock from outside listed and controlled an X11 window")


def check_dock(clint, ui, launch, env, directory, locker, monitor):
    """A dock from outside follows the windows and controls them."""
    settings = "rediwm-settings"
    dock = Dock(launch, env, directory / "dock")
    dock.shows(settings, "activated")
    assert dock.outputs[settings] == {"NATIVE-1"}, dock.outputs
    build_client(directory / "dock")
    marker = directory / "ask-before-closing"
    peer = launch([directory / "dock/client", "--app-id", "test.peer", "--title", "Two words"],
                  env=dict(env, REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_CLOSE_MARKER=str(marker)))
    dock.until(lambda: "test.peer" in dock.states, "the new window is listed")
    dock.until(lambda: dock.outputs.get("test.peer") == {"NATIVE-1"}, "and on its display")
    assert any(event.endswith("Two words") for event in dock.events), dock.events
    dock.ask("activate test.peer")
    dock.shows("test.peer", "activated")
    dock.shows(settings)
    dock.ask("maximize test.peer")
    dock.shows("test.peer", "activated", "maximized")
    dock.ask("maximize test.peer")  # asked twice, still maximized
    dock.shows("test.peer", "activated", "maximized")
    dock.ask("unmaximize test.peer")
    dock.shows("test.peer", "activated")
    dock.ask("fullscreen test.peer NATIVE-2")
    dock.shows("test.peer", "activated", "fullscreen")
    dock.until(lambda: dock.outputs["test.peer"] == {"NATIVE-2"}, "fullscreen where the dock said")
    assert clint.ask({"output": {"output": "NATIVE-2", "enabled": False}}) is None
    dock.until(lambda: dock.outputs["test.peer"] == {"NATIVE-1"}, "moved from the display that went away")
    assert clint.ask({"output": {"output": "NATIVE-2", "enabled": True}}) is None
    wait(lambda: clint.output("NATIVE-2")["enabled"], "the display came back")
    # The dock meets the new output, and then hears its name.
    dock.ask()
    dock.ask()
    dock.ask("fullscreen test.peer NATIVE-2")
    dock.until(lambda: dock.outputs["test.peer"] == {"NATIVE-2"}, "fullscreen on the display that came back")
    dock.ask("unfullscreen test.peer")
    dock.shows("test.peer", "activated")
    dock.until(lambda: dock.outputs["test.peer"] == {"NATIVE-1"}, "back again")
    dock.ask("minimize test.peer")
    dock.until(lambda: "minimized" in dock.states["test.peer"], "minimized")
    assert dock.outputs["test.peer"] == {"NATIVE-1"}, "a minimized window keeps its display"
    dock.ask("activate test.peer")
    dock.shows("test.peer", "activated")

    # From another workspace, the dock brings the user to the window.
    ui.inject("k", KEY_SUPER, 1)
    ui.key(KEY_2)
    ui.inject("k", KEY_SUPER, 0)
    dock.shows("test.peer")
    assert dock.outputs["test.peer"] == {"NATIVE-1"}, "out of view, not gone"
    dock.ask(f"activate {settings}")
    dock.shows(settings, "activated")

    check_bar(clint, ui, dock)
    dock.ask(f"activate {settings}")
    dock.shows(settings, "activated")
    check_dock_refusals(clint, ui, dock, launch, env, directory, locker, monitor)

    if os.environ.get("REDIWM_TEST_CLINT_XWAYLAND"):
        check_dock_x11(clint, ui, dock, launch, env, directory, locker)
        dock.ask("activate test.peer")
        dock.shows("test.peer", "activated")

    # Closing asks the app, which may ask in turn. Its dialog is a window too.
    marker.touch()
    dock.ask("close test.peer")
    dock.until(lambda: dock.parents.get("test.peer") == "test.peer", "a dialog, and whose it is")
    assert peer.poll() is None and any(event.endswith("Confirm close") for event in dock.events), dock.events
    marker.unlink()
    dock.ask("close test.peer")  # the newest of that name: the dialog
    dock.until(lambda: "closed test.peer" in dock.events, "the dialog closed")
    assert peer.poll() is None
    dock.ask("close test.peer")
    peer.wait(timeout=5)
    dock.ask("stop")
    dock.until(lambda: "finished" in dock.events, "no news of new windows")
    dock.ask("stop-workspaces")
    dock.until(lambda: "workspaces-finished" in dock.events, "the bar had enough")
    # What it knows already stays usable.
    dock.ask(f"minimize {settings}")
    dock.until(lambda: "minimized" in dock.states[settings], "minimized after the end of the list")
    dock.ask(f"unminimize {settings}")
    dock.shows(settings, "activated")
    dock.process.stdin.close()
    assert dock.process.wait(timeout=5) == 0
    ui.fills(1280)


def check_virtual_pointer(clint, ui, launch, env, locker, monitor, directory):
    """tests/virtual_pointer_client.c points, clicks and scrolls, with and
    without a mouse, but takes nothing from anybody else."""
    directory.mkdir()
    protocol = ROOT / "protocol/wlr-virtual-pointer-unstable-v1.xml"
    for mode, name in (("client-header", "wlr-virtual-pointer-client-protocol.h"), ("private-code", "wlr-virtual-pointer.c")):
        subprocess.run(["wayland-scanner", mode, protocol, directory / name], check=True)
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{directory}", ROOT / "tests/virtual_pointer_client.c",
                    directory / "wlr-virtual-pointer.c", "-lwayland-client", "-o", directory / "remote"], check=True)
    build_client(directory)

    def remote(*output):
        pointer = Observer(launch([directory / "remote", *output], env=env))
        pointer.expect("ok")
        return pointer

    def ask(pointer, *request):
        pointer.process.stdin.write(" ".join(map(str, request)) + "\n")
        pointer.process.stdin.flush()
        pointer.expect("ok")

    def quit(pointer):
        pointer.process.stdin.close()
        assert pointer.process.wait(timeout=5) == 0

    def place(line):
        return [float(value) for value in line.split()[-2:]]

    window = Observer(launch([directory / "client", "--app-id", "test.remote"],
                             env=dict(env, REDIWM_TEST_NO_CHILD="1", REDIWM_TEST_DECORATION="absent")))
    window.expect("frame")
    time.sleep(.5)  # tiled: the right half of the first display
    pointer = remote("NATIVE-1")
    ask(pointer, "to", 3, 1, 4, 2)
    x, y = place(window.expect("enter main"))
    ask(pointer, "move", 10, -5)
    assert place(window.expect("motion")) == [x + 10, y - 5]
    # Twice down is down, and twice up is up.
    for state in (1, 1, 0, 0):
        ask(pointer, "button", LEFT, state)
    ask(pointer, "wheel", 15, 1)
    window.expect("axis 15.000")
    assert [line for line in window.events if line.startswith("button")] == [f"button {LEFT} 1", f"button {LEFT} 0"], window.events
    # One that goes away does not leave its button down.
    ask(pointer, "button", LEFT, 1)
    window.expect(f"button {LEFT} 1")
    quit(pointer)
    window.expect(f"button {LEFT} 0")

    def buttons(count, *wanted):
        """Exactly these reached the window since then."""
        time.sleep(.2)
        window.drain()
        assert [line for line in window.events[count:] if line.startswith(("button", "axis"))] == list(wanted), window.events[count:]

    def seen():
        window.drain()
        return len(window.events)

    # Two of them: whoever presses first has the buttons.
    pointer, rival = remote("NATIVE-1"), remote("NATIVE-1")
    count = seen()
    ask(pointer, "button", LEFT, 1)
    ask(rival, "button", LEFT, 1)
    ask(rival, "button", LEFT, 0)
    ask(rival, "button", MIDDLE, 1)
    ask(rival, "wheel", 15, 1)
    ask(rival, "move", 50, 50)
    ask(rival, "button", MIDDLE, 0)
    buttons(count, f"button {LEFT} 1")
    # The one who has them may hold another, and releases its own alone.
    ask(pointer, "button", MIDDLE, 1)
    ask(pointer, "button", MIDDLE, 0)
    ask(pointer, "button", LEFT, 0)
    ask(rival, "button", LEFT, 1)
    ask(pointer, "button", LEFT, 0)
    ask(rival, "button", LEFT, 0)
    buttons(count, *(f"button {code} {state}" for code, state in ((LEFT, 1), (MIDDLE, 1), (MIDDLE, 0), (LEFT, 0), (LEFT, 1), (LEFT, 0))))
    quit(rival)

    # A real button is down: it stays the user's.
    count = seen()
    ui.inject("b", LEFT, 1)
    window.expect(f"button {LEFT} 1")
    ask(pointer, "button", LEFT, 1)
    ask(pointer, "move", 30, 0)
    ask(pointer, "button", LEFT, 0)
    ask(pointer, "wheel", 15, 1)
    ui.inject("b", LEFT, 0)
    window.expect(f"button {LEFT} 0")
    buttons(count, f"button {LEFT} 1", f"button {LEFT} 0")
    # Scrolling that waited for its frame during a click is over.
    count = seen()
    ask(pointer, "collect", 45, 3)
    ui.inject("b", LEFT, 1)
    ui.inject("b", LEFT, 0)
    ask(pointer, "frame")
    buttons(count, f"button {LEFT} 1", f"button {LEFT} 0")
    # And it takes the buttons away from remote control.
    ask(pointer, "button", LEFT, 1)
    window.expect(f"button {LEFT} 1")
    count = seen()
    ui.inject("b", LEFT, 1)
    window.expect(f"button {LEFT} 1")
    ask(pointer, "button", LEFT, 0)
    buttons(count, f"button {LEFT} 1")
    assert sum(line.startswith("enter main") for line in window.events[count:]) == 1, window.events[count:]
    ui.inject("b", LEFT, 0)
    window.expect(f"button {LEFT} 0")
    buttons(count, f"button {LEFT} 1", f"button {LEFT} 0")
    # Nonsense changes nothing, and only ends whoever sends it.
    count = seen()
    for code, state in ((LEFT, 7), (30, 1), (0xffffff, 1)):
        ask(pointer, "button", code, state)
    rival = remote("NATIVE-1")
    rival.process.stdin.write("axis 9 1\n")
    rival.process.stdin.flush()
    assert rival.process.wait(timeout=5) == 1
    buttons(count)
    quit(pointer)

    # Without an output, positions span all displays.
    everywhere = remote()
    second = clint.output("NATIVE-2")
    extent = [max(output[at] + output[size] for output in clint.state()["outputs"]) for at, size in (("x", "logical_width"), ("y", "logical_height"))]
    ask(everywhere, "to", second["x"] + 200, second["y"] + 200, *extent)
    ask(everywhere, "to", 960, 400, *extent)
    assert place(window.expect("enter main")) == [x, y]
    quit(everywhere)

    # Remote control of a machine without a mouse.
    for device in (MOUSE, TOUCHPAD, TOUCHSCREEN):
        ui.inject("r", device)
    wait(lambda: not clint.state()["touchscreens"], "no pointing device left")
    pointer = remote("NATIVE-1")
    ask(pointer, "to", 3, 1, 4, 2)
    window.drain()  # it starts in the middle of all displays, which may be here
    assert place(next(line for line in reversed(window.events) if line.startswith(("enter main", "motion")))) == [x, y]

    # The lock screen is for whoever sits there, and nothing from before or
    # during it counts afterwards.
    def locked(during=lambda: None):
        screen = launch([locker, "lock"], env=env)
        clint.next_change(locked=True)
        during()
        screen.stdin.write("unlock\n")
        screen.stdin.flush()
        assert screen.wait(timeout=5) == 0
        clint.next_change()

    def tries():
        ask(pointer, "button", LEFT, 1)
        ask(pointer, "move", 5, 5)
        ask(pointer, "collect", 45, 3)

    count = seen()
    locked(tries)
    ask(pointer, "button", LEFT, 0)
    ask(pointer, "frame")
    buttons(count)
    ask(pointer, "button", LEFT, 1)
    ask(pointer, "collect", 45, 3)
    buttons(count, f"button {LEFT} 1")
    locked()
    ask(pointer, "button", LEFT, 0)
    ask(pointer, "frame")
    buttons(count, f"button {LEFT} 1")
    # Nor does a window it was dragging keep the pointer.
    ui.inject("k", KEY_SUPER, 1)
    ask(pointer, "button", LEFT, 1)
    ask(pointer, "move", 5, 5)
    locked()
    ui.inject("k", KEY_SUPER, 0)
    ask(pointer, "button", LEFT, 0)
    ask(pointer, "to", 3, 1, 4, 2)
    count = seen()
    ask(pointer, "button", LEFT, 1)
    ask(pointer, "button", LEFT, 0)
    ask(pointer, "wheel", 30, 2)
    buttons(count, f"button {LEFT} 1", f"button {LEFT} 0", "axis 30.000")
    quit(pointer)
    for device in (MOUSE, TOUCHPAD, TOUCHSCREEN):
        ui.inject("a", device)
    wait(lambda: len(clint.state()["touchscreens"]) == 1, "devices are back")

    # Made for a display, it does nothing without that one, also when another
    # takes its place or it is made for one that is gone.
    pointer, second = remote("NATIVE-1"), remote("NATIVE-2")
    ask(pointer, "to", 3, 1, 4, 2)
    monitor.sendall(b"1")
    wait(lambda: len(clint.state()["outputs"]) == 1, "unplugged")
    time.sleep(.3)
    ask(pointer, "to", 3, 1, 4, 2)

    def nothing(description):
        ask(pointer, "to", 3, 1, 4, 2)  # a new display moves the pointer
        moved = seen()
        ask(second, "to", 1, 1, 2, 2)
        ask(second, "button", LEFT, 1)
        ask(second, "button", LEFT, 0)
        ask(second, "wheel", 15, 1)
        buttons(moved)
        assert not any(line.startswith(("motion", "enter")) for line in window.events[moved:]), (description, window.events[moved:])
        # The pointer is where it was.
        ask(pointer, "move", 1, 0)
        assert place(window.expect("motion")) == [x + 1, y], (description, window.events[moved:])
        ask(pointer, "move", -1, 0)
        assert place(window.expect("motion")) == [x, y]
    nothing("its display is gone")
    ask(second, "create", "NATIVE-2")
    nothing("made for a display that is gone")
    monitor.sendall(b"2")
    wait(lambda: len(clint.state()["outputs"]) == 2, "back")
    time.sleep(.3)
    nothing("another display in its place")
    quit(second)
    second = remote("NATIVE-2")
    ask(second, "to", 1, 1, 2, 2)
    count = seen()
    ask(pointer, "to", 3, 1, 4, 2)
    window.drain()
    assert place(next(line for line in window.events[count:] if line.startswith("enter main"))) == [x, y], "it moved nothing"
    quit(second)
    quit(pointer)

    # A sandboxed app has no such thing.
    private = Path(env["XDG_RUNTIME_DIR"]) / "remote-sandbox"
    broker = launch([locker, "security-context", str(private), "org.rediwm.test", "org.example.Remote"], env=env)
    assert broker.stdout.readline().strip() == "listening"
    inside = launch([directory / "remote"], env=dict(env, WAYLAND_DISPLAY=str(private)))
    assert inside.communicate(timeout=5)[0].split("\n")[0] == "no manager"
    broker.stdin.write("exit\n")
    broker.stdin.flush()
    broker.wait(timeout=5)

    window.process.terminate()
    window.process.wait(timeout=5)
    ui.fills(1280)


def check_outside_typing(clint, ui, launch, env, locker, directory):
    """tests/outside_typing_client.c types into a window by its own layout,
    next to the real keyboard, but takes nothing from it."""
    directory.mkdir()
    shared = subprocess.check_output(["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip()
    sources = []
    for protocol, name in ((ROOT / "protocol/virtual-keyboard-unstable-v1.xml", "virtual-keyboard"),
                           (ROOT / "protocol/input-method-unstable-v2.xml", "input-method"),
                           (Path(shared) / "unstable/text-input/text-input-unstable-v3.xml", "text-input"),
                           (Path(shared) / "unstable/keyboard-shortcuts-inhibit/keyboard-shortcuts-inhibit-unstable-v1.xml", "shortcuts-inhibit"),
                           (Path(shared) / "stable/xdg-shell/xdg-shell.xml", "xdg-shell")):
        subprocess.run(["wayland-scanner", "client-header", protocol, directory / f"{name}-client-protocol.h"], check=True)
        subprocess.run(["wayland-scanner", "private-code", protocol, directory / f"{name}.c"], check=True)
        sources.append(directory / f"{name}.c")
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{directory}", ROOT / "tests/outside_typing_client.c", *sources,
                    "-lwayland-client", "-lxkbcommon", "-o", directory / "typing"], check=True)

    def outside():
        keyboard = Observer(launch([directory / "typing", "keyboard"], env=env))
        keyboard.expect("ok")
        return keyboard

    def ask(keyboard, line):
        keyboard.process.stdin.write(line + "\n")
        keyboard.process.stdin.flush()
        keyboard.expect("ok")

    def quit(keyboard):
        keyboard.process.stdin.close()
        assert keyboard.process.wait(timeout=5) == 0

    def keys(*wanted):
        """Exactly these, since the last time."""
        nonlocal seen
        time.sleep(.2)
        window.drain()
        events, seen = window.events[seen:], len(window.events)
        assert [line for line in events if line.startswith(("typed", "released"))] == list(wanted), events

    def stroke(text):
        return [f"{state} {letter}" for letter in text for state in ("typed", "released")]

    def locked(during=lambda: None):
        screen = launch([locker, "lock"], env=env)
        clint.next_change(locked=True)
        during()
        screen.stdin.write("unlock\n")
        screen.stdin.flush()
        assert screen.wait(timeout=5) == 0
        clint.next_change()
        window.expect("focus")

    window = Observer(launch([directory / "typing", "window"], env=env))
    seen = 0
    time.sleep(.5)
    ui.inject("p", 740, 100)  # its small picture, in the right half
    ui.inject("b", LEFT, 1)
    ui.inject("b", LEFT, 0)
    window.expect("focus")
    ui.key(KEY_A)
    keys(*stroke("a"))
    # Each has its own layout, in turns.
    keyboard, rival = outside(), outside()
    ask(keyboard, "Hey!")
    keys(*stroke("Hey!"))
    ui.key(KEY_A)
    keys(*stroke("a"))
    ask(keyboard, "zZ9")
    ask(rival, "one")
    ask(keyboard, "two")
    keys(*stroke("zZ9onetwo"))
    # Shortcuts and menus follow it like the real one: another workspace and
    # back, then Start with a search, which the window does not see.
    ask(keyboard, "@super 2")
    window.expect("blur")
    wait(lambda: clint.state()["active_workspace"] == 2, "the other workspace")
    ask(keyboard, "@super 1")
    window.expect("focus")
    ask(keyboard, "@super space")
    window.expect("blur")
    ask(keyboard, "calc")
    ui.key(KEY_A)  # both keyboards write into the same search
    time.sleep(.2)
    ask(keyboard, "@key Escape")  # clears the search
    window.drain()
    assert window.events[-1] != "focus"
    ask(keyboard, "@key Escape")
    window.expect("focus")
    # A tap of Super opens Start only from a real keyboard.
    ask(keyboard, "@key Super_L")
    ask(keyboard, "back")
    window.expect("typed k")
    seen = len(window.events) - 1
    keys("typed k", "released k")

    # While one holds a key, the other waits, and releases nothing.
    ask(keyboard, "@down")
    ask(rival, "no")
    ask(rival, "@raw 1 0")
    keys("typed x")
    ask(keyboard, "@raw 1 1")
    ask(keyboard, "@raw 1 0")
    ask(keyboard, "@raw 1 0")
    keys("released x")
    # A real key that is down stays the user's.
    ui.inject("k", KEY_A, 1)
    window.expect("typed a")
    ask(keyboard, "no")
    ask(keyboard, "@mods 1 0 0 0")
    ui.inject("k", KEY_A, 0)
    window.expect("released a")
    keys(*stroke("a"))
    ask(keyboard, "@raw 1 1")  # the Shift of before is not kept
    ask(keyboard, "@raw 1 0")
    keys(*stroke("n"))
    # And a real key ends what is held from outside, with its Shift.
    ask(keyboard, "@mods 1 0 0 0")
    ask(keyboard, "@raw 1 1")
    ui.key(KEY_A)
    window.expect("released a")
    ask(keyboard, "@raw 1 0")
    keys("typed *", "released *", *stroke("a"))
    # Without its keyboard, a key does not stay down.
    ask(rival, "@down")
    quit(rival)
    ui.key(KEY_A)
    keys(*stroke("x"), *stroke("a"))
    # Nonsense goes to nobody, and leaves the layout in use alone.
    ask(keyboard, "ok")
    keys(*stroke("ok"))
    for line in ("@mods 0 0 0 5", "@mods 2147483648 0 0 0", "@raw 0 1", "@raw 5000 1", "@raw 1 9"):
        ask(keyboard, line)
    ask(keyboard, "@raw 1 1")
    ask(keyboard, "@raw 1 0")
    keys(*stroke("o"))
    layouts = window.events.count("layout")
    for line in ("@bad", "@short", "@pipe"):
        ask(keyboard, line)
        ask(keyboard, "@raw 1 1")
        ask(keyboard, "@raw 1 0")
    ui.key(KEY_A)
    keys(*stroke("a"))
    assert window.events.count("layout") == layouts + 1, "only the real one again"

    # The lock screen is for whoever sits there, and nothing from before or
    # during it counts afterwards.
    ask(keyboard, "k")
    def tries():
        ask(keyboard, "@mods 1 0 2 0")
        ask(keyboard, "@raw 1 1")
    ask(keyboard, "@mods 1 0 0 0")
    ask(keyboard, "@raw 1 1")
    keys(*stroke("k"), "typed *")
    locked(tries)
    ask(keyboard, "@raw 1 0")
    keys()
    ask(keyboard, "@raw 1 1")
    ask(keyboard, "@raw 1 0")
    ui.key(KEY_A)
    keys(*stroke("ka"))

    # An input method hears it by the layout of the moment, and hands the keys
    # on by its own virtual keyboard, which nobody else gets.
    method = Observer(launch([directory / "typing", "method"], env=env))
    method.expect("active")
    ask(keyboard, "hm")
    window.expect("released m")
    ui.key(KEY_A)
    keys(*stroke("hma"))
    for letter in "hma":
        assert method.expect("heard") == f"heard {letter}"
    method.process.terminate()
    method.process.wait(timeout=5)
    ask(keyboard, "h")
    keys(*stroke("h"))

    # Remote typing on a machine without a keyboard. It is no reason to wake
    # the keyboard of a locked screen.
    quit(keyboard)
    ui.inject("r", KEYBOARD)
    window.expect("blur")
    late = None
    def arrive():
        nonlocal late
        late = outside()
        ask(late, "secret")
    screen = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    arrive()
    screen.stdin.write("unlock\n")
    screen.stdin.flush()
    assert screen.wait(timeout=5) == 0
    clint.next_change()
    keys()
    ask(late, "far")
    keys(*stroke("far"))
    quit(late)
    window.expect("blur")
    ui.inject("a", KEYBOARD)
    window.expect("focus")
    ui.key(KEY_A)
    keys(*stroke("a"))

    # A sandboxed app has no such thing.
    private = Path(env["XDG_RUNTIME_DIR"]) / "typing-sandbox"
    broker = launch([locker, "security-context", str(private), "org.rediwm.test", "org.example.Typing"], env=env)
    assert broker.stdout.readline().strip() == "listening"
    inside = launch([directory / "typing", "keyboard"], env=dict(env, WAYLAND_DISPLAY=str(private)))
    assert inside.communicate(timeout=5)[0].split("\n")[0] == "no manager"
    broker.stdin.write("exit\n")
    broker.stdin.flush()
    broker.wait(timeout=5)

    if shutil.which("wtype"):
        subprocess.run(["wtype", "real tool, ok?"], env=env, check=True, timeout=5)
        keys(*stroke("real tool, ok?"))
    window.process.terminate()
    window.process.wait(timeout=5)
    ui.fills(1280)


def check_inhibited_shortcuts(clint, ui, launch, env, locker, typing):
    """A virtual machine's window gets the shell's shortcuts while it has the
    keyboard, but the user can always take them back."""
    def tell(window, order):
        window.process.stdin.write(order + "\n")
        window.process.stdin.flush()

    def real(code):
        ui.inject("k", KEY_SUPER, 1)
        ui.key(code)
        ui.inject("k", KEY_SUPER, 0)

    def away_and_back():
        """The shell has its shortcuts."""
        real(KEY_2)
        wait(lambda: clint.state()["active_workspace"] == 2, "the shell's shortcut")
        real(KEY_1)
        wait(lambda: clint.state()["active_workspace"] == 1, "and back")

    def start(environment=env):
        window = Observer(launch([typing, "window"], env=environment))
        window.expect("focus")
        ui.key(KEY_A)
        window.expect("released a")
        window.drain()
        window.events.clear()
        return window

    def workspace(number):
        assert clint.state()["active_workspace"] == number

    machine = start()
    tell(machine, "inhibit")
    machine.expect("shortcuts mine")
    machine.events.clear()
    # The real keyboard and one from outside, and a tap of Super.
    ui.inject("k", KEY_SUPER, 1)
    ui.key(KEY_2)
    ui.inject("k", KEY_SUPER, 0)
    time.sleep(.2)
    machine.drain()
    assert machine.events == ["typed ", "typed 2", "released 2", "released "], machine.events
    machine.events.clear()
    keyboard = Observer(launch([typing, "keyboard"], env=env))
    keyboard.expect("ok")
    def outside(line):
        keyboard.process.stdin.write(line + "\n")
        keyboard.process.stdin.flush()
        keyboard.expect("ok")
    outside("@super 2")
    ui.key(KEY_SUPER)
    time.sleep(.2)
    machine.drain()
    assert [line for line in machine.events if line != "layout"] == ["typed 2", "released 2", "typed ", "released "], machine.events
    machine.events.clear()
    workspace(1)

    # Two for one window are an error, which costs only that client.
    greedy = start()
    machine.expect("shortcuts lost")
    machine.events.clear()
    away_and_back()  # the machine asked, but this window did not
    tell(greedy, "inhibit")
    greedy.expect("shortcuts mine")
    tell(greedy, "inhibit")
    greedy.expect("error zwp_keyboard_shortcuts_inhibit_manager_v1 0")
    assert greedy.process.wait(timeout=5) == 0
    machine.expect("shortcuts mine")

    # Each window's own, by the keyboard focus. Taking them back lasts until
    # the focus leaves, and the key for it reaches nobody.
    rival = start()
    tell(rival, "inhibit")
    rival.expect("shortcuts mine")
    rival.events.clear()
    real(KEY_ESCAPE)
    rival.expect("shortcuts lost")
    time.sleep(.2)
    rival.drain()
    assert not any(line.endswith("\x1b") for line in rival.events), rival.events
    real(KEY_2)
    wait(lambda: clint.state()["active_workspace"] == 2, "the shell's shortcut")
    rival.events.clear()
    outside("@super 1")
    rival.expect("shortcuts mine")
    # From outside too, and another request of the client is a new one.
    outside("@super Escape")
    rival.expect("shortcuts lost")
    tell(rival, "drop")
    tell(rival, "inhibit")
    rival.expect("shortcuts mine")
    # A window that is gone has none, and the other one's come back.
    tell(rival, "hide")
    rival.expect("shortcuts lost")
    machine.expect("shortcuts mine")
    rival.process.terminate()
    rival.process.wait(timeout=5)

    # The lock screen has the keyboard for itself.
    screen = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    machine.expect("shortcuts lost")
    screen.stdin.write("unlock\n")
    screen.stdin.flush()
    assert screen.wait(timeout=5) == 0
    clint.next_change()
    machine.expect("shortcuts mine")
    machine.events.clear()
    outside("@super 2")
    machine.expect("released 2")
    workspace(1)
    # A client that ends while it has them leaves nothing behind.
    machine.process.kill()
    machine.process.wait(timeout=5)
    away_and_back()

    # As in Classic, a sandboxed virtual machine may ask as well.
    private = Path(env["XDG_RUNTIME_DIR"]) / "machine-sandbox"
    broker = launch([locker, "security-context", str(private), "org.rediwm.test", "org.example.Machine"], env=env)
    assert broker.stdout.readline().strip() == "listening"
    inside = start(dict(env, WAYLAND_DISPLAY=str(private)))
    tell(inside, "inhibit")
    inside.expect("shortcuts mine")
    inside.process.terminate()
    inside.process.wait(timeout=5)
    broker.stdin.write("exit\n")
    broker.stdin.flush()
    broker.wait(timeout=5)
    keyboard.process.stdin.close()
    assert keyboard.process.wait(timeout=5) == 0
    away_and_back()
    ui.fills(1280)


def check_recording(clint, ui):
    """While Settings records a shortcut, Clint's own go to it."""
    def switch(code):
        ui.inject("k", KEY_SUPER, 1)
        ui.key(code)
        ui.inject("k", KEY_SUPER, 0)

    says = lambda text: any(widget["label"] == text for widget in ui.tree()["widgets"])
    log = lambda event: ui.log.read_text(errors="replace").count(event)
    active, inactive = ".active()", ".inactive()"
    ui.page("shortcuts")
    ui.click("shortcut_search")
    for code in (46, 38, 24, 31, 18):  # close
        ui.key(code)
    # Once with Escape, which Settings takes, and once ended by Clint.
    for ending in ((), (KEY_SUPER,)):
        granted, ended = log(active), log(inactive)
        ui.click("shortcut_primary")
        wait(lambda: log(active) == granted + 1, "Settings got the shortcuts")
        switch(KEY_2)
        wait(lambda: says("Shortcut already in use. Try another."), "Settings recorded Super+2")
        assert clint.state()["active_workspace"] == 1, "Clint took the shortcut from the recorder"
        for code in ending:
            ui.inject("k", code, 1)
        ui.key(KEY_ESCAPE)
        for code in ending:
            ui.inject("k", code, 0)
        if ending:
            wait(lambda: log(inactive) == ended + 1, "Super+Escape took the shortcuts back")
            assert says("Cancel"), "Settings got the Escape too"
        else:
            wait(lambda: not says("Cancel"), "Escape ended the recording")
        switch(KEY_2)
        wait(lambda: clint.state()["active_workspace"] == 2, "Clint has its shortcuts back")
        switch(KEY_1)
        wait(lambda: clint.state()["active_workspace"] == 1, "first workspace")
        if ending:
            wait(lambda: not says("Cancel"), "losing the focus ended the recording")
    ui.page("displays")


def check_spawn(clint, root):
    made = root / "made by spawn"
    clint.ipc.request(raw_cmd={"version": 1, "id": 5, "command": "spawn", "params": {"argv": ["touch", str(made)]}})
    wait(made.exists, "the program ran, with its argument in one piece")
    assert "Err" in clint.ipc.send_raw(json.dumps({"version": 1, "id": 5, "command": "spawn", "params": {"argv": []}}))


def check_charge_limit(clint, ui, root):
    """The firmware gets the limit at login and from Settings, not more often."""
    limit = root / "power_supply/BAT0" / LIMIT
    firmware = lambda: int(limit.read_text() or 0)
    power = lambda: clint.state()["power"]
    assert firmware() == 90, "the saved limit at login"
    assert power()["battery"] and power()["charge_supported"] and power()["charge_writable"], power()
    ui.page("power")
    ui.choose("power_charge_limit", "80%")
    wait(lambda: firmware() == 80 and power()["charge_percent"] == 80, "80%, and Settings knows")
    assert clint.saved()["power"]["charge_limit"] == 80 and power()["message"] == ""
    # Another save does not ask again, and what another program set stays.
    limit.write_text("55\n")
    rate = clint.state()["key_repeat_rate"]
    clint.edit(f"key_repeat_rate = {rate}", f"key_repeat_rate = {rate + 1}")
    wait(lambda: clint.state()["key_repeat_rate"] == rate + 1, "file applied")
    clint.edit(f"key_repeat_rate = {rate + 1}", f"key_repeat_rate = {rate}")
    wait(lambda: clint.state()["key_repeat_rate"] == rate, "file applied")
    assert firmware() == 55
    limit.chmod(0o400)
    clint.edit("charge_limit = 80", "charge_limit = 70")
    wait(lambda: power()["message"] and not power()["charge_writable"], "the firmware cannot be told")
    assert power()["charge_percent"] == 55 and firmware() == 55
    limit.chmod(0o600)
    clint.edit("charge_limit = 70", "charge_limit = 0")
    wait(lambda: not power()["message"] and power()["charge_writable"], "nothing to tell it")
    assert firmware() == 55, "Off leaves the firmware alone"
    # A preview is not a decision: neither while it shows nor when it ends.
    base = clint.config.read_text()
    for leaves in (False, True):
        with IPCClient(clint.path) as other:
            text = base.replace("charge_limit = 0", "charge_limit = 60")
            rate = clint.state()["key_repeat_rate"]
            text = text.replace(f"key_repeat_rate = {rate}", f"key_repeat_rate = {rate + 7}")
            assert clint.ask({"preview": text}, other) is None
            wait(lambda: clint.state()["key_repeat_rate"] == rate + 7, "preview shown")
            if not leaves:
                assert clint.ask({"end_preview": {}}, other) is None
                wait(lambda: clint.state()["key_repeat_rate"] == rate, "preview ended")
        wait(lambda: clint.state()["key_repeat_rate"] == rate, "preview gone")
        assert firmware() == 55
    clint.edit("charge_limit = 0", "charge_limit = 60")
    wait(lambda: firmware() == 60, "saved")


def check_proxy(clint, ui, root):
    """Apps started from now on use the proxy that Settings stored."""
    made = root / "environment"
    script = ("import json, os, sys; open(sys.argv[1] + '.new', 'w').write(json.dumps(dict(os.environ))); "
              "os.rename(sys.argv[1] + '.new', sys.argv[1])")

    def started():
        made.unlink(missing_ok=True)
        clint.ipc.request(raw_cmd={"version": 1, "id": 5, "command": "spawn",
                                   "params": {"argv": [sys.executable, "-c", script, str(made)]}})
        wait(made.exists, "a new app")
        env = json.loads(made.read_text())
        return {name: value for name, value in env.items() if name.lower().endswith("_proxy")}

    inherited = {"HTTP_PROXY": INHERITED_PROXY}
    assert started() == inherited
    ui.page("network")
    ui.choose("proxy_mode", "Manual")
    ui.click("proxy_http_host")
    for code in (30, 52, 48):  # a.b
        ui.key(code)
    ui.click("proxy_http_port")
    for code in (4, 2, 3, 9):  # 3128
        ui.key(code)
    ui.click("proxy_apply")
    manual = {"http_proxy": "http://a.b:3128", "HTTP_PROXY": "http://a.b:3128"}
    wait(lambda: started() == manual, "the proxy in new apps")
    # A save makes a new environment, which has it too.
    rate = clint.state()["key_repeat_rate"]
    clint.edit(f"key_repeat_rate = {rate}", f"key_repeat_rate = {rate + 1}")
    wait(lambda: clint.state()["key_repeat_rate"] == rate + 1, "file applied")
    assert started() == manual
    clint.edit(f"key_repeat_rate = {rate + 1}", f"key_repeat_rate = {rate}")
    wait(lambda: clint.state()["key_repeat_rate"] == rate, "file applied")
    # A helper that fails says nothing about the proxy: the last one stays.
    broken = root / "proxy.json.broken"
    broken.touch()
    assert clint.ask({"proxy_changed": {}}) is None
    assert started() == manual
    ui.choose("proxy_mode", "Off")
    ui.click("proxy_apply")
    says = lambda text: any((widget.get("label") or "").startswith(text) for widget in ui.tree()["widgets"])
    wait(lambda: says("Could not save the proxy"), "Settings says that it is not saved")
    assert not says("Applied") and started() == manual
    broken.unlink()
    ui.click("proxy_apply")
    wait(lambda: says("Applied"), "saved")
    wait(lambda: started() == inherited, "no proxy but the one of the session")


def check_closing(clint, ui, root, again):
    """Closing right after two changes: both are stored in order, Clint hears of
    the last one, and the next window opens after that and shows it."""
    ui.page("network")
    ui.choose("proxy_mode", "Manual")
    wait(lambda: ui.settled() and ui.find("proxy_http_host"), "manual proxy")
    ui.click("proxy_apply")
    ui.click("proxy_http_host")
    ui.key(107)  # End
    ui.key(46)  # a.bc
    ui.click("proxy_apply")
    old = ui.process
    ui.inject("k", KEY_ALT, 1)
    ui.key(62)  # Alt+F4 closes the window
    ui.inject("k", KEY_ALT, 0)
    time.sleep(.3)
    assert old.poll() is None, "it did not stay to store them"
    ui = again()
    assert old.poll() is not None, "two Settings at once"
    made = root / "environment"
    script = "import os, sys; open(sys.argv[1] + '.new', 'w').write(os.environ.get('http_proxy', '')); os.rename(sys.argv[1] + '.new', sys.argv[1])"
    made.unlink(missing_ok=True)
    clint.ipc.request(raw_cmd={"version": 1, "id": 5, "command": "spawn", "params": {"argv": [sys.executable, "-c", script, str(made)]}})
    wait(made.exists, "a new app")
    assert made.read_text() == "http://a.bc:3128", made.read_text()
    ui.page("network")
    wait(lambda: ui.settled() and ui.find("proxy_mode"), "proxy page")
    assert ui.chosen("proxy_mode") == "Manual"
    return ui


def check_preview(clint):
    before = clint.config.read_text()
    with IPCClient(clint.path) as other:
        assert clint.ask({"preview": before.replace("key_repeat_rate = 33", "key_repeat_rate = 44")}, other) is None
        wait(lambda: clint.state()["key_repeat_rate"] == 44, "preview shown")
        assert clint.ask({"end_preview": {}}) is None, "someone else's preview"
        assert clint.state()["key_repeat_rate"] == 44
    wait(lambda: clint.state()["key_repeat_rate"] == 33, "preview gone with its client")
    assert clint.config.read_text() == before



def check_explicit_reload(clint, runtime):
    """The public command waits for the real config worker, not a queued read."""
    saved = clint.config.read_text()
    rate = clint.state()["key_repeat_rate"]
    line = f"key_repeat_rate = {rate}"
    assert saved.count(line) == 1

    def command(peer, request_id, name):
        peer.sock.sendall((json.dumps({"version": 1, "id": request_id, "command": name}) + "\n").encode())

    def read_event(events, accepts):
        while True:
            event = json.loads(events.reader.readline())["ConfigLoaded"]
            if accepts(event):
                return event

    with IPCClient(clint.path) as events, IPCClient(clint.path) as owner, IPCClient(clint.path) as request:
        status = request.get_config()
        assert status["config_path"] == str(clint.config)
        assert events.request(raw_cmd={"version": 1, "command": "event_stream",
                                       "params": {"events": ["config_loaded"]}}) == "Handled"
        assert "StateSnapshot" in json.loads(events.reader.readline())
        initial = json.loads(events.reader.readline())["ConfigLoaded"]
        assert initial["generation"] >= status["generation"] and not initial["failed"], initial

        # No disk save induces a watcher event here. Only the explicit reload
        # can replace this preview with the real settings.
        assert clint.ask({"preview": saved.replace(line, "key_repeat_rate = 77")}, owner) is None
        wait(lambda: clint.state()["key_repeat_rate"] == 77, "manual reload preview")
        with (runtime / "rediwm-config.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            try:
                command(request, "reload-config", "reload_config")
                command(request, "responsive", "version")
                reply = json.loads(request.reader.readline())
                assert reply["id"] == "responsive" and "Ok" in reply, reply
                assert clint.state()["key_repeat_rate"] == 77, "reload overtook disk read"
            finally:
                fcntl.flock(lock, fcntl.LOCK_UN)
        reply = json.loads(request.reader.readline())
        assert reply == {"id": "reload-config", "Ok": "Handled"}, reply
        assert clint.state()["key_repeat_rate"] == rate
        loaded = read_event(events, lambda e: e["generation"] > initial["generation"] and not e["failed"])
        applied = request.get_config()
        assert applied["generation"] >= loaded["generation"] and applied["last_reload_result"] == "ok", applied

        clint.write(saved + "\n[[outputs]]\nscale = = 3\n")
        failed = read_event(events, lambda e: e["failed"])
        assert failed["generation"] >= loaded["generation"], failed
        assert clint.state()["key_repeat_rate"] == rate
        assert request.reload_config() == "Handled"
        failed_again = json.loads(events.reader.readline())["ConfigLoaded"]
        assert failed_again["seq"] > failed["seq"] and failed_again["failed"], failed_again
        assert failed_again["generation"] == failed["generation"]
        bad = request.get_config()
        assert bad["last_reload_result"] == "failed" and bad["last_reload_error"] == failed_again["error_name"]
        clint.write(saved)
        assert request.reload_config() == "Handled"
        recovered = request.get_config()
        assert recovered["last_reload_result"] == "ok" and recovered.get("last_reload_error") is None
        assert recovered["generation"] > failed_again["generation"]
        assert clint.state()["key_repeat_rate"] == rate
    print("PASS: explicit config reload waits for disk completion, restores preview, reports failure and recovers")

def check_nonsense(clint, server):
    actions = [{kind: value} for kind in ("brightness", "bass", "treble", "balance") for value in (-1e30, 0, 1e30, "nan", None)]
    actions += [{"cursor_theme": {"xcursor": "../../etc", "hyprcursor": "x" * 5000}}, {"no_such_action": {}}, {}, None, 5, []]
    for action in actions:
        clint.ask(action)
    assert clint.ask({"cursor_theme": {"xcursor": "default", "hyprcursor": "a-theme"}}) == "Unsupported"
    for command in ("get_scene_tree", "quit", "get_input_state"):
        reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": 3, "command": command}))
        assert "Err" in reply, (command, reply)
    # Shell state is now a real read-only query, even outside the private
    # simulated-input capability. Check the actual visible taskbar instead
    # of treating the implemented command as unsupported.
    reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": 3, "command": "get_shell_state"}))
    assert reply["id"] == 3 and "ShellState" in reply["Ok"], reply
    bars = reply["Ok"]["ShellState"]["taskbars"]
    assert any(bar["output"] == "NATIVE-1" and bar["box"]["width"] > 0 and
               bar["box"]["height"] > 0 for bar in bars), bars
    for data in (b"\n", b"{}\n", b"[]\n", b"\xff\xfe\n", b"{\"version\":2}\n", b"x" * 70000):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.connect(str(clint.path))
            try:
                sock.sendall(data)
            except OSError:
                pass
    assert clint.path.stat().st_mode & 0o077 == 0, "only the user may talk to it"
    extra = []
    try:
        for _ in range(40):
            extra.append(IPCClient(clint.path))
            try:
                extra[-1].connect()
            except OSError:
                time.sleep(.02)  # more at once than its backlog holds
        assert clint.state()["outputs"]
    finally:
        for ipc in extra:
            ipc.close()
    assert server.poll() is None


def check_lock(clint, launch, env, locker):
    settings_id = next(window["id"] for window in clint.ipc.get_windows()
                       if window["app_id"] == "rediwm-settings")
    if MOTION_IPC:
        clint.ipc.key(KEY_ALT, True)
    if WINDOW_WAITS:
        pending(clint.ipc, "locked", {"window_mapped": {"app_id": "never.maps"}})
    process = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    if WINDOW_WAITS:
        reply = json.loads(clint.ipc.reader.readline())
        assert reply == {"id": "locked", "Err": "SessionLocked"}, reply
    before = clint.config.read_bytes()
    for request in ({"command": "windows"}, {"command": "focused_window"}, {"command": "get_settings_state"},
                    {"command": "get_shell_state"}, {"command": "get_config_status"}, {"command": "reload_config"},
                    {"command": "open_control_center", "params": {"page": "input"}},
                    {"command": "close_panel", "params": {"panel": "control_center"}},
                    {"command": "close_window", "params": {"id": settings_id}},
                    {"command": "close_window"},
                    {"command": "move_cursor", "params": {"x": 0, "y": 0}},
                    {"command": "screenshot", "params": {}},
                    {"command": "key", "params": {"keycode": KEY_ALT, "pressed": True}},
                    {"command": "settings_action", "params": {"action": {"output": {"output": "NATIVE-1", "scale": 2}}}},
                    {"command": "spawn", "params": {"argv": ["true"]}}):
        reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": 4, **request}))
        assert reply.get("Err") == "SessionLocked", reply
    assert clint.config.read_bytes() == before
    process.stdin.write("unlock\n")
    process.stdin.flush()
    clint.next_change()
    assert clint.output("NATIVE-1")["scale"] == 1
    assert settings_id in {window["id"] for window in clint.ipc.get_windows()}, "close under lock removed Settings"
    if MOTION_IPC:
        stale = clint.ipc.send_raw(json.dumps({"version": 1, "id": 42, "command": "key",
            "params": {"keycode": KEY_ALT, "pressed": False}}))
        assert stale == {"id": 42, "Err": "KeyNotHeld"}, stale
        clint.ipc.key_down_up(KEY_ALT)


def switches(process):
    status = Path(f"/proc/{process.pid}/status").read_text()
    return int(next(line.split()[1] for line in status.splitlines() if line.startswith("voluntary_ctxt_switches")))


def check_tearing(clint, ui, launch, env, client, displays, root):
    """Frames that do not wait: only for the game, by its wish and the user's,
    and never for one that changes the colors or the rate as well."""
    lines = []

    def read(stream):
        for line in stream:
            lines.append(line.split())

    def frame(command="frame"):
        """True if it waited for the refresh, by the driver and by the client."""
        shown, hurried = len(lines), displays.count("async")
        game.stdin.write(command + "\n")
        game.stdin.flush()
        wait(lambda: len(lines) > shown, command)
        waited = lines[-1][2] == "1"
        assert waited == (displays.count("async") == hurried), (command, lines[-1])
        return waited

    def frames(count=3):
        return [frame() for _ in range(count)]

    def flips(since=0):
        """What the first display was asked, without the slots and the colors."""
        return [action for action, value in displays.events[since:]
                if (action in ("queued", "async") and value > 10) or (action in ("gamma", "variable", "fixed") and value == 1)]

    def write(text):
        rate[0] += 1
        clint.write(text.replace(repeat, f"key_repeat_rate = {rate[0]}"))
        wait(lambda: clint.state()["key_repeat_rate"] == rate[0], "file applied")

    def refuse(error, count):
        (root / REFUSE_ASYNC).write_text(f"{error} {count} ")

    left = lambda file=REFUSE_ASYNC: int((root / file).read_text().split()[1])
    base = clint.config.read_text()
    repeat = next(line for line in base.splitlines() if line.startswith("key_repeat_rate"))
    rate = [clint.state()["key_repeat_rate"]]
    game = launch([client, "game"], env=env)
    threading.Thread(target=read, args=(game.stdout,), daemon=True).start()
    wait(lambda: lines, "the game's first frame")
    assert frame("async") and all(frames()), "tearing is off unless the user wants it"
    wait(lambda: "variable" in flips(), "a variable rate for the game")
    allowed = base.replace("[compositor]\n", "[compositor]\nallow_tearing = true\n", 1)
    assert allowed != base
    write(allowed)
    assert not any(frames()), "the game and the user want it"
    # Colors and the rate change with a frame that waits, and the next ones do not.
    since = len(displays.events)
    write(allowed + '\n[night_light]\nschedule = "always"\ntemperature = 3000\n')
    wait(lambda: "gamma" in flips(since), "warmer")
    assert not any(frames())
    since_rate = len(displays.events)
    assert clint.ask({"output": {"output": "NATIVE-1", "adaptive_sync": "off"}}) is None
    wait(lambda: frame() is not None and "fixed" in flips(since_rate), "a fixed rate")
    assert not any(frames())
    seen = flips(since)
    for change in ("gamma", "fixed"):
        assert seen[seen.index(change) + 1] == "queued" and "async" in seen[seen.index(change):], (change, seen)
    # The hint counts from the game's next commit on.
    assert frame("vsync") and all(frames()), "the game wants no tearing"
    assert not frame("async")
    # A refused frame waits like any other, and the next one asks again.
    refuse(errno.EINVAL, 2)
    assert frames(4) == [True, True, False, False]
    # Busy for the ordinary flip as well: it is offered again, not lost.
    refuse(errno.EBUSY, 1)
    (root / REFUSE_FLIP).write_text(f"{errno.EBUSY} 3 ")
    count = displays.count("flip-busy")
    assert frames(2) == [True, False] and displays.count("flip-busy") == count + 3
    # A long run of refusals: the driver is left alone for two seconds.
    refuse(errno.EINVAL, 1000)
    assert all(frames(34)) and left() == 970, left()
    (root / REFUSE_ASYNC).unlink()
    assert frame(), "asked too early"
    time.sleep(2.1)
    assert not frame(), "asked again"
    # Another window has the keyboard, while the game stays in sight.
    def other_window():
        hurried = displays.count("async")
        ui.inject("k", KEY_ALT, 1)
        ui.key(KEY_TAB)
        ui.inject("k", KEY_ALT, 0)
        time.sleep(.5)
        assert displays.count("async") == hurried, "the switcher's own frames did not wait"

    other_window()
    assert all(frames()), "the game lost the keyboard"
    other_window()
    assert not any(frames()), "the game has it back"
    frame("window")
    wait(lambda: all(frames()), "a window does not tear")
    game.stdin.write("exit\n")
    game.stdin.flush()
    assert game.wait(timeout=5) == 0
    clint.write(base)
    ui.fills(1280)
    wait(ui.takes_input, "Settings has the keyboard back")


def check_idle(server, displays):
    """With Settings open and subscribed, nothing wakes Clint or flips a page
    once the last change has settled. Any timer left behind fails this."""
    seen = []
    for _ in range(8):
        flips, woken = displays.count("queued", "async", "enabled"), switches(server)
        time.sleep(3)
        seen.append((displays.count("queued", "async", "enabled") - flips, switches(server) - woken))
        if seen[-1] == (0, 0):
            return
    raise AssertionError(f"never idle; (flips, wakeups) per 3 s: {seen}")


def check(root, env, binary, server, displays, storage, source, commands, launch, locker, monitor):
    path = Path(env["XDG_RUNTIME_DIR"]) / "rediwm-native-kms.sock"
    wait(path.exists, "Clint's socket")
    for device in (KEYBOARD, MOUSE, TOUCHPAD, TOUCHSCREEN):
        source.sendall(struct.pack("=iii", ord("a"), device, 0))
    clint = Clint(path, Path(env["REDIWM_CONFIG"]))
    clint.hold = root / HOLD_SAVE
    wait(lambda: len(clint.state()["touchscreens"]) == 1, "devices")
    check_state(clint)
    check_empty_desktop(clint.ipc)
    if WINDOW_WAITS:
        ready = clint.ipc.wait_for("wallpaper_presented", timeout_ms=10000)
        assert ready["condition"] == "wallpaper_presented", ready
        if SCREENSHOT_IPC:
            from PIL import Image
            proof = root / "wallpaper-proof.png"
            clint.ipc.screenshot(str(proof), output="NATIVE-1")
            pixel = Image.open(proof).convert("RGB").getpixel((640, 400))
            assert pixel == (42, 83, 129), pixel
    if WINDOW_WAITS:
        with IPCClient(path) as abandoned:
            pending(abandoned, "gone", {"window_mapped": {"app_id": "rediwm-settings"}})
        pending(clint.ipc, "map", {"window_mapped": {"app_id": "rediwm-settings"}})
        pending(clint.ipc, 42, {"window_mapped": {}})
    command = [binary.parent / "rediwm-settings", "--page", "displays"]
    ui = Settings(path, source, launch, command, env)
    # The standalone app shares the real Network page with Classic, even
    # when no NetworkManager service is present in this fixture.
    ui.page("network")
    for card in ("network_overview", "wifi_card", "ethernet_card"):
        ui.widget(card)
    ui.page("displays")
    if WINDOW_WAITS:
        completed(clint.ipc, "map", "window_mapped")
        completed(clint.ipc, 42, "window_mapped")
        reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": "late", "command": "wait_for",
             "params": {"condition": {"window_mapped": {"app_id": "never.maps"}}, "timeout_ms": 20}}))
        assert reply == {"id": "late", "Err": "Timeout: window not mapped"}, reply
    # The same IPCClient calls as Classic, through the compositor's socket.
    assert clint.ipc.get_version() == "0.1.0"
    heads = clint.ipc.get_outputs()
    assert [(h["name"], h["x"], h["logical_width"]) for h in heads] == [
        ("NATIVE-1", 0, 1280), ("NATIVE-2", 1280, 1024)]
    assert [h["is_focused"] for h in heads] == [True, False]
    window = clint.ipc.get_focused_window()
    assert window["app_id"] == "rediwm-settings" and window["pid"] == ui.process.pid, window
    if WINDOW_WAITS:
        debug = clint.ipc.get_window_debug(window["id"])
        assert debug["id"] == window["id"] and debug["pid"] == ui.process.pid, debug
        assert debug["client_box"] == {key: window[key] for key in ("x", "y", "width", "height")}, debug
        assert debug["buffer_width"] > 0 and debug["buffer_height"] > 0 and debug["buffer_scale"] >= 1, debug
        assert debug["configure_serial"] > 0 and debug["ack_serial"] > 0, debug
        assert debug["source_box"]["width"] > 0 and debug["source_box"]["height"] > 0, debug
        assert debug["surface_colors"][0]["root"], debug
        assert "NATIVE-1" in debug["outputs"], debug
        assert clint.ipc.wait_for("window_geometry_settled", window_id=window["id"])["condition"] == "window_geometry_settled"
    if WINDOW_WAITS:
        assert clint.ipc.wait_for("window_focused", window_id=window["id"])["condition"] == "window_focused"
    with IPCClient(path) as other:
        assert window in other.get_windows()
        snapshot = other.get_state()
        assert window in snapshot["windows"] and snapshot["focused_window_id"] == window["id"]
        assert snapshot["session_id"] and snapshot["session_id"] == clint.ipc.get_state()["session_id"]
        assert [w["id"] for w in other.get_workspaces() if w["is_focused"]] == [window["workspace_id"]]
    if SCREENSHOT_IPC:
        check_private_screenshot(clint, root)
    if MOTION_IPC:
        invalid = clint.ipc.send_raw(json.dumps({"version": 1, "id": 100, "command": "move_cursor",
            "params": {"x": -1, "y": 0, "output": "NATIVE-1"}}))
        assert invalid == {"id": 100, "Err": "InvalidCoordinates: out of bounds"}, invalid
        # The existing real Settings scale-change acceptance now depends
        # on the private motion commands, not an additional fake mouse.
        ui.motion_client = clint.ipc
    if MOTION_IPC:
        ui.key_client = clint.ipc
    check_displays(clint, ui, displays)
    ui.key_client = None
    assert ui.motion_client is None
    if MOTION_IPC:
        check_private_keyboard(path, ui)
    check_output_requests(clint, displays)
    check_display_switch(clint, ui, monitor)
    check_save_failure(clint, displays)
    check_display_tool(clint, displays, launch, env, locker, monitor, root / "tool")
    record = check_pointers(clint, ui)
    check_pointer_requests(clint, ui, record)
    check_workspaces(clint, ui)
    check_outside_changes(clint, ui, displays)
    check_live_look(clint, ui, displays, storage)
    check_night_light(clint, ui, displays, server, commands, root)
    check_adaptive_sync(clint, ui, displays, server, commands, root)
    check_spawn(clint, root)
    check_charge_limit(clint, ui, root)
    check_proxy(clint, ui, root)
    check_preview(clint)
    check_explicit_reload(clint, Path(env["XDG_RUNTIME_DIR"]))
    check_preview_theme(clint, displays, storage)
    check_preview_race(clint, path.parent)
    check_preview_owner(clint, path.parent)
    check_dock(clint, ui, launch, env, root, locker, monitor)
    check_virtual_pointer(clint, ui, launch, env, locker, monitor, root / "remote")
    check_outside_typing(clint, ui, launch, env, locker, root / "typing")
    check_inhibited_shortcuts(clint, ui, launch, env, locker, root / "typing/typing")
    check_held_keys(clint, ui, commands)
    check_recording(clint, ui)
    check_lost_keyboard(clint, ui, path.parent)
    check_held_touch(clint, ui, path.parent)
    check_new_windows(clint, ui, launch, env, root)
    check_game_rate(clint, ui, displays, server, launch, env, root)
    check_nonsense(clint, server)
    check_tearing(clint, ui, launch, env, locker, displays, root)
    check_lock(clint, launch, env, locker)
    ui = check_closing(clint, ui, root, lambda: Settings(path, source, launch, command, env))
    window = wait(lambda: next((w for w in clint.ipc.get_windows() if w["app_id"] == "rediwm-settings" and w["pid"] == ui.process.pid), None), "reopened Settings identity")
    check_idle(server, displays)
    assert ui.settled(), "Settings is still there"
    if WINDOW_WAITS:
        # The actual simulated KMS controller must not manufacture a page
        # flip to satisfy an idle IPC observer. Then arrange real damage by
        # closing Settings while an independently correlated wait is pending.
        flips = displays.count("queued", "enabled")
        with IPCClient(path) as frame:
            reply = frame.send_raw(json.dumps({"version": 1, "id": "idle",
                "command": "wait_for_frame", "params": {"timeout_ms": 100}}))
            assert reply == {"id": "idle", "Err": "Timeout: frame presentation not received"}, reply
            assert displays.count("queued", "enabled") == flips, "idle frame wait scheduled a flip"
            frame.sock.sendall((json.dumps({"version": 1, "id": "present",
                "command": "wait_for_frame", "params": {"timeout_ms": 10000}}) + "\n").encode())
            reply = frame.send_raw('{"version":1,"id":"frame-barrier","command":"version"}')
            assert reply == {"id": "frame-barrier", "Ok": {"Version": "0.1.0"}}, reply
            pending(clint.ipc, "close", {"window_closed": {"id": window["id"]}})
            ui.process.terminate()
            ui.process.wait(timeout=6)
            completed(clint.ipc, "close", "window_closed")
            receipt = json.loads(frame.reader.readline())
            assert receipt["id"] == "present", receipt
            presentation = receipt["Ok"]["WaitForFrame"]
            assert presentation["output"] in ("NATIVE-1", "NATIVE-2"), receipt
            assert presentation["frame_seq"] > 0 and displays.count("queued", "enabled") > flips, receipt
    else:
        ui.process.terminate()
        ui.process.wait(timeout=6)
    wait(lambda: all(w["id"] != window["id"] for w in clint.ipc.get_windows()), "Settings unmap")
    assert (clint.ipc.get_focused_window() or {}).get("id") != window["id"]
    server.terminate()
    assert server.wait(timeout=6) == 0
    # Whoever comes next does not inherit our colors.
    events = displays.events
    for controller in (0, 1):
        at = max(i for i, event in enumerate(events) if event == ("gamma", controller))
        assert [value for _, value in events[at + 1:at + 4]] == [65535] * 3 and ("released", 0) in events[at:], "tinted"
    assert not path.exists(), "the socket outlived its compositor"
    assert displays.events[-1] == ("released", 0), displays.events[-4:]


REFUSED = """[[outputs]]
name = "NATIVE-1"
width = 800
height = 600
refresh_mhz = 60000
scale = 1.25
"""


class Refusals:
    """What the simulated driver refuses from now on: (display, width, clock)."""

    def __init__(self, env):
        self.path = Path(env["REDIWM_TEST_REFUSED"])

    def set(self, *modes):
        fresh = self.path.with_name("refused.new")
        fresh.write_text("".join(f"{display}:{width}:{clock}\n" for display, width, clock in modes))
        fresh.replace(self.path)


def prepare_refused(directory, env, scenario):
    prepare(directory, env)
    env["REDIWM_TEST_REFUSED"] = str(directory / f"{scenario}.modes")
    second = [(1, 1024, 57600), (1, 640, 28800)]
    first = [(0, 1280, 72000), (0, 1280, 90000), (0, 1024, 57600), (0, 800, 36000)]
    Refusals(env).set(*{"refused-login": first[3:], "refused-display": second, "refused-all": first + second, "refused-disabled": [], "refused-last": []}[scenario])
    if scenario == "refused-login":
        config = Path(env["REDIWM_CONFIG"])
        config.write_text(config.read_text() + REFUSED)
    if scenario in ("refused-disabled", "refused-last"):
        config = Path(env["REDIWM_CONFIG"])
        off = "NATIVE-2" if scenario == "refused-disabled" else "NATIVE-1"
        config.write_text(config.read_text() + f'[[outputs]]\nname = "{off}"\nenabled = false\n')


def check_refused(env, binary, server, control, source, commands, monitor, launch, scenario):
    """A display that does not take its saved mode costs neither the login nor the session."""
    displays = Displays(control)
    displays.start()
    path = Path(env["XDG_RUNTIME_DIR"]) / "rediwm-native-kms.sock"
    wait(path.exists, "Clint's socket")
    clint = Clint(path, Path(env["REDIWM_CONFIG"]))
    for device in (KEYBOARD, MOUSE):
        source.sendall(struct.pack("=iii", ord("a"), device, 0))
    wait(lambda: clint.state()["pointers"], "devices")
    refusals = Refusals(env)
    before = clint.config.read_bytes()
    mode = lambda name="NATIVE-1": tuple(clint.output(name)[key] for key in ("enabled", "width", "height", "refresh_mhz"))
    refused = lambda: displays.count("refused")

    def pause():
        commands.sendall(b"d")
        assert commands.recv(32) == b"paused"

    if scenario == "refused-login":
        # The display's own mode, with the rest of its saved settings.
        assert mode() == (True, 1280, 800, 60000) and mode("NATIVE-2") == (True, 1024, 768, 60000), (mode(), mode("NATIVE-2"))
        assert clint.output("NATIVE-1")["scale"] == 1.25
        assert refused() == 1
        # The session comes back from another one without asking again.
        pause()
        commands.sendall(b"e")
        wait(lambda: clint.output("NATIVE-1")["enabled"], "display after the return")
        assert mode() == (True, 1280, 800, 60000) and refused() == 1
        # Nor for a change of something else, which works.
        assert clint.ask({"output": {"output": "NATIVE-1", "scale": 1}}) is None
        assert clint.output("NATIVE-1")["scale"] == 1 and mode()[1] == 1280 and refused() == 1
        assert clint.saved()["outputs"][0]["width"] == 800, "the saved mode is the user's"
        # Asked for by name, the answer is honest.
        saved = clint.config.read_bytes()
        count = refused()
        assert clint.ask({"output": {"output": "NATIVE-1", "width": 800, "height": 600, "refresh_mhz": 60000}}) == "RejectedMode"
        assert clint.config.read_bytes() == saved and mode() == (True, 1280, 800, 60000)
        # The known bad mode may be rejected from the refusal cache without
        # a new ioctl. If the driver was called, its event precedes the next
        # successful 75 Hz modeset on the ordered fixture socket.
        assert clint.ask({"output": {"output": "NATIVE-1", "width": 1280, "height": 800, "refresh_mhz": 75000}}) is None
        assert mode()[3] == 75000
        wait(lambda: ("refused-login-clock", 90000) in displays.events,
             "driver observed successful 75 Hz modeset")
        assert refused() in (count, count + 1), displays.events[-12:]

        # The mode in use stops working while another session is in front.
        ui = Settings(path, source, launch, [binary.parent / "rediwm-settings", "--page", "displays"], env)
        saved = clint.config.read_bytes()
        refusals.set((0, 800, 36000), (0, 1280, 90000))
        pause()
        away = len(displays.events)
        commands.sendall(b"e")
        wait(lambda: mode() == (True, 1280, 800, 60000), "the same size at a calmer rate")
        # The reader runs separately from the IPC observer. Qualify the
        # first connector's actual failed mode and successful fallback,
        # not how many CRTC assignments the recovery algorithm attempted.
        wait(lambda: ("refused-login-clock", 72000) in displays.events[away:],
             "driver observed successful 60 Hz fallback after return")
        recovery = displays.events[away:]
        fallback = recovery.index(("refused-login-clock", 72000))
        attempts = recovery[:fallback]
        rejected = [clock for name, clock in attempts if name == "refused-login-rejected-clock"]
        assert 90000 in rejected and all(clock in (36000, 90000) for clock in rejected), attempts
        assert sum(name == "refused" for name, _ in attempts) == len(rejected), attempts
        assert clint.config.read_bytes() == saved
        ui.fills(1280)

        # A refused change, and then the mode from before it is refused too.
        refusals.set()
        assert clint.ask({"output": {"output": "NATIVE-1", "width": 1024, "height": 768, "refresh_mhz": 60000}}) is None
        assert clint.ask({"output": {"output": "NATIVE-1", "width": 1280, "height": 800, "refresh_mhz": 75000}}) is None
        assert mode()[3] == 75000, "tried again after other settings"
        saved = clint.config.read_bytes()
        refusals.set((0, 800, 36000), (0, 1280, 90000))
        assert clint.ask({"output": {"output": "NATIVE-1", "width": 800, "height": 600, "refresh_mhz": 60000}}) == "RejectedMode"
        assert mode() == (True, 1280, 800, 60000) and clint.config.read_bytes() == saved
        ui.fills(1280)
        assert ui.process.poll() is None, "the app is still there"
    elif scenario == "refused-disabled":
        # Switched off by the user, and lit by the greeter. One modeset, for the
        # display that is on.
        assert mode() == (True, 1280, 800, 60000) and not mode("NATIVE-2")[0]
        assert displays.count("enabled") == 1 and ("disabled", 0) in displays.events and refused() == 0, displays.events
        pause()
        away = len(displays.events)
        commands.sendall(b"e")
        wait(lambda: mode()[0], "the display that is on")
        assert ("disabled", 0) in displays.events[away:] and not mode("NATIVE-2")[0]
        assert clint.config.read_bytes() == before
        assert clint.ask({"output": {"output": "NATIVE-2", "enabled": True}}) is None
        assert mode("NATIVE-2") == (True, 1024, 768, 60000)
    elif scenario == "refused-last":
        # The first one is off in the settings, as beside a monitor. It goes on
        # when the other one is unplugged, and off again when that is back.
        for _ in range(2):
            assert not mode()[0] and mode("NATIVE-2") == (True, 1024, 768, 60000)
            monitor.sendall(b"1")
            wait(lambda: len(clint.state()["outputs"]) == 1 and mode() == (True, 1280, 800, 60000), "the last display")
            monitor.sendall(b"2")
            wait(lambda: len(clint.state()["outputs"]) == 2 and not mode()[0], "back to the settings")
        assert clint.config.read_bytes() == before and refused() == 0
    else:
        # The second display takes nothing: it stays off, without the picture
        # of the session before, and the first one works.
        assert mode() == (True, 1280, 800, 60000) and not mode("NATIVE-2")[0]
        # Only the first controller can drive the second display.
        assert refused() == 2 and ("disabled", 0) in displays.events, displays.events
        assert clint.config.read_bytes() == before
        assert clint.ask({"output": {"output": "NATIVE-2", "enabled": True}}) == "RejectedMode"
        # Another session lights it. The first display comes back anyway, and
        # that session's picture does not stay on the second one.
        pause()
        away = len(displays.events)
        commands.sendall(b"e")
        wait(lambda: mode() == (True, 1280, 800, 60000), "the display that works")
        assert not mode("NATIVE-2")[0] and refused() == 2
        assert ("disabled", 0) in displays.events[away:], displays.events[away:]
        # A new cable: plugging it in again is a new start.
        refusals.set()
        monitor.sendall(b"1")
        wait(lambda: len(clint.state()["outputs"]) == 1, "unplugged")
        monitor.sendall(b"2")
        wait(lambda: len(clint.state()["outputs"]) == 2 and mode("NATIVE-2") == (True, 1024, 768, 60000), "second display")
    assert server.poll() is None
    server.terminate()
    assert server.wait(timeout=6) == 0
    assert displays.events[-1] == ("released", 0), displays.events[-4:]


def check_seat(env, server, control, source, commands, monitor):
    """The card goes to another session before Clint is told, or without a word."""
    displays = Displays(control)
    displays.start()
    path = Path(env["XDG_RUNTIME_DIR"]) / "rediwm-native-kms.sock"
    wait(path.exists, "Clint's socket")
    clint = Clint(path, Path(env["REDIWM_CONFIG"]))
    def plug():
        for device in (KEYBOARD, MOUSE):
            source.sendall(struct.pack("=iii", ord("a"), device, 0))
        wait(lambda: clint.state()["pointers"], "devices")

    plug()
    rate = lambda: clint.output("NATIVE-1")["refresh_mhz"]
    faster = {"output": {"output": "NATIVE-1", "width": 1280, "height": 800, "refresh_mhz": 75000}}

    def draw():
        """A frame that the card refuses: Clint finds out by itself."""
        before = displays.count("denied")
        for x in (300, 340):
            source.sendall(struct.pack("=iii", ord("p"), x, 300))
        wait(lambda: displays.count("denied") > before, "a refused frame")

    def told():
        commands.sendall(b"d")
        assert commands.recv(32) == b"paused"

    def back(count=2):
        lit = displays.count("enabled")
        commands.sendall(b"e")
        wait(lambda: displays.count("enabled") >= lit + count and len(clint.state()["outputs"]) == count, "back")

    wait(lambda: rate() == 60000, "first frame")
    # Before a frame was refused, and after: nothing is applied or saved.
    saved = clint.config.read_bytes()
    for notice in (lambda: time.sleep(.1), draw):
        commands.sendall(b"r")
        notice()
        for change in (faster, {"output": {"output": "NATIVE-1", "scale": 1.25}}):
            reply = clint.ask(change)
            assert reply == "OutputUnavailable", (change, reply)
        assert clint.config.read_bytes() == saved
        # A display is unplugged meanwhile. That can wait, too.
        monitor.sendall(b"1")
        time.sleep(.3)
        assert server.poll() is None and len(clint.state()["outputs"]) == 2
        told()
        back(1)
        monitor.sendall(b"2")
        wait(lambda: len(clint.state()["outputs"]) == 2, "both displays")
        assert rate() == 60000 and clint.config.read_bytes() == saved
    # Back, but away again before the card is open, twice.
    told()
    for _ in range(2):
        lit = displays.count("enabled")
        commands.sendall(b"x")
        time.sleep(.2)
        assert server.poll() is None and displays.count("enabled") == lit
        assert clint.ask(faster) == "Unavailable"
        told()
    back()
    # Nobody says why it is gone. Clint opens the card afresh, all of it.
    commands.sendall(b"r")
    draw()
    lit = displays.count("enabled")
    time.sleep(2)
    assert displays.count("enabled") == lit, "too early"
    wait(lambda: displays.count("enabled") == lit + 2, "the card taken back")
    frames = displays.count("queued")
    source.sendall(struct.pack("=iii", ord("p"), 500, 300))
    wait(lambda: displays.count("queued") > frames, "frames again")
    assert clint.ask(faster) is None and rate() == 75000
    # Nor does it come back: the session ends instead of staying dark.
    commands.sendall(b"R")
    draw()
    assert server.wait(timeout=8) == 1
