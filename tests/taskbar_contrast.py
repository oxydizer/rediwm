#!/usr/bin/env python3
"""Adaptive taskbar contrast qualification (docs/plans/taskbar-adaptive-contrast.md).

Under Clear Air, adaptive controls (now the clock; later the tray, the start
logo, chip titles and the battery outline) are drawn black over light content
and white over dark, each control in one colour. This harness checks that
behaviour on a private headless compositor with deterministic backgrounds,
and asserts it on pixels read back from the composited buffer.

Backgrounds are solid wallpapers and solid static windows (zoom_client.c
REDIWM_TEST_FILL), whose luminance never reaches the extremes a black or
white glyph has:
  * light: 0xD8 gray (relative luminance 0.69, far above the 0.179 threshold);
  * dark: 0x28 gray (0.02, far below it).
So a pixel darker than 24 or brighter than 231 can only be glyph ink, and a
control's colour is read from which extreme its pixels reach (`polarity`).

Each scenario runs in its own session, under one or more profiles:
  scale1     one output at scale 1
  scale1.5   one output at fractional scale 1.5
  rotated    one output turned 90 degrees
  dual       two outputs side by side

Verdicts are PASS, FAIL or SKIP per profile and scenario. On FAIL, screenshots
of every output, the sampled control crops, the measurements and the
compositor log go to the artifacts directory. The exit status is 1 when
anything failed.

Headless runs check behaviour only, including that adaptive contrast adds no
idle frames to an equivalent baseline. They are not performance
measurements: GPU timing on physical outputs (the D5 checkpoint) runs
natively, reusing `Session` and `WORKLOADS` from this module.

Run after `zig build`. Needs cc, wayland-scanner and Pillow. Uses
REDIWM_TEST_RENDERER (default gles2). GLES2 and Vulkan use the same assertions.
Never touches the user's configuration or desktop: every XDG directory, HOME,
the config file and the D-Bus addresses are private to each session.

  python3 tests/taskbar_contrast.py                 # everything
  python3 tests/taskbar_contrast.py --list          # scenarios and profiles
  python3 tests/taskbar_contrast.py --profile scale1,dual --only light_dark
"""
from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import traceback
from contextlib import ExitStack
from dataclasses import dataclass, field
from typing import Callable, Dict, List, Optional, Tuple

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parent))
from desktop_zoom import build_client  # noqa: E402
from hardware_keys import private_audio  # noqa: E402
from ipc_client import IPCClient, spawn_compositor, stop_process  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]

LIGHT = 0xD8
DARK = 0x28
# Ink: pixels a glyph alone can produce over LIGHT/DARK backgrounds.
INK_DARK = 24
INK_BRIGHT = 231
# Ink pixels needed before a colour counts, and stray pixels of the other
# extreme tolerated (none expected; a couple guard against filtering seams).
MIN_INK = 12
STRAY_INK = 2
# Two renders of the same scene, one from partial damage and one from a full
# redraw, may differ by filtering rounding only.
REFERENCE_TOLERANCE = 2


class Skip(Exception):
    """The scenario does not apply here (reason in the message)."""


class Fail(AssertionError):
    """A qualification check failed."""


def check(condition: bool, message: str) -> None:
    if not condition:
        raise Fail(message)


def wait_until(predicate: Callable[[], object], what: str, timeout: float = 8.0, interval: float = 0.05):
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value:
            return value
        if time.monotonic() >= deadline:
            raise Fail(f"timed out waiting for {what}")
        time.sleep(interval)


# ---- Controls ------------------------------------------------------------
# A control the harness judges: its taskbar widget name and the batch that made
# it adaptive. D1-D4 add theirs here; every scenario takes each one in turn.

@dataclass(frozen=True)
class Control:
    name: str      # for verdicts and artifacts
    widget: str    # name in the taskbar widget tree
    batch: str     # the batch that made it adaptive
    # Whether it shows a semantic colour now (an alert), which it keeps.
    alert: Optional[Callable[["Session"], bool]] = None


def volume_muted(session: "Session") -> bool:
    try:
        return bool(session.ipc.query("get_audio_state").get("master_muted"))
    except Exception:
        return False  # no audio service: the item shows unmuted


CONTROLS: List[Control] = [
    Control("clock", "clock", "A3"),
    Control("desktop_mode", "desktop_mode", "D1"),
    Control("power", "power", "D1"),
    Control("volume", "tray/0", "D1", alert=volume_muted),
    Control("start", "start", "D2"),
]
# The taskbar items a session shows, so every control above has a place. The
# parser fail-closes on an incomplete list (every non-optional item must be
# named; optional ones may hide with `-` or follow hardware with `~`), and a
# rejected file discards the whole session configuration, so this list names
# every item: battery and the app tray without hardware to show them, Wi-Fi
# automatic (no adapter in a headless session), and the D1 controls visible.
# The clock is the rightmost item: the right section is laid out from the
# right edge, so removing a D1 item in tray_lifecycle frees space nothing
# slides into.
TASKBAR_ITEMS = ('["left:start","left:windows","right:tray","right:battery","~right:wifi",'
                 '"right:desktop_mode","right:volume","right:power","right:clock"]')
# tray_lifecycle removes the tray items by hiding each one; the list stays
# complete, or the reload would be rejected and nothing would change.
TRAY_ITEMS_HIDDEN = ('["left:start","left:windows","right:tray","right:battery","~right:wifi",'
                     '"-right:desktop_mode","-right:volume","-right:power","right:clock"]')


# ---- Pixels --------------------------------------------------------------

def luminance(pixel: Tuple[int, int, int]) -> float:
    r, g, b = pixel
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


