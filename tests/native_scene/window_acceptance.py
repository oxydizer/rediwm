#!/usr/bin/env python3
"""Pinned #799 window-parity acceptance batch; no system install or login.

Default: device-free replays, private native models and simulated KMS.
--live: additionally run real nested client/pixel/idle fixtures in disposable
profiles. --prepare-physical: build a separate app-inclusive private prefix.
--physical-card: a separate supervised idle check from an unused local text VT.
"""
from __future__ import annotations

import argparse
import csv
from dataclasses import dataclass
from datetime import datetime, timezone
import io
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests/native_scene"
PY = sys.executable


@dataclass(frozen=True)
class Lane:
    name: str
    kind: str
    command: tuple[str, ...]
    prefix: str = "-"
    needs: tuple[str, ...] = ()
    build: bool = False


def exact_head(value: str) -> bool:
    return re.fullmatch(r"[0-9a-fA-F]{40}", value) is not None


def plan(root: Path, head: str, jobs: int, optimize: str, run_id: str,
         log_dir: Path, live: bool, prepare_physical: bool) -> list[Lane]:
    scene = root / "tests/native_scene"
    # A fresh, isolated install prefix prevents an earlier app-inclusive
    # build from contaminating the simulated KMS startup/frame accounting.
    base = root / "zig-out/native-window-acceptance" / run_id
    replay_out = "../../zig-out/native-window-acceptance/" + run_id + "/replay"
    kms = base / "kms-fixture"
    live_gles = base / "nested-gles"
    physical = base / "physical-bundle"
    fixture_out = root / "zig-out/native-scene"
    classic = root / "zig-out"
    zig = ("zig", "build", f"-j{jobs}", f"-Doptimize={optimize}")
    native = ("-Dnative-kms=true", "-Dnative-xwayland=true", "-Dnative-auth=true",
              "-Dnative-apps=false", "-Dnative-desktop=pixman")
    replay = ("make", f"-j{jobs}", "-C", "src/native", f"out={replay_out}",
              f"ZIG_FLAGS=-O {optimize}")
    lanes = []
    for name in ("seat", "shell", "protocols", "transactions", "server", "serial", "pointer"):
        lanes.append(Lane(f"replay-{name}", "fixture-replay", (*replay, f"test-{name}"),
                          str(base / "replay"), build=True))
    lanes.append(Lane("native-kms-fixture-build", "build-fixture-only",
                      (*zig, *native, f"-Dinstall-prefix={kms}", "--prefix", str(kms)),
                      str(kms), build=True))
    # These use the linked production desktop module or private test daemon.
    # None acquires a physical seat or the user's actual session bus.
    models = (
        ("model-switcher", ("test-native-switcher",)),
        ("model-window-rules", ("test-native-window-rules", "test-native-snap-model")),
        ("model-input", ("test-native-pointer-preferences", "test-native-strict-dwt")),
        ("portal-private-bus", ("test-native-settings-portal-bus",)),
    )
    for name, targets in models:
        lanes.append(Lane(name, "linked-private-fixture", (*zig, *native, f"-Dinstall-prefix={kms}", "--prefix", str(kms), *targets),
                          str(kms), build=True))
    binary = str(kms / "bin/rediwm-native-desktop")
    lanes.extend((
        Lane("kms-input", "simulated-kms",
             (PY, str(scene / "kms.py"), "--input-only", binary), str(kms),
             ("native-kms-fixture-build",)),
        Lane("kms-mixed-scale", "simulated-kms",
             (PY, str(scene / "kms.py"), "--mixed-scale-only", binary), str(kms),
             ("native-kms-fixture-build",)),
        Lane("kms-rotations", "simulated-kms",
             (PY, str(scene / "kms.py"), "--rotations-only", binary), str(kms),
             ("native-kms-fixture-build",)),
    ))
    if live:
        # The established make target produces the raw client, generated
        # protocols, and headless/nested executables in zig-out/native-scene.
        # It includes its own baseline replays and smoke, as upstream requires.
        lanes.extend((
            Lane("live-fixtures", "live-fixture-build",
                 ("make", f"-j{jobs}", "-C", "tests/native_scene",
                  f"ZIG_FLAGS=-O {optimize}", "nested"), str(fixture_out), build=True),
            Lane("live-classic-outer-build", "build-classic-headless-fixture",
                 ("zig", "build", f"-j{jobs}", "-Doptimize=Debug", "-Dtransfers=false",
                  f"-Dinstall-prefix={classic}", "--prefix", str(classic)),
                 str(classic), build=True),
            Lane("live-gles-build", "build-fixture-only",
                 (*zig, "-Dnative-desktop=gles", "-Dnative-apps=false",
                  f"-Dinstall-prefix={live_gles}", "--prefix", str(live_gles)),
                 str(live_gles), build=True),
        ))
        # Same smoke entrypoint as the upstream 'desktop' make target.
        # One lane per wallpaper case permits the rest to run after failure.
        for case in ("absolute", "tilde", "name", "unset", "default", "invalid",
                     "corrupt", "theme", "override"):
            case_args = () if case == "absolute" else ("--wallpaper-case", case)
            lanes.append(Lane("wallpaper-" + case, "live-nested-pixels",
                              (PY, str(scene / "smoke.py"), str(fixture_out), "--nested",
                               "--desktop", binary, *case_args), str(kms),
                              ("live-fixtures", "native-kms-fixture-build")))
        # Explicit real nested input and idle lanes; not the private MRU replay.
        for renderer, prefix, dependency in (("pixman", kms, "native-kms-fixture-build"),
                                             ("gles", live_gles, "live-gles-build")):
            desktop = str(prefix / "bin/rediwm-native-desktop")
            for case, flag in (("input", "--density"), ("idle", "--idle")):
                lanes.append(Lane(f"nested-{renderer}-{case}", "real-nested-client",
                                  (PY, str(scene / "outer.py"), str(fixture_out),
                                   "--desktop", desktop, flag), str(prefix),
                                  ("live-fixtures", "live-classic-outer-build", dependency)))
    if prepare_physical:
        # Reuse the established builder's exact-head stamp and native bundle
        # flags. It never installs system packages or launches a physical VT.
        lanes.append(Lane("physical-bundle-build", "build-app-inclusive",
                          (PY, str(scene / "qualification_batch.py"), "--head", head,
                           "--jobs", str(jobs), "--optimize", optimize, "--prefix",
                           str(physical), "--logs", str(log_dir / "bundle-details"),
                           "--only", "build"), str(physical), build=True))
    return lanes


