#!/usr/bin/env python3
"""Private AMD display atomic-check timing, separate from elapsed ioctl time.

The compositor and fixtures remain unprivileged. Only fixed tracefs
operations run through sudo -n, within one fresh instance per workload.
"""
from __future__ import annotations

from contextlib import contextmanager
from dataclasses import dataclass
import math
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import time

EVENTS = ("amdgpu_dm_atomic_check_begin", "amdgpu_dm_atomic_check_finish")
# Upstream drivers/gpu/drm/amd/display/amdgpu_dm/amdgpu_dm_trace.h
# (v6.18 and current master) prints state=%p in both events and res in finish.
FMT = re.compile(r"^\s*.*-(\d+)\s+\[\d+\]\s+\S+\s+(\d+)\.(\d{1,9}):\s+(?:amdgpu_dm:)?(amdgpu_dm_atomic_check_(?:begin|finish)):\s+(.*)$")
STATE = re.compile(r"(?:^|\s)state=([0-9a-fA-F]+)(?:\s|$)")
RESULT = re.compile(r"(?:^|\s)res=(-?\d+)(?:\s|$)")
BRACKET = re.compile(r"clint-validation-ioctl kind=(position|resize) begin_ns=(\d+) end_ns=(\d+) result=(-?\d+)(?: plane_changed=([01]))?")
READY = re.compile(r"amd-validation-ready pid=(\d+)")


def privileged(program, *args, data=None, check=True):
    # Never invoke a shell, a script, the test compositor, or a client as root.
    result = subprocess.run(["/usr/bin/sudo", "-n", "--", f"/usr/bin/{program}", *map(str, args)],
                            input=data, text=True, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=10)
    if check and result.returncode:
        raise RuntimeError(f"tracefs {program} failed: {result.stderr.strip()}")
    return result


class Trace:
    def __init__(self, pid):
        self.pid = pid
        self.instance = None

    def write(self, path, value):
        privileged("tee", self.instance / path, data=value + "\n")

    def read(self, path):
        return privileged("cat", self.instance / path).stdout

    def start(self):
        root = next((p for p in (Path("/sys/kernel/tracing"), Path("/sys/kernel/debug/tracing"))
                     if privileged("test", "-d", p / "instances", check=False).returncode == 0), None)
        if root is None:
            raise RuntimeError("tracefs instances unavailable (run sudo -v first; do not mount automatically)")
        path = root / "instances" / f"clint-validation-{os.getpid()}-{secrets.token_hex(8)}"
        privileged("mkdir", path)
        self.instance = path
        print(f"amd-validation-private-instance={path}", flush=True)
        self.write("tracing_on", "0")
        clocks = self.read("trace_clock").replace("[", "").replace("]", "").split()
        if "mono" not in clocks:
            raise RuntimeError("tracefs instance lacks MONOTONIC clock")
        self.write("trace_clock", "mono")
        if "[mono]" not in self.read("trace_clock"):
            raise RuntimeError("tracefs did not select MONOTONIC clock")
        for event in EVENTS:
            directory = f"events/amdgpu_dm/{event}"
            fmt = self.read(f"{directory}/format")
            if ("field:" not in fmt or not re.search(r"field:[^;\n]*\bcommon_pid;", fmt) or not re.search(r"field:[^;\n]*\bstate;", fmt) or
                    "state=%p " not in fmt or
                    any(not re.search(rf"field:[^;\n]*\b{name};", fmt) or f"{name}=%d" not in fmt
                        for name in ("async_update", "allow_modeset")) or
                    (event.endswith("_begin") and
                     (not re.search(r"field:[^;\n]*\blegacy_cursor_update;", fmt) or "legacy_cursor_update=%d" not in fmt)) or
                    (event.endswith("_finish") and
                     (not re.search(r"field:[^;\n]*\bres;", fmt) or "res=%d " not in fmt))):
                raise RuntimeError(f"unsupported installed trace event format: {event}")
            self.write(f"{directory}/filter", f"common_pid == {self.pid}")
            if re.sub(r"\s+", "", self.read(f"{directory}/filter")) != f"common_pid=={self.pid}":
                raise RuntimeError("tracefs did not install exact compositor PID filter")
            self.write(f"{directory}/enable", "1")
        self.write("trace", "")
        self.write("tracing_on", "1")

    def stop(self):
        self.write("tracing_on", "0")
        return self.read("trace")

    def close(self):
        if self.instance is not None:
            path = self.instance
            # Never clear global state or disable anyone else's events.
            try:
                self.write("tracing_on", "0")
            finally:
                privileged("rmdir", path)
                self.instance = None