@dataclass
class Sample:
    """Pixels of one control on one output (buffer orientation), straight RGB."""
    output: str
    width: int
    height: int
    pixels: List[Tuple[int, int, int]]

    def ink(self) -> Tuple[int, int]:
        dark = bright = 0
        for pixel in self.pixels:
            value = luminance(pixel)
            if value < INK_DARK:
                dark += 1
            elif value > INK_BRIGHT:
                bright += 1
        return dark, bright

    def polarity(self) -> str:
        """'black', 'white', 'mixed' (both colours at once) or 'none' (no ink)."""
        dark, bright = self.ink()
        if dark >= MIN_INK and bright <= STRAY_INK:
            return "black"
        if bright >= MIN_INK and dark <= STRAY_INK:
            return "white"
        if dark >= MIN_INK and bright >= MIN_INK:
            return "mixed"
        return "none"

    def unchanged(self, other: "Sample", tolerance: int = 16) -> int:
        """Pixels equal (within `tolerance`) in both samples of one scene over
        different backgrounds: fully covered ink in a colour of its own. The
        backgrounds differ by about 176 levels and adaptive ink by 255."""
        check(self.width == other.width and self.height == other.height, "samples of different sizes")
        return sum(max(abs(a[i] - b[i]) for i in range(3)) <= tolerance for a, b in zip(self.pixels, other.pixels))

    def max_difference(self, other: "Sample") -> int:
        check(self.width == other.width and self.height == other.height,
              f"cannot compare samples of {self.width}x{self.height} and {other.width}x{other.height}")
        return max((max(abs(a[i] - b[i]) for i in range(3)) for a, b in zip(self.pixels, other.pixels)), default=0)

    def image(self) -> Image.Image:
        image = Image.new("RGB", (self.width, self.height))
        image.putdata(self.pixels)
        return image


# wl_output transform numbers by IPC name; wlr_box_transform in Python.
TRANSFORMS = {"normal": 0, "90": 1, "180": 2, "270": 3,
              "flipped": 4, "flipped_90": 5, "flipped_180": 6, "flipped_270": 7}


def box_transform(box: Tuple[int, int, int, int], transform: int, width: int, height: int):
    x, y, w, h = box
    dw, dh = (w, h) if transform % 2 == 0 else (h, w)
    positions = {
        0: (x, y), 1: (height - y - h, x), 2: (width - x - w, height - y - h), 3: (y, width - x - w),
        4: (width - x - w, y), 5: (y, x), 6: (x, height - y - h), 7: (height - y - h, width - x - w),
    }
    nx, ny = positions[transform]
    return nx, ny, dw, dh


def half_up(value: float) -> int:
    return math.floor(value + 0.5)


def buffer_box(output: dict, box: dict) -> Tuple[int, int, int, int]:
    """A layout box in the output's buffer pixels, as the output pass's
    device_box() places it (snap, scale, then the inverse output transform)."""
    scale = output["scale"]
    lx, ly = box["x"] - output["x"], box["y"] - output["y"]
    x1, y1 = half_up(lx * scale), half_up(ly * scale)
    x2, y2 = half_up((lx + box["width"]) * scale), half_up((ly + box["height"]) * scale)
    transform = TRANSFORMS.get(output["transform"], 0)
    bw, bh = output["buffer_width"], output["buffer_height"]
    tw, th = (bh, bw) if transform % 2 else (bw, bh)
    inverse = {1: 3, 3: 1}.get(transform, transform)
    x, y, w, h = box_transform((x1, y1, x2 - x1, y2 - y1), inverse, tw, th)
    x0, y0 = max(0, x), max(0, y)
    return x0, y0, max(0, min(bw, x + w) - x0), max(0, min(bh, y + h) - y0)


# ---- Sessions --------------------------------------------------------------

@dataclass
class Profile:
    name: str
    scale: str = "1"
    outputs: int = 1
    transform: Optional[str] = None  # of HEADLESS-1


PROFILES: Dict[str, Profile] = {p.name: p for p in (
    Profile("scale1"),
    Profile("scale1.5", scale="1.5"),
    Profile("rotated", transform="90"),
    Profile("dual", outputs=2),
)}


@dataclass
class Options:
    """What a session's configuration asks for (written to its private config)."""
    material: str = "clear"            # taskbar preset
    popup_material: str = "clear"      # independent popup preset
    taskbar_material: bool = True
    auto_hide: bool = False
    animations: bool = False
    no_glass: bool = False
    items: str = TASKBAR_ITEMS
    # Start a private PipeWire (hardware_keys.private_audio) so the volume
    # item really mutes; without it the audio manager has no server to talk
    # to and a mute never lands.
    audio: bool = False
    start_logo: str = ""
    start_adaptive: bool = False