def select_lanes(lanes: list[Lane], wanted: list[str] | None) -> list[Lane]:
    by_name = {lane.name: lane for lane in lanes}
    if len(by_name) != len(lanes):
        raise ValueError("duplicate lane name")
    selected = set(wanted or by_name)
    if unknown := selected - by_name.keys():
        raise ValueError("unknown or disabled lane(s): " + ", ".join(sorted(unknown)))
    pending = list(selected)
    while pending:
        for dep in by_name[pending.pop()].needs:
            if dep not in by_name:
                raise ValueError("unknown prerequisite: " + dep)
            if dep not in selected:
                selected.add(dep)
                pending.append(dep)
    result = [lane for lane in lanes if lane.name in selected]
    seen = set()
    for lane in result:
        if not set(lane.needs) <= seen:
            raise ValueError("prerequisites must precede dependent lane: " + lane.name)
        seen.add(lane.name)
    return result


def check_pin(head: str) -> None:
    if not exact_head(head):
        raise ValueError("--head must be the full 40-character commit SHA")
    actual = subprocess.check_output(("git", "-C", ROOT, "rev-parse", "HEAD"),
                                     text=True).strip()
    if actual != head.lower():
        raise ValueError(f"HEAD mismatch: expected {head}, found {actual}")
    if subprocess.check_output(("git", "-C", ROOT, "status", "--porcelain"),
                               text=True).strip():
        raise ValueError("Use an exact clean disposable worktree (including untracked files).")
    for output in ("zig-out", "zig-out/native-window-acceptance",
                   "zig-out/native-scene", "zig-out/bin"):
        if (ROOT / output).is_symlink():
            raise ValueError(f"{output} must be local to this worktree, not a symlink")


