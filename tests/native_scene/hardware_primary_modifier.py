#!/usr/bin/env python3
"""Explicit linear/tiled physical primary A/B, plus independent RGB proof."""
from __future__ import annotations

import argparse
from pathlib import Path
import subprocess
import sys
from hardware_resize_compare import compare, compare_gpu
from hardware_resize import repair_coverage


def fields(rows, prefix):
    matches = [row for row in rows if row.startswith(prefix)]
    if len(matches) != 1:
        raise RuntimeError(f"missing or repeated {prefix} evidence")
    return dict(word.split("=", 1) for word in matches[0][len(prefix):].split())


def coverage(rows, mode):
    wanted = 0 if mode == "linear" else int(mode, 16)
    start = fields(rows, "clint-primary-modifier active ")
    end = fields(rows, "clint-primary-modifier summary ")
    if any(int(row[key], 16) != wanted for row in (start, end) for key in ("requested", "selected")):
        raise RuntimeError("requested exact modifier was not retained")
    if any(int(row["fallback"]) for row in (start, end)) or int(end["failed"]) or end["reference"] != "linear":
        raise RuntimeError("modifier fallback or framebuffer readback failure")
    if any(row.startswith(("clint-primary-modifier fallback ", "clint-primary-modifier FAIL")) for row in rows):
        raise RuntimeError("modifier fallback or failure observed")
    slots = [dict(word.split("=", 1) for word in row.split()[2:])
             for row in rows if row.startswith("clint-primary-modifier preflight ")]
    if wanted and (len(slots) != 2 or {row["slot"] for row in slots} != {"0", "1"} or
                   any(int(row["modifier"], 16) != wanted or row["test_only"] != "1" or
                       row["RGB"] != "pixel-exact" for row in slots)):
        raise RuntimeError("incomplete tiled startup pixel or TEST_ONLY proof")
    if not wanted and slots:
        raise RuntimeError("unexpected tiled startup in linear control")
    if min(int(end["slot0"]), int(end["slot1"])) < 300 or min(int(end["readback0"]), int(end["readback1"])) < 5:
        raise RuntimeError("insufficient actual presentation and sampled framebuffer readback on both slots")
    kms = fields(rows, "clint-kms ")
    target = fields(rows, "clint-kms-target ")
    n = int(kms["completed"])
    if (int(kms["queued"]) != n or int(kms["gpu"]) != n or int(kms["software"]) or int(kms["bypass"]) or
            int(kms["abandoned"]) or int(kms["failed"]) or int(end["slot0"]) + int(end["slot1"]) != n):
        raise RuntimeError("incomplete or failed owned GPU presentation accounting")
    if (int(target["eligible"]) + int(target["unclassified"]) != n or
            sum(int(target[k]) for k in ("matched", "later", "earlier", "abandoned")) != int(target["eligible"]) or
            int(target["query_failed"]) or int(target["abandoned"]) or int(target["eligible"]) < 650):
        raise RuntimeError("incomplete KMS target accounting")
    return (f"primary-modifier-PASS modifier={wanted:x} presented={n} "
            f"slot0={end['slot0']} slot1={end['slot1']} readbacks={end['readback0']},{end['readback1']} "
            f"matched={target['matched']} later={target['later']} earlier={target['earlier']} "
            f"unclassified={target['unclassified']} fallback=0")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", type=Path, required=True)
    parser.add_argument("--card", required=True)
    parser.add_argument("--modifier", choices=("0x0200000000401901", "0x0200000000000901"), default="0x0200000000401901")
    parser.add_argument("--reverse", action="store_true", help="Reverse GPU timing A/B order")
    args = parser.parse_args()
    smoke = Path(__file__).with_name("hardware_smoke.py")
    modes = [("linear", "linear", "--profile-resize-gpu"), ("tiled", args.modifier, "--profile-resize-gpu")]
    if args.reverse:
        modes.reverse()
    modes.append(("proof", args.modifier, "--repair-proof"))
    reports, failed = {}, False
    for name, mod, feature in modes:
        print(f"\n=== Primary modifier: {name} {mod} ===", flush=True)
        command = [sys.executable, str(smoke), "--head", args.head, "--prefix", str(args.prefix),
                   "--card", args.card, "--supervised", "--overlay-resize-benchmark", "damage",
                   "--resize-scene", "complex", "--duration", "45", "--primary-modifier", mod, feature]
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
            coverage(reports[name], mod)
            repair_coverage([row for row in reports[name] if row.startswith("clint-kms-repair ")])
        result = compare(reports["linear"], reports["tiled"], "tiled")
        print(result, flush=True)
        if not result.startswith("resize-comparison-PASS"):
            return 1
        print(compare_gpu(reports["linear"], reports["tiled"], "tiled"), flush=True)
        if not compare(reports["linear"], reports["proof"], "proof").startswith("resize-comparison-PASS"):
            raise RuntimeError("cross-modifier proof used a different scene or incomplete client work")
        if not any(row.startswith("resize-repair-proof-PASS ") for row in reports["proof"]):
            raise RuntimeError("missing cross-modifier pixel proof")
        print("primary-modifier-comparison-PASS: matched GPU workloads and both tiled slots compared to full linear RGB redraws", flush=True)
        return 0
    except (RuntimeError, ValueError, KeyError) as err:
        print(f"primary-modifier-comparison-FAIL: {err}", flush=True)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
