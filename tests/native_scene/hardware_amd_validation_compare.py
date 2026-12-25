#!/usr/bin/env python3
"""Compare position-only and size-changing AMD validation on private KMS."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

from hardware_overlay_drag import HZ, SECONDS
from hardware_resize import STEPS


def fields(line):
    return dict(word.split("=", 1) for word in line.split() if "=" in word)


def one(rows, prefix):
    matches = [row for row in rows if row.startswith(prefix)]
    if len(matches) != 1:
        raise RuntimeError(f"missing or repeated {prefix} result")
    return fields(matches[0])


def compare(reports, ioctl_only):
    results = {}
    geometry = []
    for kind, expected in (("position", HZ * SECONDS), ("resize", STEPS)):
        rows = reports[kind]
        result = one(rows, "amd-validation-PASS ")
        kms = one(rows, "clint-kms ")
        ready = one(rows, "drag-ready " if kind == "position" else "resize-workload ")
        geometry.append((kms["head"], kms["connector"], kms["refresh_mhz"], ready["output"]))
        samples = int(result["samples"])
        evidence = "ioctl-only" if ioctl_only else "driver"
        if (result["mode"] != kind or result["evidence"] != evidence or samples * 100 < expected * 90 or
                samples * 100 > expected * 110 or (not ioctl_only and int(result["driver_samples"]) != samples)):
            raise RuntimeError(f"{kind}: insufficient or mismatched validation samples")
        metric = "ioctl" if ioctl_only else "driver"
        distribution = tuple(float(result[f"{metric}_{name}_us"]) for name in ("p50", "p95", "max"))
        if not 0 <= distribution[0] <= distribution[1] <= distribution[2] or distribution[0] <= 0:
            raise RuntimeError(f"{kind}: invalid elapsed validation distribution")
        results[kind] = (samples, distribution)
    a, b = results["position"], results["resize"]
    if geometry[0] != geometry[1] or min(a[0], b[0]) * 100 < max(a[0], b[0]) * 90:
        raise RuntimeError("different physical output or unequal sampled workloads")
    metric = "ioctl-only" if ioctl_only else "driver"
    print(f"amd-validation-comparison-PASS evidence={metric} position_samples={a[0]} resize_samples={b[0]} "
          f"position_p50_us={a[1][0]:.3f} resize_p50_us={b[1][0]:.3f} "
          f"position_p95_us={a[1][1]:.3f} resize_p95_us={b[1][1]:.3f} "
          f"position_max_us={a[1][2]:.3f} resize_max_us={b[1][2]:.3f} "
          f"p50_ratio={b[1][0]/a[1][0]:.3f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--card", required=True)
    parser.add_argument("--ioctl-only", action="store_true", help="No privileged tracing; elapsed atomic ioctl only")
    parser.add_argument("--reverse", action="store_true")
    args = parser.parse_args()
    modes = ("resize", "position") if args.reverse else ("position", "resize")
    print(f"amd-validation-kernel={os.uname().release} evidence={'ioctl-only' if args.ioctl_only else 'driver'}", flush=True)
    if not args.ioctl_only:
        # One explicit authentication step on the spare VT before any work.
        # All later tracefs operations use sudo -n. Never run this script as root.
        if os.getuid() == 0 or subprocess.run(["/usr/bin/sudo", "-v"]).returncode:
            parser.error("run as the normal user with sudo access to private tracefs")
    reports = {}
    failed = False
    for kind in modes:
        print(f"=== AMD atomic validation: {kind} ===", flush=True)
        command = [sys.executable, str(Path(__file__).with_name("hardware_smoke.py")),
                   "--head", args.head, "--prefix", str(args.prefix), "--card", args.card,
                   "--supervised", "--duration", "45", "--amd-validation", "ioctl" if args.ioctl_only else "trace"]
        command += ["--overlay-drag-benchmark", "reuse", "--xwayland-gl"] if kind == "position" else ["--overlay-resize-benchmark", "capacity"]
        reports[kind] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                if line.startswith(("amd-validation-PASS ", "clint-kms ", "drag-ready ", "resize-workload ")):
                    reports[kind].append(line.rstrip("\n"))
            code = child.wait()
        if code:
            print(f"amd-validation-mode-FAIL kind={kind} exit={code}", flush=True)
            failed = True
    if failed:
        return 1
    try:
        compare(reports, args.ioctl_only)
    except (RuntimeError, KeyError, ValueError) as err:
        print(f"amd-validation-comparison-FAIL: {err}", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
