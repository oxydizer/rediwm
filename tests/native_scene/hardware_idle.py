#!/usr/bin/env python3
"""Physical, quiet desktop/calendar qualification over the inherited IPC.

No client or recorder is launched. Only two fixed calendar actions and
boundary snapshots are sent; there is no IPC polling during the quiet phases.
The wall-clock minute is kept constant so the real clock need not be disabled.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import time
from hardware_workload import Control, process_sample

COUNTERS = (
    "repaints", "renders", "damaged", "shell_updates", "shell_changes",
    "shell_timers", "shell_workers", "shell_idles", "short_arms",
    "publishes", "requests", "attempts", "kept", "modesets", "failed",
    "queued", "completed",
)
FIELDS = (*COUNTERS, "layout_revision", "pending", "menu", "pid")
QUIET = (
    "repaints", "renders", "damaged", "shell_changes", "shell_timers", "short_arms",
    "publishes", "requests", "attempts", "kept", "modesets", "failed",
    "queued", "completed",
)
PHASE_SECONDS = 12
TRANSITION_SECONDS = 2


def parse_snapshot(reply):
    words = reply.split()
    if len(words) != len(FIELDS) + 1 or words[0] != "ok":
        raise RuntimeError(f"idle snapshot refused: {reply}")
    values = dict(zip(FIELDS, map(int, words[1:])))
    if any(value < 0 for value in values.values()) or values["pid"] <= 0:
        raise RuntimeError("invalid idle snapshot")
    return values


def snapshot(control):
    return parse_snapshot(control.ask("idle-sample"))


def delta(before, after, menu):
    if before["pid"] != after["pid"] or before["layout_revision"] != after["layout_revision"]:
        raise RuntimeError("compositor or output layout changed")
    if any(s["menu"] != menu for s in (before, after)):
        raise RuntimeError("menu state invalidates quiet boundary")
    changes = {key: after[key] - before[key] for key in COUNTERS}
    if any(value < 0 for value in changes.values()):
        raise RuntimeError("idle counter reset")
    return changes


def violations(changes):
    return {key: changes[key] for key in QUIET if changes[key] != 0}


def scheduler_sample(pid):
    """Main task switch counts: a proxy, not the number of hardware wakeups."""
    result = {}
    try:
        text = Path(f"/proc/{pid}/task/{pid}/status").read_text()
        for line in text.splitlines():
            key, _, value = line.partition(":")
            if key in ("voluntary_ctxt_switches", "nonvoluntary_ctxt_switches"):
                result[key] = int(value)
    except (OSError, ValueError):
        pass
    return result


def quiet_phase(control, name, menu):
    before = snapshot(control)
    if before["menu"] != menu:
        raise RuntimeError(f"{name}: wrong menu state: {before}")
    pid = before["pid"]
    proc_before = process_sample(pid)
    sched_before = scheduler_sample(pid)
    start_wall = time.time()
    start = time.monotonic()
    time.sleep(PHASE_SECONDS)
    elapsed = time.monotonic() - start
    end_wall = time.time()
    # Sample the scheduler before asking the endpoint to wake once more.
    sched_after = scheduler_sample(pid)
    proc_after = process_sample(pid)
    after = snapshot(control)
    if int(start_wall // 60) != int(end_wall // 60) or abs(end_wall - start_wall - elapsed) > 0.25:
        raise RuntimeError(f"{name}: wall clock changed; repeat the run")
    changes = delta(before, after, menu)
    cpu = proc_after["cpu_s"] - proc_before["cpu_s"]
    switches = {k: sched_after[k] - value for k, value in sched_before.items() if k in sched_after}
    bad = violations(changes)
    if before["pending"] or after["pending"]:
        bad["pending_at_boundary"] = before["pending"] + after["pending"]
    report = dict(phase=name, duration_s=round(elapsed, 3), cpu_s=round(cpu, 3),
                  mean_core_percent=round(100 * cpu / elapsed, 3),
                  main_task_switches=switches, counters=changes, violations=bad)
    print("idle-phase=" + json.dumps(report, sort_keys=True), flush=True)
    return after, not report["violations"]


def check_transition(before, after, menu):
    if (after["menu"] != menu or after["pending"] or before["pid"] != after["pid"] or
            before["layout_revision"] != after["layout_revision"] or after["completed"] <= before["completed"]):
        raise RuntimeError("calendar transition did not reach scanout")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fd", required=True, type=int)
    args = parser.parse_args()
    control = Control(args.fd)
    reports = []
    try:
        time.sleep(12)  # wallpaper, catalog, startup service and animations
        snapshot(control)
        # Reserve a single wall-clock minute for all three quiet phases.
        # The test ends before either of the minute-resolution clocks changes.
        second = time.time() % 60
        delay = 5 - second if second < 5 else 65 - second if second > 12 else 0
        if delay:
            print(f"idle-wait-for-clock seconds={delay:.3f}", flush=True)
            time.sleep(delay)
        print("idle-ready: do not touch pointer/keyboard; no active client", flush=True)
        end, ok = quiet_phase(control, "desktop", 0)
        reports.append(ok)
        control.expect("idle-open-calendar")
        time.sleep(TRANSITION_SECONDS)
        check_transition(end, snapshot(control), 1)
        end, ok = quiet_phase(control, "calendar-open", 1)
        reports.append(ok)
        control.expect("idle-close-calendar")
        time.sleep(TRANSITION_SECONDS)
        check_transition(end, snapshot(control), 0)
        _, ok = quiet_phase(control, "calendar-closed", 0)
        reports.append(ok)
    finally:
        control.close()
    if not all(reports) or len(reports) != 3:
        print("idle-FAIL: unnecessary render, primary submission or shell timer", flush=True)
        return 1
    print("idle-PASS: all three quiet phases had zero rendering, submissions and shell timer wakes", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
