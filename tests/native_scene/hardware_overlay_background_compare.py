#!/usr/bin/env python3
"""Compare full vs retained primary background with a changing lifted window."""
import argparse
from pathlib import Path
import subprocess
import sys
from hardware_overlay_drag import HZ, SECONDS


def fields(row):
    return dict(word.split("=", 1) for word in row.split()[1:] if "=" in word)


def one(lines, prefix):
    rows = [line for line in lines if line.startswith(prefix)]
    if len(rows) != 1:
        raise RuntimeError(f"expected one {prefix} receipt")
    return rows[0]


def compare(reports, retain_window=False):
    results = {}
    scenes = []
    changing_counts = []
    retained = "window" if retain_window else "background"
    changing = "background" if retain_window else "window"
    for mode in ("full", "cached"):
        lines = reports[mode]
        panel = fields(one(lines, "resize-background-PASS "))
        phase_row = one(lines, "drag-phase=")
        phase = fields(phase_row)
        if (panel["panels"] != "12" or int(panel["blended_pixels"]) <= 0 or
                int(phase["requests"]) != HZ * SECONDS or phase["content_updates"] != phase["requests"]):
            raise RuntimeError(f"{mode}: incomplete backdrop or changing-client workload")
        one(lines, "resize-background-stable:")
        scenes.append((panel["output"], panel["blended_pixels"], phase["requests"], phase["content_updates"]))
        if phase_row.split()[0] != ("drag-phase=changing-background" if retain_window else "drag-phase=changing"):
            raise RuntimeError(f"{mode}: wrong changing layer")
        result = fields(one(lines, f"drag-{retained}-PASS "))
        cpu = float(one(lines, "drag-compositor-cpu_s=").split()[0].split("=")[1])
        latency = fields(one(lines, "clint-move-latency "))
        results[mode] = float(result["gpu_ms"])
        changing_counts.append(int(result[f"{changing}_samples"]))
        print(f"drag-{retained}-result mode={mode} cpu_s={cpu:.3f} gpu_ms={result['gpu_ms']} "
              f"window_samples={result['window_samples']} background_samples={result['background_samples']} "
              f"reused={result['reused']} mean_us={latency['ipc_mean_us']} p95_us={latency['ipc_p95_upper_us']}", flush=True)
    if (scenes[0] != scenes[1] or not all(v > 0 for v in results.values()) or
            min(changing_counts) * 10 < max(changing_counts) * 9):
        raise RuntimeError("unmatched or empty GPU workload")
    print(f"drag-{retained}-comparison-PASS full_gpu_ms={results['full']:.3f} cached_gpu_ms={results['cached']:.3f} "
          f"change_percent={(results['cached']/results['full']-1)*100:+.1f}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--card", required=True)
    parser.add_argument("--reverse", action="store_true")
    parser.add_argument("--changing-background", action="store_true")
    args = parser.parse_args()
    modes = ["full", "cached"]
    reports = {}
    failed = False
    for mode in reversed(modes) if args.reverse else modes:
        print(f"=== {'Changing-background window' if args.changing_background else 'Changing-window background'}: {mode} ===", flush=True)
        command = [sys.executable, str(Path(__file__).with_name("hardware_smoke.py")),
                   "--head", args.head, "--prefix", str(args.prefix), "--card", args.card, "--supervised",
                   "--xwayland-gl", "--overlay-drag-benchmark", "reuse", "--overlay-drag-window" if args.changing_background else "--overlay-drag-background", mode, "--duration", "45"]
        reports[mode] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                if line.startswith(("resize-background-PASS ", "resize-background-stable:", "drag-phase=", "drag-background-PASS ", "drag-window-PASS ",
                                    "drag-compositor-cpu_s=", "clint-move-latency ")) and "recording=1 " not in line:
                    reports[mode].append(line.rstrip("\n"))
            code = child.wait()
        if code:
            print(f"drag-background-mode-FAIL mode={mode} exit={code}", flush=True)
            failed = True
    if failed:
        return 1
    try:
        compare(reports, args.changing_background)
    except (RuntimeError, KeyError, ValueError) as err:
        print(f"drag-background-comparison-FAIL: {err}", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