def worker_arm(runtime, pid, enabled):
    if not enabled:
        return
    print(f"amd-validation-ready pid={pid}", flush=True)
    limit = time.monotonic() + 20
    while not (runtime.parent / "amd-validation-go").is_file():
        if time.monotonic() >= limit:
            raise RuntimeError("AMD validation parent did not arm")
        time.sleep(0.05)


def compositor_pid(report, worker):
    until = time.monotonic() + 12
    while time.monotonic() < until and worker.poll() is None:
        matches = [READY.fullmatch(line) for line in report.read_text(errors="strict").splitlines()]
        matches = [match for match in matches if match]
        if len(matches) > 1:
            raise RuntimeError("ambiguous compositor PID receipt")
        if matches:
            pid = int(matches[0][1])
            status = Path(f"/proc/{pid}/status").read_text()
            name = re.search(r"^Name:\s+(\S+)", status, re.M)
            uid = re.search(r"^Uid:\s+(\d+)\s+(\d+)", status, re.M)
            if not name or not name[1].startswith("rediwm-native") or not uid or any(int(x) != os.getuid() for x in uid.groups()):
                raise RuntimeError("validation PID is not the private unprivileged native compositor")
            return pid
        time.sleep(0.05)
    raise RuntimeError("missing private compositor PID receipt")


@contextmanager
def arm(root, report, worker, mode):
    pid = compositor_pid(report, worker)
    trace = Trace(pid) if mode == "trace" else None
    previous_term = None
    def interrupted(_signal, _frame):
        raise KeyboardInterrupt("AMD validation interrupted")
    try:
        if trace is not None:
            previous_term = signal.signal(signal.SIGTERM, interrupted)
            trace.start()
        (root / "amd-validation-go").touch(exist_ok=False)
        yield
        if trace is not None:
            (root / "amd-validation.trace").write_text(trace.stop())
    finally:
        try:
            if trace is not None:
                trace.close()
        finally:
            if previous_term is not None:
                signal.signal(signal.SIGTERM, previous_term)


@dataclass(frozen=True)
class Check:
    begin: int
    end: int
    result: int
    ordinary: bool


def flag(text, name):
    values = re.findall(rf"(?:^|\s){name}=([01])(?:\s|$)", text)
    if len(values) != 1:
        raise RuntimeError(f"trace event missing unique {name} flag")
    return values[0] == "1"


