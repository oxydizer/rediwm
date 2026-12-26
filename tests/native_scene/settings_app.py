"""The real rediwm-settings against Clint, on simulated displays and pointers."""
import json
import os
from pathlib import Path
import socket
import struct
import sys
import threading
import time
import tomllib

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient

SEGMENT = 8 << 20  # one scanout slot, as in kms_fixture.c
PITCH = 1280 * 4 + 64
KEYBOARD, MOUSE, TOUCHPAD, TOUCHSCREEN = range(4)
LEFT = 0x110
KEY_DOWN, KEY_UP, KEY_ENTER, KEY_BACKSPACE = 108, 103, 28, 14
TITLEBAR = 32  # app_kit's, above the content that the widget tree describes
# Continues the harness's [input] section.
CONFIG = """pointer_speed = 0.25
key_repeat_rate = 30
[animations]
reduced_motion = "on"
"""


def prepare(directory, env):
    # Settings' own socket has a longer name. In a deep build directory it
    # would not fit into a socket address (108 bytes).
    runtime = directory.parent / "r"
    runtime.mkdir(mode=0o700, exist_ok=True)
    env["XDG_RUNTIME_DIR"] = str(runtime)
    config = Path(env["REDIWM_CONFIG"])
    text = config.read_text()
    assert text.startswith("[compositor]\n") and "\n[input]\n" in text, text
    # One window fills the display above the taskbar, so a widget's place in
    # the window is its place on the screen.
    text = text.replace("[compositor]\n", '[compositor]\ndesktop_mode = "tiling"\nwindow_gap = 0\n')
    config.write_text(text + CONFIG)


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
            if action == "queued":
                self.sequence += 1
                seconds, ns = divmod(time.monotonic_ns(), 1_000_000_000)
                try:
                    self.control.sendall(struct.pack("=IIII", self.sequence, seconds, ns // 1000, int(value) // 10))
                except OSError:
                    return
            self.events.append((action, int(value)))

    def count(self, *actions):
        return sum(action in actions for action, _ in self.events)


class Settings:
    """The Settings window: its widget tree, and real pointer and key events."""

    def __init__(self, path, source, launch, command, env):
        self.path = path.with_name("settings." + path.name)
        self.source = source
        self.process = launch(command, env=env)
        self.fills(1280)
        # Drawn is not mapped yet: until then a click goes to the desktop.
        wait(self.takes_input, "the window takes input", 30)

    def fills(self, width):
        """Settled at the size of the display, so its boxes are where they will stay."""
        wait(lambda: (self.settled() or {}).get("width") == width, f"Settings {width} wide", 30)

    def takes_input(self):
        self.click("settings_search")
        time.sleep(.1)
        return self.widget("settings_search")["is_focused"]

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
            self.inject("p", view["x"] + 6, TITLEBAR + view["y"] + view["height"] // 2)
            below = widget["box"]["y"] + widget["box"]["height"] - view["y"] - view["height"]
            distance = below if below > 0 else widget["box"]["y"] - view["y"]
            pixels = max(-200, min(200, distance + (12 if distance > 0 else -12)))
            self.inject("w", pixels, pixels * 8)
            wait(lambda: self.widget(name, role)["box"] != widget["box"], f"the page scrolled towards {name}")
        raise AssertionError(f"could not scroll to {name}")

    def point(self, name, role=None, fraction=.5):
        box = self.reveal(name, role)["box"]
        return round(box["x"] + box["width"] * fraction), TITLEBAR + round(box["y"] + box["height"] / 2)

    def click(self, name, role=None, fraction=.5):
        self.inject("p", *self.point(name, role, fraction))
        self.inject("b", LEFT, 1)
        self.inject("b", LEFT, 0)

    def key(self, code):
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


def check_displays(clint, ui, displays):
    """Mode, scale and position, chosen in Settings: hardware first, then the file."""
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


def check_output_requests(clint, displays):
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


def check_pointers(clint, ui):
    ui.page("input")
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
    assert clint.ask({"pointer_restore": mouse["id"]}) is None
    assert abs(values()["pointer_speed"] - record()["pointer_speed"]) < .001
    # Never under a held button.
    ui.inject("b", LEFT, 1)
    wait(lambda: clint.ask({"pointer": {"id": mouse["id"], "values": {"pointer_speed": 0}}}) == "Busy", "a held button refuses")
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
    ui.click("desktop_mode", fraction=5 / 8)
    wait(lambda: clint.state()["workspaces"]["active"], "Tiling from the page")
    assert clint.state()["temporary_mode"] is None
    wait(ui.settled, "Desktop page")
    # The active workspace, floating for now: only Clint knows, nothing is saved.
    before = clint.config.read_bytes()
    ui.choose("workspace_layout", "Floating")
    wait(lambda: clint.state()["workspaces"]["items"][0]["layout"] == "floating", "layout from the page")
    ui.choose("workspace_layout", "Automatic")
    wait(lambda: clint.state()["workspaces"]["items"][0]["layout"] == "split", "back to split")
    assert clint.ask({"workspace_layout": {"workspace": 2, "layout": "floating"}}) is None
    assert clint.state()["workspaces"]["items"][1]["layout"] == "floating"
    assert clint.state()["workspaces"]["items"][0]["layout"] == "split"
    assert clint.ask({"workspace_layout": {"workspace": 2, "layout": None}}) is None
    assert clint.state()["workspaces"]["items"][1]["layout"] == "split"
    assert clint.ask({"workspace_layout": {"workspace": 1, "layout": "scrolling"}}) == "Unsupported"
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
    for action in ({"desktop_mode": "scrolling"}, {"desktop_mode": "canvas"}, {"toggle_panorama": {}},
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
    slot = next(value for action, value in reversed(displays.events) if action in ("queued", "enabled") and value > 10) % 10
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


def check_spawn(clint, root):
    made = root / "made by spawn"
    clint.ipc.request(raw_cmd={"version": 1, "id": 5, "command": "spawn", "params": {"argv": ["touch", str(made)]}})
    wait(made.exists, "the program ran, with its argument in one piece")
    assert "Err" in clint.ipc.send_raw(json.dumps({"version": 1, "id": 5, "command": "spawn", "params": {"argv": []}}))


def check_preview(clint):
    before = clint.config.read_text()
    with IPCClient(clint.path) as other:
        assert clint.ask({"preview": before.replace("key_repeat_rate = 33", "key_repeat_rate = 44")}, other) is None
        wait(lambda: clint.state()["key_repeat_rate"] == 44, "preview shown")
        assert clint.ask({"end_preview": {}}) is None, "someone else's preview"
        assert clint.state()["key_repeat_rate"] == 44
    wait(lambda: clint.state()["key_repeat_rate"] == 33, "preview gone with its client")
    assert clint.config.read_text() == before


def check_nonsense(clint, server):
    actions = [{kind: value} for kind in ("brightness", "bass", "treble", "balance") for value in (-1e30, 0, 1e30, "nan", None)]
    actions += [{"cursor_theme": {"xcursor": "../../etc", "hyprcursor": "x" * 5000}}, {"no_such_action": {}}, {}, None, 5, []]
    for action in actions:
        clint.ask(action)
    assert clint.ask({"cursor_theme": {"xcursor": "default", "hyprcursor": "a-theme"}}) == "Unsupported"
    for command in ("windows", "outputs", "quit", "reload_config", "get_shell_state"):
        reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": 3, "command": command}))
        assert "Err" in reply, (command, reply)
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
    process = launch([locker, "lock"], env=env)
    clint.next_change(locked=True)
    before = clint.config.read_bytes()
    for request in ({"command": "get_settings_state"},
                    {"command": "settings_action", "params": {"action": {"output": {"output": "NATIVE-1", "scale": 2}}}},
                    {"command": "spawn", "params": {"argv": ["true"]}}):
        reply = clint.ipc.send_raw(json.dumps({"version": 1, "id": 4, **request}))
        assert reply.get("Err") == "SessionLocked", reply
    assert clint.config.read_bytes() == before
    process.stdin.write("unlock\n")
    process.stdin.flush()
    clint.next_change()
    assert clint.output("NATIVE-1")["scale"] == 1


def switches(process):
    status = Path(f"/proc/{process.pid}/status").read_text()
    return int(next(line.split()[1] for line in status.splitlines() if line.startswith("voluntary_ctxt_switches")))


def check_idle(server, displays):
    """With Settings open and subscribed, nothing wakes Clint or flips a page
    once the last change has settled. Any timer left behind fails this."""
    seen = []
    for _ in range(8):
        flips, woken = displays.count("queued", "enabled"), switches(server)
        time.sleep(3)
        seen.append((displays.count("queued", "enabled") - flips, switches(server) - woken))
        if seen[-1] == (0, 0):
            return
    raise AssertionError(f"never idle; (flips, wakeups) per 3 s: {seen}")


def check(root, env, binary, server, control, storage, source, launch, locker):
    displays = Displays(control)
    displays.start()
    path = Path(env["XDG_RUNTIME_DIR"]) / "rediwm-native-kms.sock"
    wait(path.exists, "Clint's socket")
    for device in (KEYBOARD, MOUSE, TOUCHPAD, TOUCHSCREEN):
        source.sendall(struct.pack("=iii", ord("a"), device, 0))
    clint = Clint(path, Path(env["REDIWM_CONFIG"]))
    wait(lambda: len(clint.state()["touchscreens"]) == 1, "devices")
    check_state(clint)
    ui = Settings(path, source, launch, [binary.parent / "rediwm-settings", "--page", "displays"], env)
    check_displays(clint, ui, displays)
    check_output_requests(clint, displays)
    check_save_failure(clint, displays)
    record = check_pointers(clint, ui)
    check_pointer_requests(clint, ui, record)
    check_workspaces(clint, ui)
    check_outside_changes(clint, ui, displays)
    check_live_look(clint, ui, displays, storage)
    check_spawn(clint, root)
    check_preview(clint)
    check_nonsense(clint, server)
    check_lock(clint, launch, env, locker)
    check_idle(server, displays)
    assert ui.settled(), "Settings is still there"
    server.terminate()
    assert server.wait(timeout=6) == 0
    assert not path.exists(), "the socket outlived its compositor"
    assert displays.events[-1] == ("released", 0), displays.events[-4:]
