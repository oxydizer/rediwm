#!/usr/bin/env python3
"""Pinned native desktop qualification, with independent exit codes and logs.

Builds into a checkout-private prefix. No install to the host, DRM card,
real PAM authentication, display-manager change, or physical session launch.
The optional live lanes run the existing isolated nested fixtures.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
CORE_TARGETS = {
    "shell": ("test-native-taskbar-raster", "test-native-start-view", "test-native-notification-model", "test-native-notification-center",
              "test-native-emoji", "test-native-calendar", "test-native-shell-ime"),
    "desktop-properties": ("test-native-desktop-properties",),
    "battery-decoration": ("test-native-battery",),
    "services": ("test-native-audio-service", "test-native-volume", "test-native-media",
                 "test-native-battery", "test-native-power-actions", "test-native-power-menu",
                 "test-native-power-profiles", "test-native-brightness", "test-native-osd",
                 "test-native-network-host", "test-native-network-view", "test-native-tray-service",
                 "test-native-transfer-subscriber"),
    "input-layout": ("test-native-settings", "test-native-pointer-preferences", "test-native-keyboard-group",
                     "test-native-input-sources", "test-native-workspaces", "test-native-shortcuts",
                     "test-native-snap-model"),
    "capture": ("test-native-capture-clipboard", "test-native-screenshot-worker", "test-native-screenshot-picker",
                "test-native-screenshot-preference", "test-native-capture-receipt", "test-native-capture-tooltip",
                "test-native-capture-multihead", "test-native-recording-receipt", "test-native-recording-manager",
                "test-native-recording-controls"),
    "supervisor": ("test-native-session-launch", "test-native-supervisor-launch",
                   "test-native-autostart"),
    "translations": ("i18n-check",),
}
REPLAY_TARGETS = {
    "protocols": "test-protocols",
    "transactions": "test-transactions",
    "seat": "test-seat",
    "pointer": "test-pointer",
    "serial": "test-serial",
    "scroll": "test-scroll",
    "shell-replay": "test-shell",
    "server-replay": "test-server",
    "capture-replay": "test-capture",
    "dmabuf-replay": "test-dmabuf",
    "kms-replay": "test-kms",
    "gles-replay": "test-gles",
    "vulkan-replay": "test-vulkan",
    "x11-launch": "test-xlaunch",
    "x11-replay": "test-xwm",
    "x11-selection": "test-xselection",
}
INPUT_TARGETS = ("input-preferences", "motion-precision", "touch-mapping")
LIVE_TARGETS = ("desktop-input", "xwayland", "supervised", "auth", "native-notifications",
                "native-screenshot-picker", "native-recording")


@dataclass(frozen=True)
class Lane:
    name: str
    command: tuple[str, ...]
    needs_install: bool = False
    live: bool = False
    needs_outer: bool = False
    env: tuple[tuple[str, str], ...] = ()


def plan(prefix: Path, optimize: str, jobs: int, zig_args: list[str]) -> list[Lane]:
    zig = ("zig", "build", f"-j{jobs}", f"-Doptimize={optimize}",
           "-Dnative-desktop=gles", "-Dnative-kms=true", "-Dnative-xwayland=true",
           "-Dnative-auth=true", "-Dnative-apps=true", "-Dnative-session=true",
           f"-Dinstall-prefix={prefix}", "--prefix", str(prefix), *zig_args, "--summary", "all")
    make = ("make", "-C", "src/native",
            f"out=../../zig-out/native-qualification-{optimize.lower()}",
            f"ZIG_FLAGS=-O {optimize}")
    input_make = ("make", "-C", "tests/native_scene", f"ZIG_FLAGS=-O {optimize}")
    wlroots_build = ("zig", "build", f"-j{jobs}", f"-Doptimize={optimize}", "-Dtransfers=false", "-Dframe-trace=true",
                     f"-Dinstall-prefix={prefix}", "--prefix", str(prefix), *zig_args, "--summary", "all", "install")
    lanes = [Lane("build", (*zig, "install")), Lane("wlroots-build", wlroots_build),
             Lane("kms-timing", ("zig", "test", "src/native_kms_timing.zig", "-O", optimize)),
             Lane("overlay-window", ("zig", "test", "src/native_overlay_window.zig", "-O", optimize)),
             Lane("overlay-motion", ("zig", "test", "src/native_overlay_motion.zig", "-O", optimize)),
             Lane("cursor-latency", ("zig", "test", "src/native_cursor_latency.zig", "-O", optimize)),
             Lane("move-latency", ("zig", "test", "src/native_kms_move_latency.zig", "-O", optimize)),
             Lane("late-scheduling", ("zig", "test", "src/native_kms_late.zig", "-O", optimize)),
             Lane("recorder-cadence", ("zig", "test", "src/recorder/cadence.zig", "-O", optimize))]
    lanes.extend(Lane(name, (*zig, *targets)) for name, targets in CORE_TARGETS.items())
    lanes.append(Lane("capture-real", (*zig, "test-native-recording-real"), needs_install=True,
                      env=(("REDIWM_NATIVE_RECORDING_TEST_EXE", str(prefix / "bin/rediwm-recorder")),)))
    lanes.extend(Lane(name, (*make, target)) for name, target in REPLAY_TARGETS.items())
    lanes.extend(Lane(name, (*input_make, name,
                            f"out=../../zig-out/native-qualification-input-{optimize.lower()}"))
                 for name in INPUT_TARGETS)
    lanes.append(Lane("direct-links", ("readelf", "-d", str(prefix / "bin/rediwm-native-desktop"),
                                       str(prefix / "bin/rediwm-native-session")), needs_install=True))
    # Existing outer.py fixtures require the regular checkout-local build.
    # They never start that compositor as a hardware session.
    outer_prefix = ROOT / "zig-out"
    lanes.append(Lane("live-outer-build", ("zig", "build", f"-j{jobs}", "-Doptimize=Debug",
                     f"-Dinstall-prefix={outer_prefix}", "--prefix", str(outer_prefix), *zig_args), live=True))
    lanes.extend(Lane(f"live-{name}", ("make", "-C", "tests/native_scene", name), live=True, needs_outer=True)
                 for name in LIVE_TARGETS)
    return lanes


def failure_excerpt(path: Path) -> str:
    # Read only the tail of potentially large logs. The complete log remains
    # available. Prefer actionable failure lines over a screen of compiler IDs.
    with path.open("rb") as stream:
        stream.seek(0, os.SEEK_END)
        stream.seek(max(0, stream.tell() - 256 * 1024))
        lines = stream.read().decode(errors="replace").splitlines()
    errors = [line.strip() for line in lines if re.search(
        r"error:|\bFAIL(?:ED)?\b|Traceback|Permission denied|AssertionError|undefined symbol|"
        r"timed out|No such file|not found|error\(", line, re.I)]
    chosen = errors[-8:] or lines[-8:]
    return "\n".join(line[:240] for line in chosen)


def run_lane(lane: Lane, path: Path) -> tuple[int, float]:
    start = time.monotonic()
    with path.open("wb") as stream:
        stream.write((shlex.join([f"{key}={value}" for key, value in lane.env] + list(lane.command)) + "\n\n").encode())
        stream.flush()
        try:
            result = subprocess.run(lane.command, cwd=ROOT, stdin=subprocess.DEVNULL,
                                    stdout=stream, stderr=subprocess.STDOUT, close_fds=True, env=dict(os.environ, **dict(lane.env)))
            status = result.returncode
        except OSError as err:
            stream.write(f"Could not execute: {err}\n".encode())
            status = 127
    if lane.name == "direct-links" and status == 0:
        # This is deliberately a direct NEEDED check, not a claim that every
        # optional helper and system library has no transitive dependency.
        bad = [line for line in path.read_text(errors="replace").splitlines()
               if "(NEEDED)" in line and re.search(r"lib(?:wlroots|gio-|glib-|gobject-|rsvg-)", line)]
        if bad:
            with path.open("a") as stream:
                stream.write("\nUnexpected direct dependency:\n" + "\n".join(bad) + "\n")
            status = 1
    return status, time.monotonic() - start


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", help="Required exact 40-character Git commit for qualification")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--optimize", choices=("Debug", "ReleaseSafe"), default="Debug")
    parser.add_argument("--prefix", type=Path, default=ROOT / "zig-out/native-hardware")
    parser.add_argument("--logs", type=Path, default=Path.home() / "rediwm-native-qualification-logs")
    parser.add_argument("--search-prefix", action="append", default=[], type=Path, help="Explicit dependency search prefix")
    parser.add_argument("--only", action="append", help="Run only the named lane; repeat to select more")
    parser.add_argument("--live", action="store_true", help="Also run isolated nested live fixtures")
    parser.add_argument("--list", action="store_true", help="List lanes without running them")
    args = parser.parse_args()
    prefix = args.prefix.resolve()
    if not prefix.is_relative_to(ROOT / "zig-out") or prefix == ROOT / "zig-out":
        parser.error("--prefix must be inside this checkout's zig-out directory")
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    zig_args = [part for path in args.search_prefix for part in ("--search-prefix", str(path.resolve()))]
    lanes = plan(prefix, args.optimize, args.jobs, zig_args)
    if args.list:
        print("\n".join(lane.name + (" (optional live)" if lane.live else "") for lane in lanes))
        return 0
    if not args.head or not re.fullmatch(r"[0-9a-fA-F]{40}", args.head):
        parser.error("--head must be the exact 40-character commit")
    actual = subprocess.check_output(["git", "-C", ROOT, "rev-parse", "HEAD"], text=True).strip()
    if actual != args.head.lower():
        parser.error(f"HEAD mismatch: expected {args.head}, found {actual}")
    if subprocess.check_output(["git", "-C", ROOT, "status", "--porcelain"], text=True).strip():
        parser.error("worktree changed: qualify the exact clean revision")
    wanted = set(args.only or ())
    if unknown := wanted - {lane.name for lane in lanes}:
        parser.error("unknown lanes: " + ", ".join(sorted(unknown)))
    if wanted and any(lane.name in wanted and lane.live for lane in lanes) and not args.live:
        parser.error("live lanes require --live")
    if wanted and any(lane.name in wanted and lane.needs_install for lane in lanes):
        wanted.add("build")
    if wanted and any(lane.name in wanted and lane.needs_outer for lane in lanes):
        wanted.add("live-outer-build")
    if "wlroots-build" in wanted and wanted != {"wlroots-build"}:
        parser.error("qualify wlroots-build alone in a separate private prefix")
    selected = [lane for lane in lanes if (not wanted or lane.name in wanted) and (args.live or not lane.live) and (lane.name != "wlroots-build" or lane.name in wanted)]
    args.logs.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    directory = Path(tempfile.mkdtemp(prefix=f"{actual[:8]}-{args.optimize}-{stamp}-", dir=args.logs))
    print(f"HEAD {actual}\nLogs {directory}", flush=True)
    failures = skips = 0
    installed: bool | None = None
    outer_built: bool | None = None
    with (directory / "summary.tsv").open("w") as summary:
        summary.write("lane\tstatus\texit\tseconds\n")
        for lane in selected:
            if (lane.needs_install and installed is not True) or (lane.needs_outer and outer_built is not True):
                print(f"{lane.name}: SKIP (required build failed)", flush=True)
                summary.write(f"{lane.name}\tSKIP\t-\t0\n")
                skips += 1
                continue
            path = directory / f"{lane.name}.log"
            stamp_path = prefix / (".wlroots-qualification-head" if lane.name == "wlroots-build" else ".native-qualification-head")
            if lane.name in ("build", "wlroots-build"):
                # An unsuccessful rebuild must not leave approval to launch
                # an earlier binary under the newly selected commit.
                stamp_path.unlink(missing_ok=True)
            status, elapsed = run_lane(lane, path)
            if lane.name in ("build", "wlroots-build"):
                installed = status == 0
                if installed:
                    try:
                        stamp_path.write_text(actual + "\n")
                    except OSError as err:
                        with path.open("a") as stream:
                            stream.write(f"Could not write build pin: {err}\n")
                        installed = False
                        status = 1
            elif lane.name == "live-outer-build":
                outer_built = status == 0
            label = "PASS" if status == 0 else "FAIL"
            summary.write(f"{lane.name}\t{label}\t{status}\t{elapsed:.1f}\n")
            summary.flush()
            print(f"{lane.name}: {label} ({status}, {elapsed:.1f}s)", flush=True)
            if status:
                failures += 1
                excerpt = failure_excerpt(path)
                if excerpt:
                    print(excerpt, flush=True)
    print(f"{len(selected) - failures - skips} lanes passed, {failures} failed, {skips} skipped; {directory / 'summary.tsv'}",
          flush=True)
    return int(failures != 0 or skips != 0)


if __name__ == "__main__":
    raise SystemExit(main())