def pairs(trace, pid, intervals=None):
    header = re.search(r"entries-in-buffer/entries-written:\s*(\d+)/(\d+)", trace)
    if not header or header[1] != header[2]:
        raise RuntimeError("trace header missing or event buffer lost entries")
    pending = None
    samples = []
    count = 0
    outside_legacy_unpaired = 0

    def ignore_unfinished(item):
        # Linux AMD DC sets async_update after its begin trace when
        # legacy_cursor_update is set, and may return without a finish.
        # A known legacy-cursor begin can therefore lack a finish, but
        # never accept this exception within a measured ioctl bracket.
        nonlocal outside_legacy_unpaired
        _, begin, legacy, _ = item
        if (intervals is None or not legacy or
                any(start - 1000 <= begin <= end + 1000 for start, end in intervals)):
            raise RuntimeError("unpaired non-legacy or measured check begin")
        outside_legacy_unpaired += 1

    for line in trace.splitlines():
        if not any(event in line for event in EVENTS):
            continue
        record = FMT.fullmatch(line)
        if not record or int(record[1]) != pid:
            raise RuntimeError("unrecognized trace event or PID filter leak")
        count += 1
        timestamp = int(record[2]) * 1_000_000_000 + int(record[3].ljust(9, "0"))
        state = STATE.search(record[5])
        if not state or not int(state[1], 16):
            raise RuntimeError("trace state pointer unavailable or ambiguous")
        key = (pid, int(state[1], 16))
        async_update = flag(record[5], "async_update")
        allow_modeset = flag(record[5], "allow_modeset")
        if record[4] == EVENTS[0]:
            # The exact PID filter selects one thread: independent checks
            # cannot overlap. A second begin only has an interpretation
            # if the prior legacy cursor check exited without its finish.
            if pending is not None:
                if pending[1] > timestamp:
                    raise RuntimeError("trace check timestamps not monotonic")
                ignore_unfinished(pending)
            legacy = flag(record[5], "legacy_cursor_update")
            pending = (key, timestamp, legacy, not (legacy or async_update or allow_modeset))
        else:
            result = RESULT.search(record[5])
            if pending is None or pending[0] != key or timestamp < pending[1] or not result:
                raise RuntimeError("unpaired check finish or invalid check result")
            samples.append(Check(pending[1], timestamp, int(result[1]),
                                 pending[3] and not (async_update or allow_modeset)))
            pending = None
    if pending is not None:
        ignore_unfinished(pending)
    if count != int(header[1]) or count != 2 * len(samples) + outside_legacy_unpaired:
        raise RuntimeError("incomplete trace event accounting")
    return samples, outside_legacy_unpaired


def percentile(samples, percent):
    ordered = sorted(samples)
    return ordered[max(0, math.ceil(len(ordered) * percent / 100) - 1)] / 1000


def distribution(label, ns):
    return " ".join(f"{label}_{name}_us={percentile(ns, p):.3f}" for name, p in (("p50", 50), ("p95", 95), ("max", 100)))


