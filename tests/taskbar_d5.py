#!/usr/bin/env python3
"""D5 paired headless measurements; never use the host session."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import statistics
import tempfile
import time

from taskbar_contrast import (
    DARK, LIGHT, Options, PROFILES, Run, Session, build_client, tray_controls,
)


def prepare(session, workload):
    output = session.outputs()[0]
    name = output["name"]
    if workload == "move":
        window = session.window("drag", DARK)
        top = output["y"] + output["logical_height"] - 200
        session.place(window, output["x"], top, 240, 200)
        return lambda step: session.ipc.action("move_window_to", {
            "id": window, "x": output["x"] + (step * 37) %
            max(1, output["logical_width"] - 240), "y": top})
    if workload == "swap":
        session.background(LIGHT)
        return lambda step: session.background(DARK if step % 2 == 0 else LIGHT)
    if workload == "hover":
        _, box = tray_controls(session, output)[0]
        x = box["x"] + box["width"] // 2
        y = box["y"] + box["height"] // 2
        return lambda step: session.ipc.move_cursor(x, y if step % 2 == 0 else 10)
    if workload == "reveal":
        return lambda step: session.ipc.move_cursor(
            output["logical_width"] // 2,
            output["logical_height"] - 1 if step % 2 == 0 else output["logical_height"] // 2,
            output=name)
    return lambda step: None


def drive(action, count, interval):
    start = time.monotonic()
    late = 0
    for step in range(count):
        action(step)
        remaining = start + (step + 1) * interval - time.monotonic()
        if remaining > 0:
            time.sleep(remaining)
        else:
            late += 1
    return time.monotonic() - start, late


def measure(run, profile, workload, steps, diagnostic=False):
    session = Session(run, profile, Options(
        animations=True, auto_hide=workload == "reveal"))
    try:
        session.start()
        if session.renderer != "gles2":
            raise RuntimeError(f"expected GLES2, got {session.renderer}")
        action = prepare(session, workload)
        interval = {"idle": 1.0, "move": .1, "swap": 1.0,
                    "hover": .25, "reveal": 1.5}[workload]
        drive(action, 4, interval)
        time.sleep(2)
        log_path = Path(session.log.name)
        before = log_path.read_bytes() if diagnostic else b""
        session.ipc.reset_perf()
        elapsed, late = drive(action, steps, interval)
        perf = session.ipc.get_perf()
        if perf["output_failed_commits"]:
            raise RuntimeError("output commit failed")
        probes = None
        if diagnostic:
            from taskbar_d5_probes import summarize
            probes = summarize(before, log_path.read_bytes()[len(before):])
        return {"probes": probes, "renderer": session.renderer, "scale": profile.scale,
                "workload": workload, "steps": steps, "interval_s": interval,
                "elapsed_s": elapsed, "late_steps": late,
                "perf": perf}
    finally:
        session.close()
        session.discard()


def metrics(row):
    perf = row["perf"]
    work = perf["frame_work"]
    result = {key: perf.get(key) for key in (
        "output_commits", "output_skipped_commits", "glass_reblurs",
        "taskbar_paints", "taskbar_hover_paints", "anim_frames_scheduled")}
    for stage in ("cpu_frame", "projection_cpu", "glass_cpu", "gpu_elapsed",
                  "taskbar_cpu"):
        values = work.get(stage, {})
        available = stage != "gpu_elapsed" or work.get("gpu_timing_available")
        for key in ("p50_ms", "p95_ms", "p99_ms", "total_samples"):
            result[f"{stage}.{key}"] = values.get(key) if available else None
    # These require dedicated instrumentation; do not substitute paint totals.
    for key in ("draw_calls", "adaptive_glyph_draws", "glyph_texture_bytes",
                "additional_scene_nodes", "active_glyph_layers",
                "body_rasterizations", "glyph_rasterizations"):
        result[key] = None
    if row.get("probes") is not None:
        result.update(row["probes"])
        for key in list(result):
            if "." in key:
                result[key] = None  # diagnostic logging perturbs timings
    return result


def compare(rows):
    comparisons = []
    for scale in ("1", "1.5"):
        for workload in ("idle", "move", "swap", "hover", "reveal"):
            groups = {mode: [metrics(row) for row in rows if row["mode"] == mode
                             and row["scale"] == scale and row["workload"] == workload]
                      for mode in ("A", "B")}
            for key in groups["A"][0]:
                values = {}
                for mode, group in groups.items():
                    samples = [entry[key] for entry in group]
                    values[mode] = statistics.median(samples) if all(
                        value is not None for value in samples) else None
                a, b = values["A"], values["B"]
                delta = b - a if a is not None and b is not None else None
                comparisons.append({"scale": scale, "workload": workload,
                                    "metric": key, "A": a, "B": b, "delta": delta,
                                    "relative_percent": 100 * delta / a
                                    if delta is not None and a else None})
    return comparisons


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clock-only", type=Path, required=True)
    parser.add_argument("--tray", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--repeats", type=int, default=3)
    parser.add_argument("--steps", type=int, default=20)
    parser.add_argument("--diagnostic", action="store_true")
    args = parser.parse_args()
    if args.repeats < 2 or args.steps < 2 or args.steps % 2:
        parser.error("need at least two repeats and an even step count >= 2")
    binaries = {"A": args.clock_only.resolve(), "B": args.tray.resolve()}
    hashes = {mode: hashlib.sha256(path.read_bytes()).hexdigest()
              for mode, path in binaries.items()}
    if hashes["A"] == hashes["B"]:
        parser.error("comparison binaries are identical")
    os.environ["REDIWM_TEST_RENDERER"] = "gles2"
    rows = []
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="rediwm-d5-client-") as directory:
        tmp = Path(directory)
        build_client(tmp)
        for profile in (PROFILES["scale1"], PROFILES["scale1.5"]):
            for workload in ("idle", "move", "swap", "hover", "reveal"):
                for repeat in range(args.repeats):
                    for mode in ("AB" if repeat % 2 == 0 else "BA"):
                        run = Run(binaries[mode], tmp / "client", args.output.parent, False)
                        row = measure(run, profile, workload, args.steps, args.diagnostic)
                        row.update(mode=mode, repeat=repeat)
                        rows.append(row)
                        print(mode, profile.scale, workload, repeat,
                              "commits", row["perf"]["output_commits"],
                              "late steps", row["late_steps"], flush=True)
                        args.output.write_text(json.dumps({
                            "backend": "headless", "diagnostic": args.diagnostic, "binary_sha256": hashes,
                            "complete": False, "runs": rows}, indent=2))
    comparisons = compare(rows)
    args.output.write_text(json.dumps({
        "backend": "headless", "diagnostic": args.diagnostic, "binary_sha256": hashes, "complete": True,
        "runs": rows, "comparison": comparisons,
        "aggregation": "median of per-run statistics, not pooled frame percentiles",
    }, indent=2))
    for row in comparisons:
        if row["metric"] in ("cpu_frame.p95_ms", "gpu_elapsed.p95_ms", "output_commits"):
            print(row["scale"], row["workload"], row["metric"],
                  row["A"], row["B"], "delta", row["delta"])


if __name__ == "__main__":
    main()
