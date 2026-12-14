#!/usr/bin/env python3
"""Taskbar backdrop integrity (D3.5d, docs/plans/taskbar-adaptive-contrast.md).

A uniform dark window sweeps through the taskbar glass's padded capture
region in controlled increments — towards the bar, into the padded strip
above it, across it, under it and away again — over a light uniform
wallpaper. At every step the bar as damage tracking left it must equal a
reference that reconstructs the whole output from the same scene, the bar
must hold still while nothing moves, a move inside the capture region must
re-take the blur while a move far outside it must not, and the adaptive
clock must settle in one colour that equals the reference. The sweep runs
for a plain client-decorated window and for a server-framed one, whose
shadow and glass titlebar lie below the bar and so enter every capture.

The reference is `full_redraw`: switching to a wallpaper file with identical
pixels redraws (and re-blurs) everything without changing the scene. Two
renders of one scene may differ by filtering rounding only; a fractional
scale adds render-history noise, so its tolerance widens to 3, as the
damage audit's does.

Reuses the session, sampling and verdict machinery of
taskbar_contrast.py; see that module for the environment requirements.
Runs on GLES2 and Vulkan (`REDIWM_TEST_RENDERER`, default gles2).
Never touches the user's configuration or desktop.

  python3 tests/taskbar_backdrop.py                # every scenario, both scales
  python3 tests/taskbar_backdrop.py --list
  python3 tests/taskbar_backdrop.py --only sweep --profile scale1
"""

from __future__ import annotations

import argparse
import os
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Dict, List, Tuple

import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from taskbar_contrast import (  # noqa: E402
    CONTROLS, DARK, LIGHT, REFERENCE_TOLERANCE, Options, Profile, Run, Sample, Session,
    check, same_minute,
)

ROOT = Path(__file__).resolve().parents[1]
CLOCK = next(c for c in CONTROLS if c.name == "clock")

# Taskbar glass sigma is 24 logical px and the capture region is padded by
# three sigma (scene_output_collect.c), so 72 logical px around the bar's box.
CAPTURE_PAD = 72
# Two renders of one scene may differ by filtering rounding only; a
# fractional scale adds render-history noise (the damage audit's tolerance).
TOLERANCE = {1.0: REFERENCE_TOLERANCE, 1.5: 3}

BACKDROP_PROFILES: Dict[str, Profile] = {p.name: p for p in (
    Profile("scale1"),
    Profile("scale1.5", scale="1.5"),
    Profile("mixed_geometry", scale="auto", outputs=2),
)}


def tolerance_of(output: dict) -> int:
    return TOLERANCE.get(round(float(output["scale"]), 2), REFERENCE_TOLERANCE)


def mean_relative_luminance(sample: Sample) -> float:
    """Mean Rec. 709 luminance of the decoded sRGB screenshot pixels."""
    def linear(level: int) -> float:
        value = level / 255
        return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4

    levels = [linear(level) for level in range(256)]
    return sum(0.2126 * levels[r] + 0.7152 * levels[g] + 0.0722 * levels[b]
               for r, g, b in sample.pixels) / len(sample.pixels)


def check_filtered_mode(session: Session, output: dict) -> None:
    if os.environ.get("REDIWM_BACKDROP_CAPTURE") != "filtered":
        return
    log = Path(session.log.name).read_text(errors="replace")
    check(log.count("backdrop capture: filtered\n") == 1, "missing or repeated backdrop capture selection")
    unsupported = session.renderer != "gles2" or float(output["scale"]) != 1
    fallbacks = log.count("backdrop capture: filtered fell back to reduced")
    check(fallbacks == int(unsupported), f"expected {int(unsupported)} capture fallback messages, got {fallbacks}")