class Session:
    """A private headless compositor with deterministic backgrounds."""

    def __init__(self, run: "Run", profile: Profile, options: Options):
        self.run, self.profile, self.options = run, profile, options
        self.dir = Path(tempfile.mkdtemp(prefix="rediwm-taskbar-contrast-"))
        self.clients: List[subprocess.Popen] = []
        self.samples: Dict[str, Sample] = {}   # last sample per label, for diagnostics
        self.notes: Dict[str, object] = {}     # measurements, for diagnostics
        self.process = self.log = self.ipc = None
        self.display = None
        # The last `background` call, restored after every reload: a reload
        # re-reads the configuration file, which does not name the runtime
        # (persist=False) wallpaper, so the compositor would otherwise switch
        # back to the theme default and the scenario's assumptions with it.
        self.background_state: Optional[Tuple[int, str]] = None
        self.audio_error: Optional[str] = None  # why a requested audio service could not start
        self.audio_stack = ExitStack()

    # -- lifecycle
    def config_text(self) -> str:
        o = self.options
        lines = ["[compositor]", "xwayland = false", "inactive_dim = false",
                 "popup_material_enabled = true",
                 f"taskbar_material_enabled = {str(o.taskbar_material).lower()}",
                 f'popup_material = "{o.popup_material}"', "popup_material_animated = false",
                 f'taskbar_material = "{o.material}"',
                 f"taskbar_auto_hide = {str(o.auto_hide).lower()}",
                 f"taskbar_items = {o.items}",
                 "[desktop]", "enabled = false",
                 "[animations]", f"enabled = {str(o.animations).lower()}"]
        if o.animations:
            lines.append('reduced_motion = "off"')
        if self.profile.transform:
            lines += ["[[outputs]]", 'name = "HEADLESS-1"', f'transform = "{self.profile.transform}"']
        lines += ["[theme]", f"start_button_icon = {json.dumps(o.start_logo)}",
                  f"start_button_icon_adaptive = {str(o.start_adaptive).lower()}"]
        return "\n".join(lines) + "\n"

    def start(self) -> "Session":
        home = self.dir / "home"
        home.mkdir()
        env = {"HOME": str(home), "XDG_CONFIG_HOME": str(self.dir / "config"),
               "XDG_DATA_HOME": str(self.dir / "data"), "XDG_CACHE_HOME": str(self.dir / "cache"),
               "DBUS_SESSION_BUS_ADDRESS": "", "REDIWM_TEST_DECORATION": "client"}
        if self.options.no_glass:
            env["REDIWM_NO_GLASS"] = "1"
        if self.options.audio:
            try:
                audio_env, _ = self.audio_stack.enter_context(private_audio(self.dir))
                env.update({name: audio_env[name]
                            for name in ("PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER", "DBUS_SESSION_BUS_ADDRESS")})
            except Exception as error:
                self.audio_error = f"{type(error).__name__}: {error}"
        self.process, self.log = spawn_compositor(
            self.dir, scale=self.profile.scale, outputs=str(self.profile.outputs),
            config_content=self.config_text(), env_extra=env, binary=self.run.binary)
        self.ipc = IPCClient(self.dir, timeout=15).connect()
        self.assert_config_loaded()
        self.ipc.wait_for("wallpaper_presented", timeout_ms=15000)
        self.display = wait_until(lambda: next((p.name for p in self.dir.glob("wayland-*")
                                                if not p.name.endswith(".lock")), None), "the Wayland socket")
        self.renderer = self.ipc.get_runtime().get("renderer", "gles2")
        self.cursor_to_top(self.outputs()[0])
        self.background(LIGHT)
        return self

    def assert_config_loaded(self) -> None:
        """The private config must have taken hold. A file the parser rejects is
        silently replaced by the defaults (materials off, the default item
        list), which would fake every expectation in this harness, so a load
        or reload failure is a hard error naming the reason."""
        status = self.ipc.query("get_config_status")
        check(status.get("last_reload_result") == "ok",
              f"the session configuration was rejected ({status.get('config_path')}): "
              f"{status.get('last_reload_error')}; the compositor is running on defaults")

    def close(self) -> None:
        for client in self.clients:
            stop_process(client)
        self.audio_stack.close()
        if self.ipc:
            self.ipc.close()
        if self.process:
            stop_process(self.process)
        if self.log:
            self.log.close()

    def discard(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)

    # -- expectations
    @property
    def adaptive(self) -> bool:
        """Whether the active configuration should draw adaptive controls."""
        o = self.options
        return o.taskbar_material and o.material == "clear" and not o.no_glass

    # -- outputs and controls
    def outputs(self) -> List[dict]:
        return sorted((o for o in self.ipc.get_outputs() if o.get("enabled", True)), key=lambda o: o["name"])

    def output(self, name: str) -> dict:
        return next(o for o in self.outputs() if o["name"] == name)

    def cursor_to_top(self, output: dict) -> None:
        self.ipc.move_cursor(output["logical_width"] // 2, 40, output=output["name"])

    def control_box(self, output: dict, control: Control) -> Optional[dict]:
        """Its box on `output`, or None while it is not shown there."""
        # The widget tree describes the taskbar of the output under the cursor.
        self.cursor_to_top(output)
        widgets = self.ipc.get_widget_tree("taskbar")["widgets"]
        widget = next((w for w in widgets if w["name"] == control.widget), None)
        if widget is None or not widget.get("visible", True) or widget["global_box"]["width"] <= 0:
            return None
        return widget["global_box"]

    def shown(self, output: dict) -> List[Tuple[Control, dict]]:
        """The controls shown on `output` with their boxes. One not shown is
        noted; a scenario with none at all is skipped."""
        found = []
        for control in CONTROLS:
            box = self.control_box(output, control)
            if box is None:
                self.notes.setdefault("not shown", []).append(f"{control.name} on {output['name']}")
            else:
                found.append((control, box))
        if not found:
            raise Skip(f"no adaptive control is shown on {output['name']}")
        return found

    def adapts(self, control: Control) -> bool:
        """Whether `control` should be black or white now."""
        return self.adaptive and not (control.alert and control.alert(self))

    def sample(self, output: dict, box: dict, label: str) -> Sample:
        x, y, w, h = buffer_box(output, box)
        check(w > 0 and h > 0, f"{label}: box {box} lies outside {output['name']}")
        reply = self.ipc.sample_pixels(x, y, w, h, output=output["name"])
        pixels = [((p >> 16) & 255, (p >> 8) & 255, p & 255) for p in reply["pixels"]]
        sample = Sample(output["name"], w, h, pixels)
        self.samples[label] = sample
        return sample

    def control(self, output: dict, control: Control, label: str) -> Sample:
        box = self.control_box(output, control)
        check(box is not None, f"{control.name} is no longer shown on {output['name']}")
        return self.sample(output, box, f"{label}-{control.name}-{output['name']}")

    # -- scene
    def settle(self, frames: int = 2) -> None:
        for _ in range(frames):
            try:
                self.ipc.wait_for_frame(timeout_ms=250)
            except TimeoutError:
                break  # nothing to draw: already settled
        time.sleep(0.05)

    def background(self, gray: int, variant: str = "a") -> None:
        """A solid wallpaper. Two variants of one gray are distinct files with the
        same pixels: switching between them redraws every output whole."""
        self.background_state = (gray, variant)
        path = self.dir / f"wallpaper-{gray:02x}-{variant}.png"
        if not path.exists():
            Image.new("RGB", (64, 64), (gray, gray, gray)).save(path)
        self.ipc.action("set_wallpaper", {"path": str(path), "persist": False})
        wait_until(lambda: (self.ipc.query("get_wallpaper").get("displayed_path") or "") == str(path),
                   f"wallpaper {path.name}")
        self.settle()

    def full_redraw(self, gray: int) -> None:
        """Redraw every output whole, the scene otherwise unchanged."""
        current = (self.ipc.query("get_wallpaper").get("displayed_path") or "")
        self.background(gray, "b" if current.endswith("-a.png") else "a")

    def window(self, name: str, gray: int, decoration: str = "client") -> int:
        """A static solid window (it asks for no frames once shown). `decoration`
        "server" gives it the compositor's frame: the rounded shape, the shadow
        and a glass titlebar of its own, all below the taskbar in paint order."""
        env = dict(os.environ, XDG_RUNTIME_DIR=str(self.dir), WAYLAND_DISPLAY=self.display,
                   REDIWM_TEST_FILL=f"ff{gray:02x}{gray:02x}{gray:02x}", REDIWM_TEST_NO_CHILD="1",
                   REDIWM_TEST_DECORATION=decoration)
        self.clients.append(subprocess.Popen([str(self.run.client), "--app-id", f"taskbar.contrast.{name}",
                                              "--title", name], env=env,
                                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        window = wait_until(lambda: next((w for w in self.ipc.get_windows() if w.get("title") == name), None),
                            f"window {name}")
        return window["id"]

    def place(self, window_id: int, x: int, y: int, width: int, height: int) -> None:
        self.ipc.action("set_window_size", {"id": window_id, "width": width, "height": height})
        self.ipc.action("move_window_to", {"id": window_id, "x": x, "y": y})
        try:
            self.ipc.wait_for("window_geometry_settled", window_id=window_id, timeout_ms=3000)
        except TimeoutError:
            pass
        self.settle()

    def cover(self, window_id: int, output: dict, box: dict, left: float, right: float) -> None:
        """Place the window under the fraction [left, right) of `box`, reaching
        well above it and down to the output's bottom edge."""
        x1 = box["x"] + round(box["width"] * left)
        x2 = box["x"] + round(box["width"] * right)
        top = box["y"] - 160
        bottom = output["y"] + output["logical_height"]
        self.place(window_id, x1, top, max(1, x2 - x1), bottom - top)
        window = next(w for w in self.ipc.get_windows() if w["id"] == window_id)
        check(window["x"] <= x1 and window["x"] + window["width"] >= x2 and window["y"] <= box["y"],
              f"window {window_id} was not placed under the control: {window}")

    def park(self, window_id: int) -> None:
        """Out of the way: far from every taskbar."""
        output = self.outputs()[0]
        self.place(window_id, output["x"] + 20, output["y"] + 60, 120, 80)

    # -- reload
    def reconfigure(self, **changes) -> None:
        for key, value in changes.items():
            setattr(self.options, key, value)
        (self.dir / "rediwm-config.toml").write_text(self.config_text())
        self.ipc.reload_config()
        self.settle(3)
        self.assert_config_loaded()
        if self.background_state is not None:
            # The reload re-read a configuration that does not name the runtime
            # wallpaper; put the scenario's own background back before anyone
            # samples, or the theme default replaces it.
            self.background(*self.background_state)

    # -- performance counters (behavioural only; see the module docstring)
    def counters(self) -> Dict[str, int]:
        perf = self.ipc.get_perf()
        keys = ("output_commits", "output_skipped_commits", "glass_reblurs", "taskbar_paints",
                "taskbar_clock_paints", "taskbar_clock_frame_requests", "anim_frames_scheduled",
                "anim_wasted_wakeups")
        return {key: int(perf.get(key) or 0) for key in keys}

    def measure(self, workload: Callable[["Session", float], None], seconds: float) -> Dict[str, int]:
        self.ipc.reset_perf()
        workload(self, seconds)
        return self.counters()

    # -- diagnostics
    def diagnose(self, destination: Path) -> None:
        destination.mkdir(parents=True, exist_ok=True)
        try:
            for output in self.outputs():
                self.ipc.screenshot(str(destination / f"screen-{output['name']}.png"), output=output["name"])
        except Exception as error:  # diagnostics must not hide the failure
            (destination / "screenshot-error.txt").write_text(repr(error))
        for label, sample in self.samples.items():
            sample.image().save(destination / f"{label}.png")
        summary = {label: {"polarity": s.polarity(), "ink": s.ink(), "size": [s.width, s.height]}
                   for label, s in self.samples.items()}
        (destination / "samples.json").write_text(json.dumps(summary, indent=2))
        (destination / "notes.json").write_text(json.dumps(self.notes, indent=2, default=str))
        (destination / "config.toml").write_text(self.config_text())
        log = self.dir / "compositor.log"
        if log.exists():
            shutil.copy(log, destination / "compositor.log")


# ---- Workloads (shared with the native D5 measurements) -----------------------

def idle(session: Session, seconds: float) -> None:
    session.ipc.move_cursor(10, 10, output=session.outputs()[0]["name"])
    time.sleep(seconds)


def drag_across_bar(session: Session, seconds: float) -> None:
    """A dark window swept back and forth under the first output's bar."""
    output = session.outputs()[0]
    if "drag_window" not in session.notes:
        session.notes["drag_window"] = session.window("drag", DARK)
    window_id = session.notes["drag_window"]
    width = output["logical_width"]
    top = output["y"] + output["logical_height"] - 200
    end = time.monotonic() + seconds
    step = 0
    while time.monotonic() < end:
        x = output["x"] + (step * 37) % max(1, width - 240)
        session.ipc.action("move_window_to", {"id": window_id, "x": x, "y": top})
        session.settle(1)
        step += 1


def light_dark_swap(session: Session, seconds: float) -> None:
    end = time.monotonic() + seconds
    gray = DARK
    while time.monotonic() < end:
        session.background(gray)
        gray = LIGHT if gray == DARK else DARK


def reveal_cycles(session: Session, seconds: float) -> None:
    """Auto-hide only: leave and touch the bottom edge of the first output."""
    output = session.outputs()[0]
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        session.ipc.move_cursor(output["logical_width"] // 2, output["logical_height"] // 2, output=output["name"])
        time.sleep(0.6)
        session.ipc.move_cursor(output["logical_width"] // 2, output["logical_height"] - 1, output=output["name"])
        time.sleep(0.8)


WORKLOADS: Dict[str, Callable[[Session, float], None]] = {
    "idle": idle, "drag_across_bar": drag_across_bar,
    "light_dark_swap": light_dark_swap, "reveal_cycles": reveal_cycles,
}


# ---- Scenarios ---------------------------------------------------------------

@dataclass
class Scenario:
    name: str
    function: Callable[[Session], None]
    profiles: Tuple[str, ...]
    options: Callable[[], Options]
    description: str


SCENARIOS: Dict[str, Scenario] = {}


def scenario(profiles: Tuple[str, ...] = tuple(PROFILES), options: Callable[[], Options] = Options):
    def register(function: Callable[[Session], None]) -> Callable[[Session], None]:
        summary = " ".join((function.__doc__ or "").split("\n\n")[0].split())
        SCENARIOS[function.__name__] = Scenario(function.__name__, function, profiles, options, summary)
        return function
    return register


def expect_colour(session: Session, control: Control, sample: Sample, adaptive_expected: str, what: str) -> None:
    polarity = sample.polarity()
    if session.adapts(control):
        check(polarity == adaptive_expected, f"{what}: {polarity} (ink dark/bright {sample.ink()}), "
              f"expected {adaptive_expected}")
    else:
        check(polarity != "mixed", f"{what}: drawn in two colours at once (ink {sample.ink()})")


def expect_theme_colour(light: Sample, dark: Sample, what: str) -> None:
    """Without adaptation the control keeps its theme colour whatever lies below:
    its fully covered ink is the same over a light and a dark background."""
    same = light.unchanged(dark)
    check(same >= MIN_INK, f"{what}: only {same} pixels keep their colour between light and dark "
          f"backgrounds (polarity {light.polarity()} / {dark.polarity()}); the ink follows the background")


def expect_uniform(sample: Sample, what: str) -> None:
    check(sample.polarity() in ("black", "white"),
          f"{what}: {sample.polarity()} (ink dark/bright {sample.ink()}), expected one colour")


def same_minute(action: Callable[[], object]):
    """Run `action` within one wall-clock minute (the clock's text changes at
    minute boundaries), retrying once if a boundary passed."""
    for _ in range(2):
        before = time.localtime().tm_min
        result = action()
        if time.localtime().tm_min == before:
            return result
    raise Fail("a minute boundary passed twice during a comparison")


@scenario()
def light_dark(session: Session) -> None:
    """Black over a light background, white over a dark one, on every output."""
    for output in session.outputs():
        for control, _ in session.shown(output):
            where = f"{control.name} on {output['name']}"
            session.background(LIGHT)
            light = session.control(output, control, "light")
            expect_colour(session, control, light, "black", f"{where} over light")
            session.background(DARK)
            dark = session.control(output, control, "dark")
            expect_colour(session, control, dark, "white", f"{where} over dark")
            if not session.adapts(control):
                expect_theme_colour(light, dark, where)


def compare_with_full_redraw(session: Session, output: dict, box: dict, label: str, what: str) -> Sample:
    """Sample `box` as partial damage left it, then after a full redraw of the
    same scene; they must match. Returns the partial sample."""
    def pair():
        partial = session.sample(output, box, f"{label}-partial")
        session.full_redraw(LIGHT)
        full = session.sample(output, box, f"{label}-full")
        return partial, full
    partial, full = same_minute(pair)
    difference = partial.max_difference(full)
    session.notes[f"{what}: partial vs full"] = difference
    check(difference <= REFERENCE_TOLERANCE,
          f"{what}: the partially redrawn control differs from a full redraw by {difference} levels")
    return partial


def expect_one_colour(session: Session, control: Control, sample: Sample, what: str) -> None:
    if session.adapts(control):
        expect_uniform(sample, what)
    else:
        check(sample.polarity() != "mixed", f"{what}: two colours at once (ink {sample.ink()})")


@scenario()
def mixed(session: Session) -> None:
    """Half light, half dark below a control: one colour for all of it, equal
    to a full redraw of the same scene."""
    session.background(LIGHT)
    dark = session.window("mixed", DARK)
    for output in session.outputs():
        for control, box in session.shown(output):
            for left, right in ((0.5, 1.6), (-0.6, 0.5)):
                session.cover(dark, output, box, left, right)
                what = f"{control.name} on {output['name']}, dark under [{left}, {right})"
                partial = compare_with_full_redraw(session, output, box, f"mixed-{control.name}-{output['name']}", what)
                expect_one_colour(session, control, partial, what)
    session.park(dark)


@scenario(profiles=("scale1", "scale1.5", "rotated"))
def moving(session: Session) -> None:
    """A dark window crossing a control over a light background: one colour at
    every step, white while it covers the control, black before and after."""
    session.background(LIGHT)
    dark = session.window("moving", DARK)
    output = session.outputs()[0]
    for control, box in session.shown(output):
        seen = []
        steps = 14
        for step in range(steps + 1):
            # From fully left of the control to fully right of it.
            left = -1.4 + 2.8 * step / steps
            session.cover(dark, output, box, left, left + 1.4)
            sample = session.sample(output, box, f"moving-{step:02d}-{control.name}")
            expect_one_colour(session, control, sample, f"{control.name}, dark window at {left:+.2f} of its width")
            seen.append(sample.polarity())
        session.notes[f"moving {control.name}"] = seen
        if session.adapts(control):
            check(seen[0] == "black" and seen[-1] == "black", f"{control.name}: not black beside the window: {seen}")
            check("white" in seen, f"{control.name}: never turned white under the window: {seen}")
    session.park(dark)


@scenario(profiles=("scale1", "scale1.5"))
def partial_damage(session: Session) -> None:
    """Changes under part of the bar re-take the blur; each control stays one
    colour and equals a full redraw."""
    session.background(LIGHT)
    patch = session.window("patch", DARK)
    output = session.outputs()[0]
    for control, box in session.shown(output):
        bar_top = box["y"] - 8
        # A small dark patch under the bar, far to the left of every control,
        # then dark under the leftmost 70 % of this one.
        for name in ("far", "under"):
            if name == "far":
                session.place(patch, output["x"] + 24, bar_top - 30, 48,
                              output["y"] + output["logical_height"] - bar_top + 30)
            else:
                session.cover(patch, output, box, -0.4, 0.7)
            what = f"{control.name}, {name} damage"
            partial = compare_with_full_redraw(session, output, box, f"partial-{name}-{control.name}", what)
            expect_one_colour(session, control, partial, what)
            if name == "far" and session.adapts(control):
                check(partial.polarity() == "black", f"{what}: {partial.polarity()}, expected black")
    session.park(patch)


@scenario(profiles=("dual",))
def outputs_independent(session: Session) -> None:
    """Each output decides for its own bar: dark under one output's control
    leaves the other's black, and the decisions follow when swapped."""
    outputs = session.outputs()
    if len(outputs) < 2:
        raise Skip("needs two outputs")
    session.background(LIGHT)
    dark = session.window("independent", DARK)
    for covered, other in ((outputs[0], outputs[1]), (outputs[1], outputs[0])):
        for control, box in session.shown(covered):
            session.cover(dark, covered, box, -0.4, 1.4)
            under = session.control(covered, control, "covered")
            expect_colour(session, control, under, "white", f"{control.name} on {covered['name']} over dark")
            if session.control_box(other, control) is not None:
                beside = session.control(other, control, "uncovered")
                expect_colour(session, control, beside, "black", f"{control.name} on {other['name']} over light")
    session.park(dark)


def on_bar(session: Session, output: dict, box: dict) -> bool:
    hit = session.ipc.hit_test(box["x"] - output["x"] + 2, box["y"] - output["y"] + 2, output=output["name"])
    return hit.get("target_type") == "taskbar"


@scenario(profiles=("scale1", "scale1.5"),
          options=lambda: Options(auto_hide=True, animations=True))
def auto_hide_reveal(session: Session) -> None:
    """While the bar slides in and out, a control is never drawn in the wrong
    colour, and it is correct once shown."""
    output = session.outputs()[0]
    name = output["name"]
    middle = (output["logical_width"] // 2, output["logical_height"] // 2)
    edge = (output["logical_width"] // 2, output["logical_height"] - 1)
    for control, box in session.shown(output):
        for gray, expected, wrong in ((LIGHT, "black", "white"), (DARK, "white", "black")):
            session.background(gray)
            session.ipc.move_cursor(*middle, output=name)
            wait_until(lambda: not on_bar(session, output, box), "the bar to hide", timeout=6)
            session.ipc.move_cursor(*edge, output=name)
            seen = []
            deadline = time.monotonic() + 2.5
            while time.monotonic() < deadline:
                sample = session.sample(output, box, f"reveal-{gray:02x}-{len(seen):02d}-{control.name}")
                seen.append(sample.polarity())
                if session.adapts(control):
                    check(sample.polarity() not in (wrong, "mixed"),
                          f"{control.name}: drawn {sample.polarity()} during the reveal over {gray:#x}: {seen}")
                if on_bar(session, output, box) and len(seen) > 3:
                    break
            session.settle(3)
            shown = session.control(output, control, f"revealed-{gray:02x}")
            session.notes[f"reveal {control.name} over {gray:#x}"] = seen + [shown.polarity()]
            expect_colour(session, control, shown, expected, f"{control.name} after the reveal over {gray:#x}")
            # Hiding again: no ink is left behind where the bar was.
            session.ipc.move_cursor(*middle, output=name)
            wait_until(lambda: not on_bar(session, output, box), "the bar to hide again", timeout=6)
            session.settle(3)
            gone = session.sample(output, box, f"hidden-{gray:02x}-{control.name}")
            check(gone.polarity() == "none", f"{control.name}: ink left after hiding over {gray:#x}: {gone.ink()}")


def material_states(session: Session, control: Control, output: dict, label: str) -> Tuple[Sample, Sample]:
    session.background(LIGHT)
    light = session.control(output, control, f"{label}-light")
    session.background(DARK)
    dark = session.control(output, control, f"{label}-dark")
    return light, dark


@scenario(profiles=("scale1",))
def material_switching(session: Session) -> None:
    """Only the taskbar preset controls adaptation, including when popups use Smoke."""
    output = session.outputs()[0]
    steps = (("clear", "clear", True), ("clear", "smoke", True),
             ("frosted", "smoke", True), ("frosted", "clear", True),
             ("clear", "smoke", False), ("clear", "smoke", True))
    for material, popup, enabled in steps:
        session.reconfigure(material=material, popup_material=popup, taskbar_material=enabled)
        label = f"{material}-{popup}-{'on' if enabled else 'off'}"
        for control, _ in session.shown(output):
            light, dark = material_states(session, control, output, f"{label}-{control.name}")
            what = f"{control.name} with {material}, taskbar materials {'on' if enabled else 'off'}"
            if session.adapts(control):
                check(light.polarity() == "black" and dark.polarity() == "white",
                      f"{what}: {light.polarity()} over light, {dark.polarity()} over dark; expected black, white "
                      "(if only a later bar update fixes it, configuration reload does not resync the material)")
            else:
                expect_theme_colour(light, dark, what)


@scenario(profiles=("scale1", "scale1.5"))
def start_logo_policy(session: Session) -> None:
    """Custom artwork retains colour by default and adapts only on opt-in."""
    output = session.outputs()[0]
    control = next(c for c in CONTROLS if c.name == "start")
    check(session.control_box(output, control) is not None, "Start control missing")
    logo = session.dir / "custom-start.png"
    Image.new("RGBA", (64, 64), (220, 40, 80, 255)).save(logo)

    def red_ink(sample):
        return sum(r > 180 and g < 90 and b < 130 for r, g, b in sample.pixels)

    session.reconfigure(start_logo=str(logo), start_adaptive=False)
    wait_until(lambda: red_ink(session.control(output, control, "custom-ready")) >= MIN_INK,
               "custom Start artwork")
    for enabled in (False, True, False):
        session.reconfigure(start_adaptive=enabled)
        light, dark = material_states(session, control, output, f"custom-{enabled}")
        if enabled and session.adaptive:
            check(light.polarity() == "black" and dark.polarity() == "white",
                  "opted-in Start logo did not adapt")
            check(red_ink(light) == 0 and red_ink(dark) == 0, "custom colour leaked into adaptive logo")
        else:
            check(red_ink(light) >= MIN_INK and red_ink(dark) >= MIN_INK,
                  "custom Start colour was not preserved")
    session.reconfigure(start_logo="", start_adaptive=False)
    light, dark = material_states(session, control, output, "builtin-restored")
    expect_colour(session, control, light, "black", "restored Start over light")
    expect_colour(session, control, dark, "white", "restored Start over dark")


@scenario(profiles=("scale1",), options=lambda: Options(no_glass=True))
def no_glass_fallback(session: Session) -> None:
    """Clear Air without any glass backdrop keeps the theme colour (and the
    tray its single raster)."""
    output = session.outputs()[0]
    for control, _ in session.shown(output):
        light, dark = material_states(session, control, output, f"no-glass-{control.name}")
        expect_theme_colour(light, dark, f"{control.name} without glass")
        check(light.polarity() != "mixed" and dark.polarity() != "mixed", f"{control.name}: two colours at once")


def tray_controls(session: Session, output: dict) -> List[Tuple[Control, dict]]:
    found = [(c, b) for c, b in session.shown(output) if c.batch == "D1"]
    if not found:
        raise Skip("no tray control is shown")
    return found


@scenario(profiles=("scale1", "scale1.5"), options=lambda: Options(animations=True))
def tray_hover(session: Session) -> None:
    """Hovering a tray item animates its pill under the glyph. Over glass near
    the threshold the item stays one colour in every frame sampled and turns at
    most once on the way in and once on the way out."""
    output = session.outputs()[0]
    name = output["name"]
    away = (output["logical_width"] // 2, output["logical_height"] // 2)
    for control, box in tray_controls(session, output):
        # Hover at the item's bottom-right corner: the cursor image hangs out of
        # the item there, and the sample leaves that corner's edges out, so the
        # cursor's own black and white never count as ink.
        corner = (box["x"] - output["x"] + box["width"] - 2, box["y"] - output["y"] + box["height"] - 2)
        inner = dict(box, width=box["width"] - 12, height=box["height"] - 12)
        for gray in (0x6E, 0x76, 0x7E):  # around sRGB 0x75, where luminance crosses 0.179
            session.background(gray)
            for direction, target in (("in", corner), ("out", away)):
                session.ipc.move_cursor(*target, output=name)
                seen = []
                deadline = time.monotonic() + 1.2
                while time.monotonic() < deadline:
                    sample = session.sample(output, inner, f"hover-{direction}-{gray:02x}-{len(seen):02d}-{control.name}")
                    what = f"{control.name}, hover {direction} over {gray:#x}, frame {len(seen)}"
                    expect_one_colour(session, control, sample, what)
                    seen.append(sample.polarity())
                turns = sum(1 for a, b in zip(seen, seen[1:]) if a != b)
                session.notes[f"hover {direction} {control.name} {gray:#x}"] = seen
                check(turns <= 1, f"{control.name}: turned {turns} times hovering {direction} over {gray:#x}: {seen}")
            session.settle(3)


@scenario(profiles=("scale1",))
def tray_lifecycle(session: Session) -> None:
    """Tray items removed and added back by reload: no glyph is left where an
    item was, and a returning item adapts again."""
    output = session.outputs()[0]
    session.background(LIGHT)
    trays = tray_controls(session, output)
    without = TRAY_ITEMS_HIDDEN
    for control, box in trays:
        before = session.control(output, control, "before")
        expect_colour(session, control, before, "black", f"{control.name} before removal")
    session.reconfigure(items=without)
    for control, box in trays:
        check(session.control_box(output, control) is None, f"{control.name} is still shown after its removal")
        gone = session.sample(output, box, f"removed-{control.name}")
        check(gone.polarity() == "none", f"{control.name}: ink left where it was: {gone.ink()}")
    session.reconfigure(items=TASKBAR_ITEMS)
    for control, _ in trays:
        back = session.control(output, control, "returned")
        expect_colour(session, control, back, "black", f"{control.name} after it returned")
        session.background(DARK)
        back = session.control(output, control, "returned-dark")
        expect_colour(session, control, back, "white", f"{control.name} after it returned, over dark")
        session.background(LIGHT)


@scenario(profiles=("scale1",), options=lambda: Options(audio=True))
def tray_alert(session: Session) -> None:
    """A muted volume keeps its danger colour; unmuted, it adapts again."""
    output = session.outputs()[0]
    volume = next((c for c in CONTROLS if c.name == "volume"), None)
    if volume is None or session.control_box(output, volume) is None:
        raise Skip("the volume item is not shown")
    if session.audio_error:
        raise Skip(f"no controllable audio service: {session.audio_error}")
    try:
        session.ipc.query("get_audio_state")
    except Exception as error:
        raise Skip(f"no audio service to mute: {error}")
    initially = volume_muted(session)
    try:
        if not initially:
            session.ipc.action("toggle_mute")
            wait_until(lambda: volume_muted(session), "the volume to mute")
        session.settle(3)
        light, dark = material_states(session, volume, output, "muted")
        expect_theme_colour(light, dark, "muted volume")
        session.ipc.action("toggle_mute")
        wait_until(lambda: not volume_muted(session), "the volume to unmute")
        session.settle(3)
        light, dark = material_states(session, volume, output, "unmuted")
        expect_colour(session, volume, light, "black", "unmuted volume over light")
        expect_colour(session, volume, dark, "white", "unmuted volume over dark")
    finally:
        if volume_muted(session) != initially:
            session.ipc.action("toggle_mute")


@scenario(profiles=("scale1",))
def idle_frames(session: Session) -> None:
    """A stationary desktop: Clear Air with adaptive contrast causes no more
    frames, re-blurs or paints than the same scene with taskbar materials off
    (the same glass and blur, no adaptation). Counts only, not timing."""
    session.background(LIGHT)
    dark = session.window("idle", DARK)
    output = session.outputs()[0]
    _, box = session.shown(output)[0]
    session.cover(dark, output, box, -0.2, 0.6)
    window_seconds = 6.0

    def measured(adaptive: bool) -> Dict[str, int]:
        session.reconfigure(taskbar_material=adaptive)
        session.ipc.move_cursor(10, 10, output=output["name"])
        time.sleep(2.0)  # let reloads, configure replies and the last frame drain
        # Keep the window clear of a minute boundary (the clock's own repaint).
        while not 3 <= time.localtime().tm_sec <= 60 - window_seconds - 4:
            time.sleep(0.5)
        return session.measure(idle, window_seconds)

    runs = {"baseline": [], "adaptive": []}
    for adaptive in (False, True, False, True):
        runs["adaptive" if adaptive else "baseline"].append(measured(adaptive))
    session.notes["idle counters"] = runs
    for key in runs["baseline"][0]:
        baseline = max(r[key] for r in runs["baseline"])
        adaptive = max(r[key] for r in runs["adaptive"])
        check(adaptive <= baseline, f"idle {key}: {adaptive} with adaptive contrast, {baseline} in the baseline "
              f"(per {window_seconds:.0f} s window; all runs {runs})")


# ---- Running ----------------------------------------------------------------

@dataclass
class Verdict:
    profile: str
    scenario: str
    status: str        # PASS, FAIL or SKIP
    detail: str = ""
    seconds: float = 0
    artifacts: Optional[Path] = None


@dataclass
class Run:
    binary: Path
    client: Path
    artifacts: Path
    keep: bool
    verdicts: List[Verdict] = field(default_factory=list)

    def execute(self, profile: Profile, item: Scenario) -> Verdict:
        started = time.monotonic()
        session = Session(self, profile, item.options())
        verdict = Verdict(profile.name, item.name, "PASS")
        try:
            session.start()
            item.function(session)
        except Skip as reason:
            verdict.status, verdict.detail = "SKIP", str(reason)
        except Exception as error:  # Fail, IPC errors and timeouts alike
            verdict.status = "FAIL"
            verdict.detail = str(error) if isinstance(error, Fail) else f"{type(error).__name__}: {error}"
            verdict.artifacts = self.artifacts / f"{profile.name}-{item.name}"
            verdict.artifacts.mkdir(parents=True, exist_ok=True)
            (verdict.artifacts / "traceback.txt").write_text(traceback.format_exc())
            if session.ipc:
                session.diagnose(verdict.artifacts)
        finally:
            session.close()
            if verdict.status != "FAIL" or not self.keep:
                session.discard()
        verdict.seconds = time.monotonic() - started
        self.verdicts.append(verdict)
        line = f"{verdict.status:4}  {profile.name:9} {item.name:22} {verdict.seconds:5.1f}s"
        if verdict.detail:
            line += f"  {verdict.detail}"
        if verdict.artifacts:
            line += f"  [artifacts: {verdict.artifacts}]"
        print(line, flush=True)
        return verdict


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--list", action="store_true", help="list scenarios and profiles")
    parser.add_argument("--only", help="comma-separated scenarios")
    parser.add_argument("--profile", help="comma-separated profiles")
    parser.add_argument("--binary", type=Path, default=ROOT / "zig-out/bin/rediwm")
    parser.add_argument("--artifacts", type=Path,
                        default=ROOT / "zig-out/test-artifacts/taskbar-contrast" / time.strftime("%Y%m%d-%H%M%S"))
    parser.add_argument("--keep", action="store_true", help="keep the session directory of failed runs")
    args = parser.parse_args()

    if args.list:
        for item in SCENARIOS.values():
            print(f"{item.name:22} [{', '.join(item.profiles)}]  {item.description}")
        print("profiles:", ", ".join(PROFILES))
        print("controls:", ", ".join(f"{c.name} ({c.batch})" for c in CONTROLS))
        return 0
    names = args.only.split(",") if args.only else list(SCENARIOS)
    profiles = args.profile.split(",") if args.profile else list(PROFILES)
    unknown = [n for n in names if n not in SCENARIOS] + [p for p in profiles if p not in PROFILES]
    if unknown:
        parser.error(f"unknown scenario or profile: {', '.join(unknown)}")
    if not args.binary.exists():
        parser.error(f"{args.binary} does not exist: run zig build first")

    with tempfile.TemporaryDirectory(prefix="rediwm-taskbar-contrast-client-") as directory:
        build_client(Path(directory))
        run = Run(args.binary, Path(directory) / "client", args.artifacts, args.keep)
        renderer = os.environ.get("REDIWM_TEST_RENDERER", "gles2")
        print(f"taskbar contrast qualification: renderer {renderer}, controls "
              f"{', '.join(c.name for c in CONTROLS)}, artifacts on failure in {args.artifacts}", flush=True)
        for profile in profiles:
            for name in names:
                item = SCENARIOS[name]
                if profile in item.profiles:
                    run.execute(PROFILES[profile], item)
    counts = {status: sum(v.status == status for v in run.verdicts) for status in ("PASS", "FAIL", "SKIP")}
    print(f"\n{counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped")
    return 1 if counts["FAIL"] else 0


if __name__ == "__main__":
    sys.exit(main())