def private_environment(profile: Path) -> dict[str, str]:
    env = dict(os.environ)
    # Build caches are not app profiles. Preserve the ordinary Zig cache so
    # isolated tests do not redownload pinned dependencies on every run.
    cache = env.get("ZIG_GLOBAL_CACHE_DIR") or str(Path.home() / ".cache/zig")
    for key in tuple(env):
        if key.startswith(("REDIWM_", "WLR_")) or key in {
            "DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "XAUTHORITY",
            "DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS", "SSH_AUTH_SOCK",
            "PIPEWIRE_RUNTIME_DIR", "PIPEWIRE_REMOTE", "PULSE_SERVER", "PULSE_COOKIE",
            "XDG_SESSION_ID", "XDG_SESSION_TYPE", "XDG_CURRENT_DESKTOP",
            "XDG_SEAT", "XDG_VTNR", "XDG_SESSION_CLASS", "XDG_SESSION_PATH",
            "DBUS_STARTER_ADDRESS", "DBUS_STARTER_BUS_TYPE", "GPG_AGENT_INFO",
            "XDG_DATA_DIRS", "XDG_CONFIG_DIRS", "LD_PRELOAD",
        }:
            env.pop(key, None)
    for key, name in (("HOME", "home"), ("XDG_CONFIG_HOME", "config"),
                      ("XDG_DATA_HOME", "data"), ("XDG_STATE_HOME", "state"),
                      ("XDG_CACHE_HOME", "cache"), ("XDG_RUNTIME_DIR", "run"),
                      ("TMPDIR", "tmp")):
        path = profile / name
        path.mkdir(mode=0o700)
        env[key] = str(path)
    env["ZIG_GLOBAL_CACHE_DIR"] = cache
    env["DBUS_SYSTEM_BUS_ADDRESS"] = "unix:path=" + str(profile / "no-system-bus")
    return env


def stop_own_group(process: subprocess.Popen) -> None:
    # Only a child session we created; never signal a name, system compositor,
    # login session or another user's process.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            process.wait()
            return
        if sig == signal.SIGTERM:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
    process.wait()


def excerpt(path: Path) -> str:
    with path.open("rb") as stream:
        stream.seek(0, os.SEEK_END)
        stream.seek(max(0, stream.tell() - 128 * 1024))
        lines = stream.read().decode(errors="replace").splitlines()
    errors = [line for line in lines if re.search(
        r"error:|\bFAIL(?:ED)?\b|Traceback|Permission denied|Operation not permitted|"
        r"AssertionError|timed out|No such file|not found", line, re.I)]
    return "\n".join(line[:240] for line in (errors or lines)[-8:])


def run_lane(lane: Lane, log: Path, env: dict[str, str], timeout: int | None,
             physical: bool = False) -> tuple[int, float]:
    start = time.monotonic()
    with log.open("wb") as stream:
        stream.write((shlex.join(lane.command) + "\n\n").encode())
        stream.flush()
        try:
            # The physical harness owns its own duration, seat cleanup and
            # text-VT checks. Preserve its controlling TTY and stdin.
            process = subprocess.Popen(lane.command, cwd=ROOT, env=env,
                                       stdin=None if physical else subprocess.DEVNULL,
                                       stdout=stream, stderr=subprocess.STDOUT,
                                       close_fds=True, start_new_session=not physical)
            try:
                status = process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                stream.write(f"\nLane timed out after {timeout}s; retiring owned child group.\n".encode())
                if physical:
                    raise
                stop_own_group(process)
                status = 124
            except KeyboardInterrupt:
                if not physical:
                    stop_own_group(process)
                else:
                    # The existing supervised harness retains control of
                    # cleanup; do not kill unrelated VT/process groups.
                    process.send_signal(signal.SIGINT)
                    process.wait()
                raise
        except OSError as err:
            stream.write(f"Could not execute: {err}\n".encode())
            status = 127
    return status, time.monotonic() - start


def execute(lanes: list[Lane], directory: Path, writer: csv.writer, invoke,
            report=print) -> tuple[int, int, int]:
    state = {}
    passed = failed = skipped = 0
    for lane in lanes:
        log = directory / (lane.name + ".log")
        blocked = [dep for dep in lane.needs if state.get(dep) != "PASS"]
        if blocked:
            result, status, elapsed = "SKIP", "-", 0.0
            reason = "prerequisite did not pass: " + ", ".join(blocked)
            log_name = "-"
            skipped += 1
        else:
            status, elapsed = invoke(lane, log)
            result = "PASS" if status == 0 else "FAIL"
            reason = "" if status == 0 else "see log"
            log_name = str(log)
            if status:
                failed += 1
            else:
                passed += 1
        state[lane.name] = result
        writer.writerow((lane.name, lane.kind, result, status, f"{elapsed:.1f}",
                         lane.prefix, log_name, reason))
        report(f"{lane.name}: {result} ({elapsed:.1f}s)" + (f" [{reason}]" if reason else ""))
    return passed, failed, skipped


