#!/usr/bin/env python3
"""Compare immediate, fixed-5ms, and adaptive matched physical overlay drags."""
import argparse
from pathlib import Path
import subprocess
import sys


def fields(row):
    return dict(word.split("=", 1) for word in row.split()[1:] if "=" in word)


def compare(reports, qualified=True):
    rows = {}
    workloads = []
    for mode, lines in reports.items():
        ready = [fields(line) for line in lines if line.startswith("drag-ready ")]
        phases = [fields(line.replace("drag-phase=", "drag-phase label=", 1)) for line in lines if line.startswith("drag-phase=")]
        if len(ready) != 1 or len(phases) != 3:
            raise RuntimeError(f"{mode}: missing output or workload phases")
        workloads.append((ready[0]["output"], ready[0]["fixture"], ready[0]["hz"], ready[0]["path"],
                          tuple((phase["label"], phase["requests"], phase["content_updates"]) for phase in phases)))
        values = [fields(line) for line in lines if line.startswith("clint-move-latency ") and "recording=0 " in line]
        cpu = [fields(line) for line in lines if line.startswith("drag-compositor-cpu_s=")]
        atomic = [fields(line) for line in lines if line.startswith("drag-atomic-PASS ")]
        if not values or len(cpu) != 1 or len(atomic) != (0 if mode == "legacy" else 1):
            raise RuntimeError(f"{mode}: incomplete latency/CPU/atomic evidence")
        # hardware_smoke prints the latency summary after its gate, once.
        if any(value != values[0] for value in values):
            raise RuntimeError(f"{mode}: inconsistent latency summaries")
        v = values[0]
        rows[mode] = v
        cpu_value = next(line.split()[0].split("=")[1] for line in lines if line.startswith("drag-compositor-cpu_s="))
        print(f"drag-schedule-result mode={mode} requests={v['requests']} presented={v['presented']} "
              f"coalesced={v['coalesced']} cpu_s={cpu_value} mean_us={v['ipc_mean_us']} "
              f"p95_us={v['ipc_p95_upper_us']} p99_us={v['ipc_p99_upper_us']} max_us={v['ipc_max_us']} "
              f"late_targets={atomic[0]['later'] if atomic else 'unmeasured'} unclassified_targets={atomic[0]['unclassified'] if atomic else 'unmeasured'}", flush=True)
    if len(set(workloads)) != 1 or len({v["requests"] for v in rows.values()}) != 1:
        raise RuntimeError("different request counts across modes")
    if qualified:
        print("drag-schedule-comparison-PASS: matched workloads and accounted presentations", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", required=True, type=Path)
    parser.add_argument("--card", required=True)
    parser.add_argument("--reverse", action="store_true")
    comparison = parser.add_mutually_exclusive_group()
    comparison.add_argument("--adaptive-policy-comparison", action="store_true", help="Strict versus uncertainty-aware adaptive, omit fixed and immediate")
    comparison.add_argument("--guard-comparison", action="store_true", help="Compare uncertainty-aware 2ms and 4ms readiness slack")
    comparison.add_argument("--integrated-comparison", action="store_true", help="Immediate overlay versus adaptive-aware with combined repair and layer reuse")
    args = parser.parse_args()
    modes = (["legacy", "immediate", "adaptive-aware"] if args.integrated_comparison else ["adaptive-aware", "adaptive-guard4"] if args.guard_comparison else
             ["adaptive", "adaptive-aware"] if args.adaptive_policy_comparison else ["immediate", "fixed", "adaptive"])
    reports = {}
    failed = False
    for mode in reversed(modes) if args.reverse else modes:
        print(f"=== Overlay drag scheduling: {mode} ===", flush=True)
        command = [sys.executable, str(Path(__file__).with_name("hardware_smoke.py")),
                   "--head", args.head, "--prefix", str(args.prefix), "--card", args.card, "--supervised",
                   "--xwayland-gl", "--overlay-drag-benchmark", "legacy" if mode == "legacy" else "reuse", "--duration", "70"]
        if mode != "legacy":
            command += ["--overlay-drag-schedule", mode]
        if args.integrated_comparison and mode == "adaptive-aware":
            command.append("--integrated-repair")
        reports[mode] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                if line.startswith(("drag-ready ", "drag-phase=", "drag-compositor-cpu_s=", "clint-move-latency ", "drag-atomic-PASS ")):
                    reports[mode].append(line.rstrip("\n"))
            code = child.wait()
        if code:
            print(f"drag-schedule-mode-FAIL mode={mode} exit={code}", flush=True)
            failed = True
    try:
        compare(reports, not failed)
    except (RuntimeError, ValueError, KeyError) as err:
        print(f"drag-schedule-comparison-FAIL: {err}", flush=True)
        return 1
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
