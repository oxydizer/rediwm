#!/usr/bin/env python3
"""Compare actual linear/tiled ARGB overlay snapshots with linear background."""
from __future__ import annotations

import argparse
from pathlib import Path
import subprocess
import sys
from hardware_resize_compare import compare
from hardware_resize import gpu_coverage
from hardware_primary_modifier import fields


def coverage(rows, mode, proof=False):
    wanted = 0 if mode == "linear" else int(mode, 16)
    alloc = fields(rows, "clint-overlay-modifier allocation ")
    presented = fields(rows, "clint-overlay-modifier presented ")
    checked = fields(rows, "clint-overlay-modifier proof ")
    if (int(alloc["requested"], 16) != wanted or int(presented["modifier"], 16) != wanted or
            int(alloc["background_modifier"], 16) or int(alloc["fallback"]) or int(presented["mixed"]) or
            int(presented["failed"]) or int(checked["failed"]) or
            any(row.startswith("clint-overlay-modifier fallback ") for row in rows)):
        raise RuntimeError("modifier was not retained, fallback, background mismatch or readback failure")
    if wanted:
        if not int(alloc["tiled"]) or int(alloc["linear"]):
            raise RuntimeError("tiled allocation evidence mismatched")
    elif not int(alloc["linear"]) or int(alloc["tiled"]):
        raise RuntimeError("linear allocation evidence mismatched")
    if min(int(presented["slot0"]), int(presented["slot1"])) < 300 or min(int(presented["readback0"]), int(presented["readback1"])) < 5:
        raise RuntimeError("insufficient actual overlay presentation and 1:1 readbacks on both slots")
    resize = fields(rows, "clint-live-overlay resize ")
    if (int(resize["completed"]) != int(presented["slot0"]) + int(presented["slot1"]) or
            int(resize["accepted"]) != int(resize["completed"]) or int(resize["rejected"]) or int(resize["readback_failed"])):
        raise RuntimeError("incomplete overlay resize presentation accounting")
    alpha_fields = ("translucent0", "translucent1", "transparent0", "transparent1", "padding0", "padding1")
    if proof:
        if min(int(checked["slot0"]), int(checked["slot1"])) < 8 or min(int(checked[key]) for key in alpha_fields) <= 0:
            raise RuntimeError("insufficient both-slot exact ARGB, alpha or padding proof")
    elif any(int(checked[key]) for key in ("slot0", "slot1", *alpha_fields)):
        raise RuntimeError("sampled pixel proof contaminated timed run")
    kms = fields(rows, "clint-kms ")
    target = fields(rows, "clint-kms-target ")
    n = int(kms["completed"])
    if (int(kms["queued"]) != n or int(kms["gpu"]) != n or int(kms["software"]) or int(kms["bypass"]) or
            int(kms["abandoned"]) or int(kms["failed"])):
        raise RuntimeError("incomplete or failed GPU presentation accounting")
    if (int(target["eligible"]) + int(target["unclassified"]) != n or
            sum(int(target[k]) for k in ("matched", "later", "earlier", "abandoned")) != int(target["eligible"]) or
            int(target["query_failed"]) or int(target["abandoned"]) or int(target["eligible"]) < 650):
        raise RuntimeError("incomplete KMS target accounting")
    return (f"overlay-modifier-PASS modifier={wanted:x} background=linear overlays={resize['completed']} "
            f"slot0={presented['slot0']} slot1={presented['slot1']} readbacks={presented['readback0']},{presented['readback1']} "
            f"proof0={checked['slot0']} proof1={checked['slot1']} translucent={checked['translucent0']},{checked['translucent1']} "
            f"transparent={checked['transparent0']},{checked['transparent1']} padding={checked['padding0']},{checked['padding1']} matched={target['matched']} "
            f"later={target['later']} earlier={target['earlier']} unclassified={target['unclassified']} fallback=0")


def compare_gpu(linear, tiled):
    a, b = gpu_coverage(linear, True), gpu_coverage(tiled, True)
    total_a, total_b = (sum(v["total_ns"] for v in arm.values()) for arm in (a, b))
    if not total_a or not a["window"]["total_ns"] or not b["window"]["total_ns"]:
        raise RuntimeError("missing elapsed overlay GPU work")
    def ms(values, kind):
        return values[kind]["total_ns"] / 1e6
    return (f"overlay-modifier-gpu-comparison-PASS linear_gpu_ms={total_a/1e6:.3f} tiled_gpu_ms={total_b/1e6:.3f} "
            f"change_percent={(total_b/total_a-1)*100:+.1f} "
            f"linear_window_ms={ms(a, 'window'):.3f} tiled_window_ms={ms(b, 'window'):.3f} "
            f"linear_window_samples={a['window']['samples']} tiled_window_samples={b['window']['samples']} "
            f"linear_background_ms={ms(a, 'background'):.3f} tiled_background_ms={ms(b, 'background'):.3f} "
            f"linear_proof_ms={ms(a, 'proof'):.3f} tiled_proof_ms={ms(b, 'proof'):.3f}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--card", required=True)
    parser.add_argument("--modifier", choices=("0x0200000000401901", "0x0200000000000901"), default="0x0200000000401901")
    parser.add_argument("--reverse", action="store_true", help="Reverse timing order")
    args = parser.parse_args()
    smoke = Path(__file__).with_name("hardware_smoke.py")
    modes = [("linear", "linear", "--profile-resize-gpu"), ("tiled", args.modifier, "--profile-resize-gpu")]
    if args.reverse:
        modes.reverse()
    modes.append(("proof", args.modifier, "--overlay-modifier-proof"))
    reports, failed = {}, False
    for name, mod, feature in modes:
        print(f"\n=== Overlay modifier: {name} {mod} ===", flush=True)
        command = [sys.executable, str(smoke), "--head", args.head, "--prefix", str(args.prefix),
                   "--card", args.card, "--supervised", "--overlay-resize-benchmark", "capacity",
                   "--resize-scene", "complex", "--duration", "45", "--overlay-modifier", mod, feature]
        reports[name] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                reports[name].append(line.rstrip("\n"))
            if child.wait():
                failed = True
    if failed:
        return 1
    try:
        for name, mod, _ in modes:
            coverage(reports[name], mod, name == "proof")
        result = compare(reports["linear"], reports["tiled"], "tiled")
        print(result.replace("legacy_", "linear_"), flush=True)
        if not result.startswith("resize-comparison-PASS"):
            return 1
        if not compare(reports["linear"], reports["proof"], "proof").startswith("resize-comparison-PASS"):
            raise RuntimeError("proof workload differed from timed runs")
        print(compare_gpu(reports["linear"], reports["tiled"]), flush=True)
        print("overlay-modifier-comparison-PASS: matched work and both slots compared to full linear premultiplied ARGB with zero padding", flush=True)
        return 0
    except (RuntimeError, ValueError, KeyError) as err:
        print(f"overlay-modifier-comparison-FAIL: {err}", flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