def self_test() -> None:
    root = Path("/tmp/rediwm-fixture")
    head = "a" * 40
    lanes = plan(root, head, 2, "ReleaseSafe", "test", root / "logs", True, True)
    assert exact_head(head) and not exact_head("a" * 8)
    names = {lane.name for lane in lanes}
    assert "nested-pixman-input" in names and "model-switcher" in names
    assert "kms-rotations" in names and "physical-bundle-build" in names
    chosen = select_lanes(lanes, ["nested-gles-input", "kms-rotations"])
    assert [x.name for x in chosen] == [
        "native-kms-fixture-build", "kms-rotations", "live-fixtures",
        "live-classic-outer-build", "live-gles-build", "nested-gles-input"]
    assert next(x for x in lanes if x.name == "kms-rotations").prefix.endswith("/kms-fixture")
    assert next(x for x in lanes if x.name == "physical-bundle-build").prefix.endswith("/physical-bundle")
    # One failure skips only its dependent lane. Later independent work still
    # runs, with the real prerequisite reason and exit status in the TSV.
    stream = io.StringIO()
    called = []
    def fake(lane, _):
        called.append(lane.name)
        return (7 if lane.name == "a" else 0), 0.25
    rows = [Lane("a", "fixture", ("false",)),
            Lane("b", "fixture", ("true",), needs=("a",)),
            Lane("c", "fixture", ("true",))]
    assert execute(rows, root, csv.writer(stream, delimiter="\t", lineterminator="\n"), fake,
                   report=lambda _: None) == (1, 1, 1)
    assert called == ["a", "c"] and "b\tfixture\tSKIP\t-" in stream.getvalue()
    try:
        select_lanes(lanes, ["missing"])
        raise AssertionError("unknown lane accepted")
    except ValueError:
        pass
    print("PASS: plan, dependency closure, separate prefixes, pin format, failure/skip/continuation TSV")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", help="exact clean 40-character commit SHA")
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--optimize", choices=("Debug", "ReleaseSafe"), default="ReleaseSafe")
    parser.add_argument("--logs", type=Path, default=Path.home() / "rediwm-clint-window-acceptance")
    parser.add_argument("--live", action="store_true", help="opt in to isolated real nested UI/pixel/idle lanes")
    parser.add_argument("--prepare-physical", action="store_true", help="build separate private app-inclusive prefix, no physical launch")
    parser.add_argument("--only", action="append", help="select lane(s) and prerequisites")
    parser.add_argument("--list", action="store_true", help="list planned lanes without building")
    parser.add_argument("--build-timeout", type=int, default=1800, help="per build/compile lane limit (seconds)")
    parser.add_argument("--test-timeout", type=int, default=600, help="per non-build automated lane limit (seconds)")
    parser.add_argument("--physical-card", help="separate supervised idle from spare local VT, e.g. /dev/dri/card1")
    parser.add_argument("--physical-prefix", type=Path, help="exact prior physical-bundle prefix printed by this batch")
    parser.add_argument("--physical-duration", type=int, default=140, help="bounded idle harness duration, 140–600 seconds")
    parser.add_argument("--self-test", action="store_true", help="test orchestration without a checkout/build")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return 0
    try:
        if args.jobs < 1 or args.build_timeout < 60 or args.test_timeout < 30:
            raise ValueError("Use positive jobs and timeout limits >= 60s/30s.")
        if args.physical_card and (args.live or args.prepare_physical or args.only):
            raise ValueError("Physical idle is a separate explicit invocation, not a live/nested lane.")
        if bool(args.physical_prefix) != bool(args.physical_card):
            raise ValueError("--physical-card and --physical-prefix must be given together.")
        if not 140 <= args.physical_duration <= 600:
            raise ValueError("--physical-duration must be 140–600s")
        if args.list:
            if args.physical_card:
                print("physical-idle: physical-supervised-idle (spare local VT only)")
            else:
                for lane in select_lanes(plan(ROOT, args.head or "0" * 40, args.jobs,
                                              args.optimize, "plan", args.logs, args.live,
                                              args.prepare_physical), args.only):
                    print(lane.name + "\t" + lane.kind)
            return 0
        check_pin(args.head or "")
        actual = args.head.lower()
        logs = args.logs.resolve()
        if logs.is_relative_to(ROOT):
            raise ValueError("Place logs outside the worktree so the source stays clean.")
        if args.physical_card:
            prefix = args.physical_prefix.resolve()
            if not prefix.is_relative_to(ROOT / "zig-out/native-window-acceptance") or prefix.name != "physical-bundle":
                raise ValueError("Use this batch's private physical-bundle prefix.")
            stamp = prefix / ".native-qualification-head"
            if not stamp.is_file() or stamp.read_text().strip() != actual:
                raise ValueError("Build the exact private physical bundle in the automated batch first.")
            if os.getuid() == 0 or not sys.stdin.isatty() or os.environ.get("SSH_CONNECTION"):
                raise ValueError("Run as your normal user on a spare local text VT; never sudo or SSH.")
            if not re.fullmatch(r"/dev/tty[1-9]\d*", os.ttyname(sys.stdin.fileno())):
                raise ValueError("Not a spare local text VT.")
            if os.environ.get("XDG_SESSION_TYPE") not in (None, "", "tty"):
                raise ValueError("Do not run physical qualification inside a graphical session.")
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
    logs.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    directory = Path(tempfile.mkdtemp(prefix=f"{actual[:8]}-{stamp}-", dir=logs))
    print(f"HEAD {actual}\nLogs {directory}", flush=True)
    physical = bool(args.physical_card)
    if physical:
        lanes = [Lane("physical-idle", "physical-supervised-idle",
                      (PY, str(SCRIPT / "hardware_smoke.py"), "--head", actual,
                       "--prefix", str(prefix), "--card", args.physical_card, "--supervised",
                       "--xwayland-gl", "--idle-benchmark", "--duration", str(args.physical_duration)),
                      str(prefix))]
    else:
        try:
            lanes = select_lanes(plan(ROOT, actual, args.jobs, args.optimize, directory.name,
                                      directory, args.live, args.prepare_physical), args.only)
        except ValueError as error:
            parser.error(str(error))
        # The existing real nested fixture requires checkout-local zig-out/bin.
        # Refuse to overwrite a pre-existing build from outside this batch.
        if any(lane.name == "live-classic-outer-build" for lane in lanes):
            out = ROOT / "zig-out"
            marker = out / ".window-acceptance-outer"
            expected = str(ROOT) + "\n"
            if (out / "bin/rediwm").exists() and (not marker.is_file() or marker.read_text() != expected):
                parser.error("Existing classic build is not owned by this acceptance batch; use a separate clean worktree.")
            out.mkdir(exist_ok=True)
            marker.write_text(expected)
    summary = directory / "summary.tsv"
    try:
        with summary.open("w", newline="") as stream, tempfile.TemporaryDirectory(
                prefix="rwm-wa-", dir="/tmp") as profile:
            writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
            writer.writerow(("lane", "evidence", "status", "exit", "seconds", "prefix", "log", "reason"))
            env = ({key: value for key, value in os.environ.items()
                    if not key.startswith(("REDIWM_", "WLR_"))}
                   if physical else private_environment(Path(profile)))
            def invoke(lane, log):
                print(f"Running {lane.name} ({lane.kind})", flush=True)
                status, elapsed = run_lane(lane, log, env,
                                           None if physical else args.build_timeout if lane.build else args.test_timeout,
                                           physical)
                if status:
                    print(excerpt(log), flush=True)
                return status, elapsed
            def report(message):
                stream.flush()
                print(message, flush=True)
            passed, failed, skipped = execute(lanes, directory, writer, invoke, report)
    except KeyboardInterrupt:
        print(f"Interrupted; partial results: {summary}", flush=True)
        return 130
    print(f"{passed} passed, {failed} failed, {skipped} prerequisite skips; {summary}")
    if not physical:
        for lane in lanes:
            if lane.name == "physical-bundle-build":
                print("Private physical bundle (check PASS in TSV): " + lane.prefix)
        print("Manual/physical checks NOT implied: see tests/native_scene/window_acceptance.md")
    return int(failed != 0 or skipped != 0)


if __name__ == "__main__":
    raise SystemExit(main())
