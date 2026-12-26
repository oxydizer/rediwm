#!/usr/bin/env python3
"""Run one pinned Clint build through the morning physical qualification.

Use from the spare local VT after the ReleaseSafe build and resize fixture.
Each child uses its own private session and retains its existing strict gates.
No child build runs during a timing workload. Keep the full transcript; the
summary TSV records each failed child too. Select lanes with repeated --only.
"""
from __future__ import annotations

import argparse
import csv
import os
from datetime import datetime, timezone
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from hardware_clint_matrix import lanes as cumulative_lanes

ROOT = Path(__file__).resolve().parents[2]
SMOKE = "hardware_smoke.py"


def lanes(driver_trace: bool) -> dict[str, list[tuple[str, ...]]]:
    previous = cumulative_lanes(driver_trace)
    return {
        "idle": previous["idle"],
        "schedule": [("hardware_overlay_schedule_compare.py", "--writer-floor-comparison")],
        "primary": [("hardware_primary_modifier.py", "--reverse")],
        "overlay": [("hardware_overlay_modifier.py",)],
        "shm": [("hardware_shm_retired_compare.py",),
                (SMOKE, "--supervised", "--overlay-resize-benchmark", "legacy", "--duration", "40",
                 "--shm-probe", "small", "--shm-partial")],
        "padded": previous["padded"],
        # Compatible opt-in paths in the same physical run. Keep the primary
        # explicitly LINEAR here as required by the overlay experiment.
        "combined": [(SMOKE, "--supervised", "--overlay-resize-benchmark", "capacity",
                      "--resize-scene", "complex", "--duration", "45", "--integrated-repair",
                      "--overlay-modifier", "0x0200000000401901", "--overlay-modifier-proof")],
        # The expensive independent layer A/B was already physically qualified.
        # Rerun both directions' optimized coverage and both-slot pixel proof
        # on the integrated build, without repeating their full-render controls.
        "layers": [(SMOKE, "--supervised", "--xwayland-gl", "--overlay-drag-benchmark", "reuse",
                    "--overlay-drag-background", "cached", "--duration", "45"),
                   (SMOKE, "--supervised", "--xwayland-gl", "--overlay-drag-benchmark", "reuse",
                    "--overlay-drag-window", "damage-proof", "--duration", "45")],
        "record": previous["record"],
    }


def run_lanes(selected: list[str], available: dict[str, list[tuple[str, ...]]],
              common: list[str], summary: Path) -> int:
    failures = []
    with summary.open("w", newline="") as stream:
        writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
        writer.writerow(("lane", "run", "script", "exit_status", "log"))
        stream.flush()
        for lane in dict.fromkeys(selected):
            for index, (script, *flags) in enumerate(available[lane], 1):
                log_path = summary.with_name(f"{lane}-{index}.log")
                print(f"clint-morning-start lane={lane} run={index} log={log_path}", flush=True)
                with log_path.open("w") as log:
                    try:
                        # Preserve the spare VT on stdin. Only capture output,
                        # and stream it to the transcript as well as this log.
                        with subprocess.Popen([sys.executable, str(Path(__file__).with_name(script)),
                                               *common, *flags], stdout=subprocess.PIPE,
                                              stderr=subprocess.STDOUT, text=True,
                                              errors="replace", bufsize=1) as child:
                            for line in child.stdout:
                                log.write(line)
                                log.flush()
                                print(line, end="", flush=True)
                            code = child.wait()
                    except OSError as error:
                        message = f"clint-morning-child-error script={script} error={error}"
                        print(message, flush=True)
                        print(message, file=log, flush=True)
                        code = 127
                writer.writerow((lane, index, script, code, log_path.name))
                stream.flush()
                print(f"clint-morning-{'PASS' if code == 0 else 'FAIL'} lane={lane} run={index} exit={code}", flush=True)
                if code:
                    failures.append(f"{lane}:{index}")
    print(f"clint-morning-{'FAIL' if failures else 'PASS'} failures={','.join(failures) or 'none'} summary={summary}", flush=True)
    return int(bool(failures))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", required=True, type=Path)
    parser.add_argument("--card", required=True)
    parser.add_argument("--driver-trace", action="store_true",
                        help="Use the optional real AMD trace rather than ioctl-only timing")
    parser.add_argument("--only", action="append", choices=tuple(lanes(False)),
                        help="Run selected lane(s), in order; default is all")
    parser.add_argument("--logs", type=Path, default=Path.home() / "rediwm-native-qualification-logs")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9a-fA-F]{40}", args.head):
        parser.error("--head must be the exact 40-character commit")
    actual = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    if actual != args.head.lower():
        parser.error(f"HEAD mismatch: expected {args.head}, found {actual}")
    if subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT, text=True).strip():
        parser.error("worktree changed: qualify the exact clean revision")
    available = lanes(args.driver_trace)
    selected = args.only or list(available)
    if set(selected) & {"primary", "overlay", "shm", "padded", "combined", "layers"}:
        fixture = ROOT / "zig-out/native-scene/resize-fixture"
        fixture_stamp = fixture.with_suffix(".head")
        if not os.access(fixture, os.X_OK) or not fixture_stamp.is_file() or fixture_stamp.read_text().strip() != actual:
            parser.error("resize fixture not built at this pin; run make -C tests/native_scene resize-fixture")
    prefix = args.prefix.resolve()
    if not prefix.is_relative_to(ROOT / "zig-out") or prefix == ROOT / "zig-out":
        parser.error("--prefix must be inside this checkout's zig-out directory")
    stamp = prefix / ".native-qualification-head"
    if not stamp.is_file() or stamp.read_text().strip() != actual:
        parser.error("The private prefix is not qualified at this pin; run qualification_batch.py first")
    args.logs.mkdir(parents=True, exist_ok=True)
    when = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    directory = Path(tempfile.mkdtemp(prefix=f"{actual[:8]}-clint-morning-{when}-", dir=args.logs))
    common = ["--head", actual, "--prefix", str(prefix), "--card", args.card]
    print(f"clint-morning-head {actual} summary={directory / 'summary.tsv'}", flush=True)
    return run_lanes(selected, available, common, directory / "summary.tsv")


if __name__ == "__main__":
    raise SystemExit(main())
