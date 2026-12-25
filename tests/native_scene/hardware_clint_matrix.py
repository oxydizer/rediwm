#!/usr/bin/env python3
"""Rerun independent and combined qualification lanes on one exact Clint build.

Each child retains its original physical gate and ends its private session when
the scripted workload ends. The watchdog duration is not a sleep. No sudo by
default: the optional AMD trace lane uses an isolated tracefs instance.
"""
import argparse
from pathlib import Path
import subprocess
import sys


def lanes(driver_trace):
    smoke = "hardware_smoke.py"
    return {
        "idle": [(smoke, "--supervised", "--xwayland-gl", "--idle-benchmark",
                  "--late-schedule", "--adaptive-reserve", "--duration", "140")],
        "resize": [("hardware_resize_compare.py", "--damage-repair", "--gpu-timing"),
                   (smoke, "--supervised", "--overlay-resize-benchmark", "damage",
                    "--resize-scene", "complex", "--repair-proof", "--duration", "45")],
        "padded": [("hardware_amd_validation_compare.py", "--padded", "--integrated-repair",
                    *(() if driver_trace else ("--ioctl-only",)))],
        "layers": [("hardware_overlay_background_compare.py",),
                   ("hardware_overlay_background_compare.py", "--changing-background", "--damage")],
        "drag": [("hardware_overlay_schedule_compare.py", "--integrated-comparison")],
        "record": [(smoke, "--supervised", "--xwayland-gl", "--benchmark", "--gpu-capture",
                    "--capture-grid", "--profile-move-latency", "--phase-sweep",
                    "--late-schedule", "--profile-kms-fence", "--duration", "90")],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", required=True, type=Path)
    parser.add_argument("--card", required=True)
    parser.add_argument("--driver-trace", action="store_true",
                        help="Request real AMD check timing instead of ioctl-only timing")
    parser.add_argument("--only", action="append", choices=tuple(lanes(False)),
                        help="Run selected named lanes; repeat as needed")
    args = parser.parse_args()
    common = ["--head", args.head, "--prefix", str(args.prefix), "--card", args.card]
    available = lanes(args.driver_trace)
    failures = []
    for name in dict.fromkeys(args.only or available):
        for index, (script, *flags) in enumerate(available[name], 1):
            print(f"clint-matrix-start lane={name} run={index}", flush=True)
            code = subprocess.run([sys.executable, str(Path(__file__).with_name(script)), *common, *flags]).returncode
            print(f"clint-matrix-{'PASS' if code == 0 else 'FAIL'} lane={name} run={index} exit={code}", flush=True)
            if code:
                failures.append(f"{name}:{index}")
    print(f"clint-matrix-{'FAIL' if failures else 'PASS'} failures={','.join(failures) or 'none'}", flush=True)
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
