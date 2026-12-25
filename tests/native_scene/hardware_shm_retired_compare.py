#!/usr/bin/env python3
"""Short matched immutable SHM full/retired controls and separate pixel proof."""
import argparse
from pathlib import Path
import subprocess
import sys
from hardware_resize import gpu_pass_values
from hardware_shm_upload import coverage, actual_coverage, retired_coverage


def one(lines, prefix):
    rows = [row for row in lines if row.startswith(prefix)]
    if len(rows) != 1:
        raise RuntimeError(f"expected one {prefix} receipt")
    return rows[0]


def fields(line):
    return dict(word.split("=", 1) for word in line.split()[1:])


def compare(reports):
    results = {}
    for mode in ("small-base", "small-retired", "full-base", "full-retired", "proof"):
        lines = reports[mode]
        damage = "full" if mode.startswith("full") else "small"
        enabled = mode.endswith("-retired") or mode == "proof"
        proof = mode == "proof"
        fixture = fields(one(lines, "shm-fixture-PASS "))
        workload = fields(one(lines, "shm-workload-PASS "))
        if (fixture != {"updates": "240", "width": "320", "height": "240",
                        "patch_pixels": "256" if damage == "small" else "76800"} or
                workload["mode"] != damage or workload["updates"] != "240"):
            raise RuntimeError(f"{mode}: unmatched fixed client fixture")
        probe_rows = [one(lines, "clint-shm-upload ")]
        actual_rows = [one(lines, "clint-shm-actual ")]
        coverage(probe_rows, damage)
        actual_coverage(probe_rows, actual_rows, damage, enabled, proof, enabled)
        actual = fields(actual_rows[0])
        if enabled:
            retired_coverage([one(lines, "clint-shm-retired ")], actual_rows, damage, proof)
        if proof:
            if any(row.startswith("clint-resize-gpu ") for row in lines):
                raise RuntimeError("pixel readback proof contaminated GPU timing")
            print(f"shm-retired-proof-PASS proofs={actual['proofs']} failed={actual['proof_failed']}", flush=True)
            continue
        gpu = gpu_pass_values([row for row in lines if row.startswith("clint-resize-gpu")])
        primary = gpu["primary"]
        if primary["samples"] < 235 or any(gpu[k]["samples"] for k in ("window", "background", "proof")):
            raise RuntimeError(f"{mode}: unmatched GPU workload")
        result = (float(workload["cpu_s"]), primary["total_ns"] / 1e6,
                  primary["samples"], int(actual["actual_bytes"]), int(actual["partial"]))
        results[mode] = result
        print(f"shm-retired-result mode={mode} cpu_s={result[0]:.3f} gpu_ms={result[1]:.3f} "
              f"gpu_samples={result[2]} actual_bytes={result[3]} partial={result[4]}", flush=True)
    for damage in ("small", "full"):
        base, optimized = (results[f"{damage}-{suffix}"] for suffix in ("base", "retired"))
        if min(base[2], optimized[2]) * 100 < max(base[2], optimized[2]) * 95:
            raise RuntimeError(f"{damage}: primary GPU sample count differs by more than 5%")
        print(f"shm-retired-comparison-PASS mode={damage} base_cpu_s={base[0]:.3f} retired_cpu_s={optimized[0]:.3f} "
              f"base_gpu_ms={base[1]:.3f} retired_gpu_ms={optimized[1]:.3f} "
              f"base_upload_bytes={base[3]} retired_upload_bytes={optimized[3]} "
              f"upload_change_percent={(optimized[3]/base[3]-1)*100:+.2f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--card", required=True)
    parser.add_argument("--reverse", action="store_true")
    args = parser.parse_args()
    modes = ["small-base", "small-retired", "full-base", "full-retired"]
    if args.reverse:
        modes.reverse()
    modes.append("proof")
    reports = {}
    failed = False
    for mode in modes:
        print(f"=== SHM retirement: {mode} ===", flush=True)
        damage = "full" if mode.startswith("full") else "small"
        command = [sys.executable, str(Path(__file__).with_name("hardware_smoke.py")),
                   "--head", args.head, "--prefix", str(args.prefix), "--card", args.card, "--supervised",
                   "--overlay-resize-benchmark", "legacy", "--shm-probe", damage, "--duration", "40"]
        if mode.endswith("-retired") or mode == "proof":
            command.append("--shm-retired")
        if mode == "proof":
            command.append("--shm-partial-proof")
        reports[mode] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                if line.startswith(("shm-fixture-PASS ", "shm-workload-PASS ", "clint-shm-", "clint-resize-gpu")):
                    reports[mode].append(line.rstrip("\n"))
            code = child.wait()
        if code:
            print(f"shm-retired-mode-FAIL mode={mode} exit={code}", flush=True)
            failed = True
    if failed:
        return 1
    try:
        compare(reports)
    except (RuntimeError, KeyError, ValueError) as err:
        print(f"shm-retired-comparison-FAIL: {err}", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
