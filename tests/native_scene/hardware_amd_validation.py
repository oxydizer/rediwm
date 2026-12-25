#!/usr/bin/env python3
"""Private AMD display atomic-check timing, separate from elapsed ioctl time.

The compositor and fixtures remain unprivileged. Only fixed tracefs
operations run through sudo -n, within one fresh instance per workload.
"""
from __future__ import annotations

from contextlib import contextmanager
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
BRACKET = re.compile(r"clint-validation-ioctl kind=(position|resize) begin_ns=(\d+) end_ns=(\d+) result=(-?\d+)")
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
                    "state=%p " not in fmt or (event.endswith("_finish") and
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


def pairs(trace, pid):
    header = re.search(r"entries-in-buffer/entries-written:\s*(\d+)/(\d+)", trace)
    if not header or header[1] != header[2]:
        raise RuntimeError("trace header missing or event buffer lost entries")
    ready = {}
    samples = []
    count = 0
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
        if record[4] == EVENTS[0]:
            if key in ready:
                raise RuntimeError("ambiguous repeated check begin")
            ready[key] = timestamp
        else:
            begin = ready.pop(key, None)
            result = RESULT.search(record[5])
            if begin is None or timestamp < begin or not result:
                raise RuntimeError("unpaired check finish or invalid check result")
            samples.append((begin, timestamp, int(result[1])))
    if ready or count != int(header[1]) or count != 2 * len(samples):
        raise RuntimeError("incomplete trace begin/finish accounting")
    return samples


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
    for row in rows:
        kind, start, end, result = row.groups()
        start, end, result = int(start), int(end), int(result)
        if kind != expected_kind or result or start <= 0 or end <= start or (intervals and start < intervals[-1][1]):
            raise RuntimeError("wrong atomic class, rejected ioctl, or invalid bracket")
        intervals.append((start, end))
    # The whole single grab is measured; size_changes uses client geometry
    # while the ioctl probe sees actual plane dimensions. Allow a small
    # difference for entry and geometry/decoration adjustments, never sparse.
    if expected < 500 or len(intervals) * 100 < expected * 95 or len(intervals) * 100 > expected * 105:
        raise RuntimeError("atomic ioctl sample coverage does not match completed workload")
    ioctls = [end - start for start, end in intervals]
    label = f"amd-validation-PASS mode={expected_kind} evidence={'driver' if mode == 'trace' else 'ioctl-only'} expected={expected} samples={len(ioctls)}"
    label += " " + distribution("ioctl", ioctls)
    if mode == "trace":
        ready = [READY.fullmatch(line) for line in workload.splitlines() if line.startswith("amd-validation-ready ")]
        if len(ready) != 1 or not ready[0]:
            raise RuntimeError("missing compositor PID receipt")
        checks = pairs(trace, int(ready[0][1]))
        durations = []
        used = set()
        for start, end in intervals:
            # Text ftrace timestamps are commonly printed to microseconds.
            # Permit <=1 us rounding at each edge, but require a unique,
            # successfully paired state within the actual ioctl bracket.
            matches = [(i, check) for i, check in enumerate(checks)
                       if check[0] >= start - 1000 and check[1] <= end + 1000]
            if len(matches) != 1 or matches[0][0] in used or matches[0][1][2]:
                raise RuntimeError("ambiguous, failed or missing driver check in measured ioctl")
            index, check = matches[0]
            used.add(index)
            durations.append(check[1] - check[0])
        label += f" driver_samples={len(durations)} trace_checks={len(checks)} " + distribution("driver", durations)
    return label
