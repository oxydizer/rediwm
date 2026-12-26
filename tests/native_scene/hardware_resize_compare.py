#!/usr/bin/env python3
"""Run matched physical full-primary, damage-primary and overlay resize sessions."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys
from hardware_resize import gpu_coverage, repair_coverage


def unique(rows, pattern):
    matches = [m for row in rows if (m := re.fullmatch(pattern, row))]
    if len(matches) != 1:
        raise RuntimeError(f"missing or repeated comparison evidence: {pattern}")
    return matches[0]


def compare(legacy, capacity, candidate="capacity"):
    results = []
    for rows in (legacy, capacity):
        scene = unique(rows, r"resize-background-PASS panels=12 blended_pixels=(\d+) output=(\d+x\d+)")
        unique(rows, r"resize-background-stable: all 12 presented panels retained")
        unique(rows, r"resize-workload-PASS: fixed trajectory, real client commits and clean release")
        workload = unique(rows, r"resize-workload output=(\d+x\d+) requests=(\d+) hz=(\d+) elapsed_s=([\d.]+) worst_late_ms=([\d.]+)")
        cpu = unique(rows, r"resize-compositor-cpu_s=([\d.]+) elapsed_s=([\d.]+) mean_core_percent=([\d.]+)")
        metrics = unique(rows, r"resize-client-metrics requests=(\d+) changed=(\d+) matched=(\d+) unmatched=(\d+) unmatched_client=(\d+) .*")
        if (scene[2] != workload[1] or workload.group(2, 3) != ("720", "59") or
                metrics[1] != "720" or cpu[2] != workload[4]):
            raise RuntimeError("resize scene or workload mismatch")
        # All-session KMS counters include scene setup and teardown. Keep
        # them separate from the precisely timed client resize interval.
        kms = unique(rows, r"clint-kms (.+)")
        counters = dict(word.split("=", 1) for word in kms[1].split())
        queued, completed, abandoned, gpu, software, failed = (
            int(counters[key]) for key in ("queued", "completed", "abandoned", "gpu", "software", "failed"))
        if not queued or failed or gpu != queued or software or completed + abandoned != queued:
            raise RuntimeError("incomplete or failed GPU KMS accounting")
        # Changed/matched counts are reported, not silently normalized.
        results.append((scene[1], scene[2], float(cpu[1]), int(metrics[2]),
                        int(metrics[3]), float(workload[4]), completed, int(metrics[5])))
    a, b = results
    if a[:2] != b[:2] or abs(a[5] - b[5]) > 0.1:
        raise RuntimeError("A/B output geometry or request duration differs")
    # A slower path may drop configures. That is relevant to correctness,
    # but a CPU ratio at unequal client work would be misleading.
    if a[3:5] != (720, 720) or b[3:5] != (720, 720) or a[7] or b[7] or a[2] <= 0:
        return (f"resize-comparison-INCOMPLETE output={a[1]} "
                f"legacy_cpu_s={a[2]:.3f} {candidate}_cpu_s={b[2]:.3f} "
                f"legacy_changed={a[3]} {candidate}_changed={b[3]} "
                f"legacy_matched={a[4]} {candidate}_matched={b[4]} unequal_or_incomplete_client_work=1")
    return (f"resize-comparison-PASS output={a[1]} panels=12 blended_pixels={a[0]} "
            f"legacy_cpu_s={a[2]:.3f} {candidate}_cpu_s={b[2]:.3f} "
            f"{candidate}_cpu_change_percent={(b[2]/a[2]-1)*100:+.1f} matched=720 "
            f"legacy_session_flips={a[6]} {candidate}_session_flips={b[6]}")


def compare_gpu(legacy, capacity, candidate="capacity"):
    a, b = gpu_coverage(legacy, False), gpu_coverage(capacity, candidate == "capacity")
    total_a = sum(v["total_ns"] for v in a.values())
    total_b = sum(v["total_ns"] for v in b.values())
    if not total_a or not total_b:
        raise RuntimeError("no elapsed GPU work")
    return (f"resize-gpu-comparison-PASS legacy_gpu_ms={total_a/1e6:.3f} "
            f"{candidate}_gpu_ms={total_b/1e6:.3f} change_percent={(total_b/total_a-1)*100:+.1f} "
            f"{candidate}_primary_ms={b['primary']['total_ns']/1e6:.3f} "
            f"{candidate}_window_ms={b['window']['total_ns']/1e6:.3f} "
            f"{candidate}_background_ms={b['background']['total_ns']/1e6:.3f} "
            f"{candidate}_proof_ms={b['proof']['total_ns']/1e6:.3f}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--card", required=True)
    parser.add_argument("--gpu-timing", action="store_true", help="Measure GPU passes separately using elapsed queries")
    parser.add_argument("--reverse", action="store_true", help="Reverse the run order")
    parser.add_argument("--damage-repair", action="store_true", help="Include damage-repaired ordinary primary rendering in the comparison")
    args = parser.parse_args()
    smoke = Path(__file__).with_name("hardware_smoke.py")
    reports, failed = {}, False
    modes = ("legacy", "damage", "capacity") if args.damage_repair else ("legacy", "capacity")
    if args.reverse:
        modes = modes[::-1]
    for mode in modes:
        print(f"\n=== Complex resize: {mode} ===", flush=True)
        command = [sys.executable, str(smoke), "--head", args.head, "--prefix", str(args.prefix),
                   "--card", args.card, "--supervised", "--overlay-resize-benchmark", mode,
                   "--resize-scene", "complex", "--duration", "45"]
        if args.gpu_timing:
            command.append("--profile-resize-gpu")
        reports[mode] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                if line.startswith(("resize-background-", "resize-workload", "resize-client-metrics",
                                    "resize-compositor-cpu_s=", "clint-kms ", "clint-resize-gpu ", "clint-resize-gpu-pass ", "clint-kms-repair ")):
                    reports[mode].append(line.rstrip("\n"))
            code = child.wait()
        if code:
            print(f"resize-comparison: {mode} failed with exit {code}", flush=True)
            failed = True
    if failed:
        return 1
    try:
        if args.damage_repair:
            repair_coverage([row for row in reports["damage"] if row.startswith("clint-kms-repair ")])
            result = compare(reports["legacy"], reports["damage"], "damage")
            print(result, flush=True)
            if not result.startswith("resize-comparison-PASS"):
                return 1
            if args.gpu_timing:
                print(compare_gpu(reports["legacy"], reports["damage"], "damage"), flush=True)
        result = compare(reports["legacy"], reports["capacity"])
        print(result, flush=True)
        if not result.startswith("resize-comparison-PASS"):
            return 1
        if args.gpu_timing:
            print(compare_gpu(reports["legacy"], reports["capacity"]), flush=True)
        return 0
    except (RuntimeError, ValueError, KeyError) as err:
        print(f"resize-comparison-FAIL: {err}", flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