def summarize(session, workload, trace, mode, expected_kind, expected):
    rows = [BRACKET.fullmatch(line) for line in session.splitlines() if line.startswith("clint-validation-ioctl ")]
    if not rows or not all(rows):
        raise RuntimeError("missing or malformed real atomic ioctl brackets")
    intervals = []
    plane_classes = []
    for row in rows:
        kind, start, end, result, plane_changed = row.groups()
        start, end, result = int(start), int(end), int(result)
        if kind != expected_kind or result or start <= 0 or end <= start or (intervals and start < intervals[-1][1]):
            raise RuntimeError("wrong atomic class, rejected ioctl, or invalid bracket")
        intervals.append((start, end))
        plane_classes.append(None if plane_changed is None else int(plane_changed))
    # The whole single grab is measured; size_changes uses client geometry
    # while the ioctl probe sees actual plane dimensions. Allow a small
    # difference for entry and geometry/decoration adjustments, never sparse.
    if expected < 500 or len(intervals) * 100 < expected * 95 or len(intervals) * 100 > expected * 105:
        raise RuntimeError("atomic ioctl sample coverage does not match completed workload")
    classified = all(value is not None for value in plane_classes)
    if not classified and any(value is not None for value in plane_classes):
        raise RuntimeError("incomplete plane-dimension classification")
    if expected_kind == "position" and classified and any(plane_classes):
        raise RuntimeError("position-only ioctl changed plane dimensions")
    ioctls = [end - start for start, end in intervals]
    label = f"amd-validation-PASS mode={expected_kind} evidence={'driver' if mode == 'trace' else 'ioctl-only'} expected={expected} samples={len(ioctls)}"
    label += " " + distribution("ioctl", ioctls)
    if classified:
        changed = sum(plane_classes)
        label += f" plane_changed_samples={changed} plane_same_samples={len(ioctls)-changed}"
        for value, name in ((0, "same"), (1, "changed")):
            subset = [elapsed for elapsed, klass in zip(ioctls, plane_classes) if klass == value]
            if subset:
                label += " " + distribution(f"ioctl_{name}", subset)
    if mode == "trace":
        ready = [READY.fullmatch(line) for line in workload.splitlines() if line.startswith("amd-validation-ready ")]
        if len(ready) != 1 or not ready[0]:
            raise RuntimeError("missing compositor PID receipt")
        checks, outside_legacy_unpaired = pairs(trace, int(ready[0][1]), intervals)
        durations = []
        used = set()
        for start, end in intervals:
            # Text ftrace timestamps are commonly printed to microseconds.
            # Permit <=1 us rounding at each edge, but require a unique,
            # successfully paired state within the actual ioctl bracket.
            matches = [(i, check) for i, check in enumerate(checks)
                       if check.begin >= start - 1000 and check.end <= end + 1000]
            if (len(matches) != 1 or matches[0][0] in used or matches[0][1].result or
                    not matches[0][1].ordinary):
                raise RuntimeError("ambiguous, failed or missing driver check in measured ioctl")
            index, check = matches[0]
            used.add(index)
            durations.append(check.end - check.begin)
        label += (f" driver_samples={len(durations)} trace_checks={len(checks)} "
                  f"outside_legacy_unpaired={outside_legacy_unpaired} " + distribution("driver", durations))
        if classified:
            for value, name in ((0, "same"), (1, "changed")):
                subset = [elapsed for elapsed, klass in zip(durations, plane_classes) if klass == value]
                if subset:
                    label += " " + distribution(f"driver_{name}", subset)
    return label


def replay_directory(root, kind):
    """Recheck an archived trace; never run a compositor or touch tracefs."""
    from hardware_overlay_drag import HZ, SECONDS, overlay_fields, promotion_coverage
    from hardware_resize import benchmark_coverage

    hardware = (root / "hardware.log").read_text(errors="strict")
    expected_workload = "overlay-drag-reuse" if kind == "position" else "overlay-resize-capacity"
    if [line for line in hardware.splitlines() if line.startswith("Workload: ")] != [f"Workload: {expected_workload}"]:
        raise RuntimeError("archived workload does not match requested validation mode")
    session = (root / "state/rediwm-native/session.log").read_text(errors="strict")
    workload = (root / "workload.log").read_text(errors="strict")
    trace = (root / "amd-validation.trace").read_text(errors="strict")
    receipt = "drag-PASS: " if kind == "position" else "resize-workload-PASS:"
    if len([line for line in workload.splitlines() if line.startswith(receipt)]) != 1:
        raise RuntimeError("archived workload did not complete")
    name = "summary" if kind == "position" else "resize"
    rows = [line for line in session.splitlines() if line.startswith(f"clint-live-overlay {name} ")]
    if len(rows) != 1:
        raise RuntimeError("missing unique overlay completion summary")
    if kind == "position":
        promotion_coverage(rows[0], True, HZ * SECONDS)
    else:
        benchmark_coverage(rows)
    expected = overlay_fields(rows[0])["reused_completed" if kind == "position" else "size_changes"]
    return summarize(session, workload, trace, "trace", kind, expected)


def main():
    import argparse
    parser = argparse.ArgumentParser(description="Recheck previously retained AMD validation logs without privileged tracing.")
    parser.add_argument("--replay", type=Path, required=True)
    parser.add_argument("--kind", choices=("position", "resize"), required=True)
    args = parser.parse_args()
    try:
        result = replay_directory(args.replay, args.kind)
        print("amd-validation-replay: prior trace only; no new physical run")
        print(result)
    except (OSError, RuntimeError, KeyError, ValueError) as err:
        print(f"amd-validation-replay-FAIL: {err}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