def bar_box(session: Session, output: dict) -> dict:
    """The taskbar's own box on `output`, in layout coordinates."""
    session.cursor_to_top(output)
    panels = session.ipc.list_panels().get("panels", [])
    bar = next((p for p in panels if p.get("name") == "taskbar"), None)
    check(bar is not None and bar.get("box", {}).get("width", 0) > 0,
          f"list_panels names no taskbar box on {output['name']}: {panels}")
    box = bar["box"]
    check(box["y"] + box["height"] <= output["y"] + output["logical_height"] + 2 and
          box["y"] + box["height"] >= output["y"] + output["logical_height"] - 2,
          f"the taskbar box {box} does not sit at the bottom of {output['name']}")
    return box


def sweep_tops(bar: dict, output: dict, height: int = 160) -> List[Tuple[str, int]]:
    """Window top edges through and beyond the capture region, as (step, y)."""
    capture_top = bar["y"] - CAPTURE_PAD
    return (
        # Clear of the capture region, closing in.
        [(f"far{d:+d}", capture_top - height - 200 + d) for d in (0, 24)]
        # Entering the padded strip above the bar.
        + [(f"enter{d:+d}", capture_top - height + d) for d in (0, 8, 16, 32, 48, 64)]
        # Sliding under the bar's visible box.
        + [(f"under{d:+d}", bar["y"] - height // 2 + d) for d in (0, 8, 24, 48)]
        # Past the output's bottom edge, then back out again.
        + [(f"past{d:+d}", output["y"] + output["logical_height"] - height // 2 + d) for d in (0, 24)]
        + [(f"leave{d:+d}", bar["y"] - height - 8 + d) for d in (0, -16, -32, -64)]
    )


def sweep_band(output: dict, bar: dict, window_x: int, window_width: int) -> dict:
    """A mid-height strip of the bar covering the window's transit, within
    the pixel-read budget: `sample_pixels` takes at most 1024 device pixels
    a side and the IPC reply at most 512 KiB, so the strip is 20 logical px
    tall (clear of the bar's rounded edges) and at most 1020 device px wide."""
    height = 20
    width = min(bar["width"] - 4, int(1020 / float(output["scale"])))
    center = window_x + window_width // 2
    x = min(max(bar["x"] + 2, center - width // 2), bar["x"] + bar["width"] - 2 - width)
    return {"x": x, "y": bar["y"] + (bar["height"] - height) // 2,
            "width": width, "height": height}


def run_sweep(session: Session, output: dict, window_id: int, what: str) -> None:
    """The bar equals a full reconstruction at every step of the sweep, and
    the clock is one colour that matches it."""
    bar = bar_box(session, output)
    width = 240
    x = bar["x"] + bar["width"] // 2 - width // 2
    box = sweep_band(output, bar, x, width)
    clock = session.control_box(output, CLOCK)
    steps = sweep_tops(bar, output)
    phase_values = []
    if float(output["scale"]) == 1:
        # Consecutive device-pixel steps through one quarter-size grid cycle.
        steps += [(f"phase-{phase}", bar["y"] - 80 + phase) for phase in range(4)]
    for step, y in steps:
        session.place(window_id, x, y, width, 160)
        where = f"{what}, window top at {step}"

        def pair():
            band_partial = session.sample(output, box, f"sweep-{what}-{step}-partial")
            clock_partial = session.sample(output, clock, f"clock-{what}-{step}-partial") \
                if clock is not None else None
            session.full_redraw(LIGHT)
            band_full = session.sample(output, box, f"sweep-{what}-{step}-full")
            clock_full = session.sample(output, clock, f"clock-{what}-{step}-full") \
                if clock is not None else None
            return band_partial, clock_partial, band_full, clock_full

        band_partial, clock_partial, band_full, clock_full = same_minute(pair)
        difference = band_partial.max_difference(band_full)
        session.notes[f"{what} {step}: band partial vs full"] = difference
        if step.startswith("phase-"):
            phase_values.append(mean_relative_luminance(band_full))
        check(difference <= tolerance_of(output),
              f"{where}: the incrementally drawn bar differs from a full redraw by {difference} levels")
        if clock_partial is None:
            continue
        difference = clock_partial.max_difference(clock_full)
        session.notes[f"{what} {step}: clock partial vs full"] = difference
        check(difference <= tolerance_of(output),
              f"{where}: the clock differs from a full redraw by {difference} levels")
        if session.adapts(CLOCK):
            polarity = clock_partial.polarity()
            check(polarity in ("black", "white"),
                  f"{where}: the clock is {polarity}, not one colour (ink {clock_partial.ink()})")
            check(polarity == clock_full.polarity(),
                  f"{where}: the clock was {polarity} after the move and {clock_full.polarity()} "
                  f"after a full redraw")
    if phase_values:
        # The live sweep changes geometric coverage as well as sampling phase.
        # The renderer's constant-coverage oracle isolates sampling variance.
        spread = max(phase_values) - min(phase_values)
        session.notes[f"{what}: phase luminance"] = phase_values
        session.notes[f"{what}: phase luminance range"] = spread
        print(f"  {what} phase mean Y: {', '.join(f'{value:.6f}' for value in phase_values)} "
              f"(range {spread:.6f})", flush=True)
    check_filtered_mode(session, output)
    if "REDIWM_BACKDROP_CAPTURE" not in os.environ and "REDIWM_BACKDROP_GAUSSIAN" not in os.environ:
        log = Path(session.log.name).read_text(errors="replace")
        check(log.count("backdrop capture: full\n") == 1,
              "unset capture selector did not select full exactly once")
        check(log.count("backdrop gaussian: paired\n") == 1,
              "unset Gaussian selector did not select paired exactly once")


def stationary(session: Session, output: dict, window_id: int, what: str) -> None:
    """Nothing moves: the bar's surface holds still across frames."""
    bar = bar_box(session, output)
    session.place(window_id, bar["x"] + bar["width"] // 2 - 120, bar["y"] - 80, 240, 160)
    box = sweep_band(output, bar, bar["x"] + bar["width"] // 2 - 120, 240)
    session.settle(3)
    first = session.sample(output, box, f"stationary-1-{what}")
    session.settle(3)
    second = session.sample(output, box, f"stationary-2-{what}")
    difference = first.max_difference(second)
    session.notes[f"{what}: stationary difference"] = difference
    check(difference <= tolerance_of(output),
          f"{what}: the stationary bar surface changed by {difference} levels across frames")


def reblur_attribution(session: Session, output: dict, window_id: int, what: str) -> None:
    """A move inside the capture region re-takes the blur; a move far outside
    it does not. Only the plain window: a framed window's own titlebar glass
    re-takes on any move, wherever it is. Skipped when a diagnostic experiment
    forces re-takes (REDIWM_D3_EXPERIMENT names B or C): the counters then
    count the experiment, not the invalidation under test."""
    forced = any(letter in os.environ.get("REDIWM_D3_EXPERIMENT", "").upper()
                  for letter in ("B", "C"))
    if forced:
        session.notes[f"{what}: attribution skipped"] = "a forced-refresh experiment is active"
        return
    bar = bar_box(session, output)
    width, height = 240, 160
    x = bar["x"] + bar["width"] // 2 - width // 2
    # The window's bottom edge just enters the padded strip above the bar:
    # nothing it covers lies under the bar's visible box, yet its move must
    # re-take the blur the bar reads.
    inside = bar["y"] - CAPTURE_PAD - height + 8
    outside = bar["y"] - CAPTURE_PAD - height - 200

    session.place(window_id, x, inside, width, height)
    session.ipc.reset_perf()
    session.place(window_id, x + 16, inside, width, height)
    session.settle()
    reblurs = int(session.ipc.get_perf().get("glass_reblurs") or 0)
    check(reblurs >= 1, f"{what}: a move inside the capture region re-took no blur ({reblurs})")

    session.place(window_id, x, outside, width, height)
    session.settle()
    session.ipc.reset_perf()
    session.place(window_id, x + 16, outside, width, height)
    session.settle()
    reblurs = int(session.ipc.get_perf().get("glass_reblurs") or 0)
    check(reblurs == 0, f"{what}: a move far outside the capture region re-took {reblurs} blurs")


# ---- Scenarios ---------------------------------------------------------------


@dataclass
class Scenario:
    name: str
    function: Callable[[Session], None]
    profiles: Tuple[str, ...]
    options: Callable[[], Options]
    description: str


SCENARIOS: Dict[str, Scenario] = {}


def scenario(profiles: Tuple[str, ...] = ("scale1", "scale1.5"),
             options: Callable[[], Options] = Options):
    def register(function: Callable[[Session], None]) -> Callable[[Session], None]:
        summary = " ".join((function.__doc__ or "").split("\n\n")[0].split())
        SCENARIOS[function.__name__] = Scenario(function.__name__, function, profiles, options, summary)
        return function
    return register


@scenario()
def sweep(session: Session) -> None:
    """A plain dark window sweeps through the bar's padded capture region:
    every step equals a full reconstruction of the same scene."""
    session.background(LIGHT)
    plain = session.window("sweep", DARK)
    output = session.outputs()[0]
    run_sweep(session, output, plain, "plain")
    stationary(session, output, plain, "plain")
    reblur_attribution(session, output, plain, "plain")
    session.park(plain)


@scenario()
def sweep_framed(session: Session) -> None:
    """The same sweep for a server-framed window: its shadow and its glass
    titlebar are below the bar and enter every capture."""
    session.background(LIGHT)
    framed = session.window("framed", DARK, decoration="server")
    output = session.outputs()[0]
    run_sweep(session, output, framed, "framed")
    stationary(session, output, framed, "framed")
    session.park(framed)


@scenario(profiles=("mixed_geometry",))
def mixed_geometry(session: Session) -> None:
    """Reconfigure a second output beneath a spanning titlebar and compare the rebuilt caches."""
    first, second = session.outputs()
    session.ipc.action("set_desktop_mode", {"mode": "canvas", "persist": True})
    session.ipc.action("set_output_config", {"output": first["name"], "x": 0, "y": 0})
    first = session.output(first["name"])
    seam = first["x"] + first["logical_width"]
    name = second["name"]
    session.ipc.action("set_output_config", {"output": name, "x": seam, "y": first["y"]})
    session.background(LIGHT)
    wallpaper = session.ipc.query("get_wallpaper")["displayed_path"]
    # Output settings reload the saved configuration, including the wallpaper.
    session.ipc.action("set_wallpaper", {"path": wallpaper, "persist": True})
    session.settle()
    window_id = session.window("spanning", DARK, decoration="server")
    session.place(window_id, seam - 128, first["y"] + 82, 320, 180)
    for scale, transform in ((1.5, "90"), (2, "normal"), (1, "180")):
        session.ipc.reset_perf()
        session.ipc.action("set_output_config", {"output": name, "scale": scale, "transform": transform})
        session.settle(3)
        second = session.output(name)
        check(second["scale"] == scale and second["transform"] == transform and second["x"] == seam,
              f"the second output did not reach the requested geometry: {second}")
        axes = ("height", "width") if transform == "90" else ("width", "height")
        check(all(second[f"logical_{axis}"] == int(second[f"buffer_{device_axis}"] / scale)
                  for axis, device_axis in zip(("width", "height"), axes)),
              f"unexpected physical dimensions for {second}")
        check(session.counters()["glass_reblurs"] > 0, f"{scale}/{transform}: no blur rebuilt on reconfiguration")

        window = next(item for item in session.ipc.get_windows() if item["id"] == window_id)
        titlebar = session.ipc.get_window_debug(window_id)["titlebar_height"]
        check(window["x"] < seam - 32 and window["x"] + window["width"] > seam + 32 and titlebar >= 16,
              f"titlebar does not span the seam: {window}, height {titlebar}")
        label = f"{scale}-{transform}"
        bands = []
        for output, x in ((first, seam - 32), (second, seam)):
            hit = session.ipc.hit_test(x + 16 - output["x"], window["y"] + 12 - output["y"], output=output["name"])
            check(hit.get("window_id") == window_id, f"titlebar is absent on {output['name']}: {hit}")
            title_band = {"x": x, "y": window["y"] + 8, "width": 32, "height": 8}
            bar = bar_box(session, output)
            bar_x = min(max(bar["x"] + 2, x), bar["x"] + bar["width"] - 34)
            bar_band = {"x": bar_x, "y": bar["y"] + (bar["height"] - 8) // 2, "width": 32, "height": 8}
            bands.extend((output, box, kind) for box, kind in ((title_band, "title"), (bar_band, "bar")))

        def pair():
            before = [session.sample(out, box, f"{label}-{out['name']}-{kind}-partial") for out, box, kind in bands]
            session.full_redraw(LIGHT)
            after = [session.sample(out, box, f"{label}-{out['name']}-{kind}-full") for out, box, kind in bands]
            return before, after

        partial, full = same_minute(pair)
        for (output, _, kind), before, after in zip(bands, partial, full):
            difference = before.max_difference(after)
            check(difference <= tolerance_of(output),
                  f"{label}: {kind} on {output['name']} differs from full reconstruction by {difference} codes")

    session.ipc.action("set_output_config", {"output": name, "enabled": False})
    session.settle(3)
    check(len(session.outputs()) == 1, "second output remained enabled")
    session.ipc.reset_perf()
    session.ipc.action("set_output_config", {"output": name, "enabled": True})
    session.settle(3)
    second = session.output(name)
    check(session.counters()["glass_reblurs"] > 0, "no blur reconstructed after re-enabling output")
    clock = session.control(second, CLOCK, "re-enabled")
    check(clock.polarity() == "black", f"re-enabled clock over light wallpaper is {clock.polarity()}")


# ---- Running -----------------------------------------------------------------


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--list", action="store_true", help="list scenarios and profiles")
    parser.add_argument("--only", help="comma-separated scenarios")
    parser.add_argument("--profile", help="comma-separated profiles")
    parser.add_argument("--binary", type=Path, default=ROOT / "zig-out/bin/rediwm")
    parser.add_argument("--artifacts", type=Path,
                        default=ROOT / "zig-out/test-artifacts/taskbar-backdrop" / time.strftime("%Y%m%d-%H%M%S"))
    parser.add_argument("--keep", action="store_true", help="keep the session directory of failed runs")
    args = parser.parse_args()

    if args.list:
        for item in SCENARIOS.values():
            print(f"{item.name:22} [{', '.join(item.profiles)}]  {item.description}")
        print("profiles:", ", ".join(BACKDROP_PROFILES))
        return 0
    names = args.only.split(",") if args.only else list(SCENARIOS)
    profiles = args.profile.split(",") if args.profile else list(BACKDROP_PROFILES)
    unknown = [n for n in names if n not in SCENARIOS] + [p for p in profiles if p not in BACKDROP_PROFILES]
    if unknown:
        parser.error(f"unknown scenario or profile: {', '.join(unknown)}")
    if not args.binary.exists():
        parser.error(f"{args.binary} does not exist: run zig build first")

    from desktop_zoom import build_client
    with tempfile.TemporaryDirectory(prefix="rediwm-taskbar-backdrop-client-") as directory:
        build_client(Path(directory))
        run = Run(args.binary, Path(directory) / "client", args.artifacts, args.keep)
        renderer = os.environ.get("REDIWM_TEST_RENDERER", "gles2")
        print(f"taskbar backdrop integrity: renderer {renderer}, "
              f"artifacts on failure in {args.artifacts}", flush=True)
        for profile_name in profiles:
            for name in names:
                item = SCENARIOS[name]
                if profile_name in item.profiles:
                    run.execute(BACKDROP_PROFILES[profile_name], item)
    counts = {status: sum(v.status == status for v in run.verdicts) for status in ("PASS", "FAIL", "SKIP")}
    print(f"\n{counts['PASS']} passed, {counts['FAIL']} failed, {counts['SKIP']} skipped")
    return 1 if counts["FAIL"] else 0


if __name__ == "__main__":
    sys.exit(main())
