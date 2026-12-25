#!/usr/bin/env python3
"""Device-free trajectory, timing attribution and coverage tests."""
import unittest
from unittest.mock import MagicMock, patch
from contextlib import redirect_stdout
import io
import hardware_resize as resize
import hardware_resize_compare as comparison


def event(w, h, recv, submit, serial=1, resizing=1, changed=1):
    return (f"resize-client serial={serial} width={w} height={h} resizing={resizing} changed={changed} "
            f"receive_ns={recv} submit_ns={submit}")


class ResizeTests(unittest.TestCase):
    def test_bounded_trajectory_returns_to_initial(self):
        self.assertEqual(resize.trajectory(0), (320, 240))
        self.assertEqual(resize.trajectory(120), (560, 360))
        self.assertEqual(resize.trajectory(resize.STEPS), (320, 240))
        for step in range(1, resize.STEPS + 1):
            w, h = resize.trajectory(step)
            self.assertTrue(320 <= w <= 560 and 240 <= h <= 360)

    def test_matched_monotonic_client_timings(self):
        requests = [(100000000 + i*10000000, 320+2*i, 240+i) for i in range(10)]
        rows = [event(w,h,t+1000000,t+2000000,i) for i,(t,w,h) in enumerate(requests)]
        result = resize.client_metrics(requests, "\n".join(rows))
        self.assertIn("matched=10 unmatched=0", result)
        self.assertIn("request_to_configure_p95_ms=1.000", result)
        self.assertIn("request_to_submit_p95_ms=2.000", result)
        self.assertIn("configure_to_submit_p95_ms=1.000", result)
        with self.assertRaises(RuntimeError):
            resize.client_metrics(requests, "\n".join(rows[:2]))
        with self.assertRaisesRegex(RuntimeError, "invalid client clock"):
            resize.client_metrics(requests, event(320,240,101000000,100000000))

    def test_ambiguous_repeated_geometry_never_fabricates_a_match(self):
        requests = [(100000000,320,240),(110000000,320,240)]
        with self.assertRaisesRegex(RuntimeError, "insufficient matched"):
            resize.client_metrics(requests, event(320,240,111000000,112000000))

    def test_cached_background_has_independent_completed_readbacks(self):
        resize_row = "clint-live-overlay resize completed=700"
        cached = ("clint-live-overlay resize-cost allocations=699 alloc_total_us=100000 "
                  "window_render_total_us=100000 background_repainted=2 background_reused=698 "
                  "background_completed=698 background_total_us=200 background_readbacks=40 "
                  "background_readback_failed=0 test_calls=700 test_total_us=50000 commit_total_us=40000")
        self.assertIn("698/700", resize.cost_coverage([resize_row], [cached], True))
        summary = "clint-live-overlay summary entered=1"
        fast = cached.replace("test_calls=700", "test_calls=1")
        self.assertIn("test_calls=1", resize.cost_coverage([resize_row], [fast], True, summary=summary, fast=True))
        for bad in (cached, fast.replace("test_calls=1", "test_calls=0")):
            with self.assertRaisesRegex(RuntimeError, "validate each entry"):
                resize.cost_coverage([resize_row], [bad], True, summary=summary, fast=True)
        with self.assertRaisesRegex(RuntimeError, "baseline"):
            resize.cost_coverage([resize_row + " size_changes=699"], [fast], True, summary=summary)
        baseline = cached.replace("background_repainted=2 background_reused=698 background_completed=698",
                                  "background_repainted=700 background_reused=0 background_completed=0").replace("background_readbacks=40", "background_readbacks=0")
        self.assertIn("0/700", resize.cost_coverage([resize_row], [baseline], False))
        for bad in (cached.replace("background_completed=698", "background_completed=697"),
                    cached.replace("background_readbacks=40", "background_readbacks=0"),
                    cached.replace("background_readback_failed=0", "background_readback_failed=1"),
                    baseline):
            with self.assertRaises(RuntimeError):
                resize.cost_coverage([resize_row], [bad], True)
        with self.assertRaises(RuntimeError):
            resize.cost_coverage([resize_row], [cached], False)

    def test_capacity_requires_real_crop_and_bounded_allocation_coverage(self):
        rows = ["clint-live-overlay resize completed=738 readbacks=45"]
        costs = ["clint-live-overlay resize-cost allocations=8"]
        good = "clint-live-overlay resize-capacity cropped=730 readbacks=44 refusals=0 disabled=0 peak_pixels=491520 proofs=2 shrink_proofs=1 proof_us=2000"
        self.assertIn("allocations=8", resize.capacity_coverage(rows, costs, [good], True))
        for bad in (good.replace("cropped=730", "cropped=1"),
                    good.replace("readbacks=44", "readbacks=0"),
                    good.replace("refusals=0", "refusals=1"),
                    good.replace("disabled=0", "disabled=1"),
                    good.replace("peak_pixels=491520", "peak_pixels=491521"),
                    good.replace("proofs=2", "proofs=1"),
                    good.replace("shrink_proofs=1", "shrink_proofs=0")):
            with self.assertRaises(RuntimeError):
                resize.capacity_coverage(rows, costs, [bad], True)
        with self.assertRaises(RuntimeError):
            resize.capacity_coverage(rows, ["clint-live-overlay resize-cost allocations=700"], [good], True)
        with self.assertRaises(RuntimeError):
            resize.capacity_coverage(rows, costs, [good], False)
        baseline = good.replace("cropped=730", "cropped=0").replace("readbacks=44", "readbacks=0").replace("proofs=2", "proofs=0").replace("shrink_proofs=1", "shrink_proofs=0").replace("proof_us=2000", "proof_us=0")
        self.assertIn("cropped=0", resize.capacity_coverage(rows, costs, [baseline], False))

    def test_padded_capacity_requires_alpha_and_every_slot_proof(self):
        rows = ["clint-live-overlay resize completed=738 readbacks=45 size_changes=720"]
        costs = ["clint-live-overlay resize-cost allocations=8"]
        capacity = "clint-live-overlay resize-capacity cropped=0 readbacks=0 refusals=0 disabled=0 peak_pixels=491520 proofs=0 shrink_proofs=0 proof_us=0"
        self.assertIn("allocations=8", resize.capacity_coverage(rows, costs, [capacity], True, padded=True))
        good = ("clint-live-overlay resize-padded completed=738 readbacks=45 refusals=0 disabled=0 blend=1 allocations=8 "
                "alloc_proofs=8 shrink_proofs=2 slots=3 shrink_slots=3 plane_proofs=8 readback_slots=3 proof_us=3000 plane_changed=3 plane_same=717")
        self.assertIn("plane_same=717", resize.padded_coverage(rows, [good], True))
        for bad in (good.replace("blend=1", "blend=0"), good.replace("readback_slots=3", "readback_slots=1"),
                    good.replace("shrink_slots=3", "shrink_slots=1"), good.replace("plane_proofs=8", "plane_proofs=7"),
                    good.replace("alloc_proofs=8", "alloc_proofs=7"), good.replace("refusals=0", "refusals=1"),
                    good.replace("completed=738", "completed=737"), good.replace("plane_same=717", "plane_same=716"),
                    good.replace("plane_changed=3 plane_same=717", "plane_changed=200 plane_same=520")):
            with self.assertRaises(RuntimeError):
                resize.padded_coverage(rows, [bad], True)
        baseline = ("clint-live-overlay resize-padded completed=0 readbacks=0 refusals=0 disabled=0 blend=0 allocations=0 "
                    "alloc_proofs=0 shrink_proofs=0 slots=0 shrink_slots=0 plane_proofs=0 readback_slots=0 proof_us=0 plane_changed=720 plane_same=0")
        self.assertIn("proof_us=2000", resize.padded_coverage(rows, [baseline], False, 2000))

    def test_static_background_requires_all_presented_panels(self):
        panels = resize.background_panels(1920, 1200)
        self.assertEqual(panels[0], (24, 24, 864, 600))
        self.assertEqual(panels[11], (1032, 536, 864, 600))
        rows = [f"resize-background-presented index={i} x={x} y={y} width={w} height={h}"
                for i, (x,y,w,h) in panels.items()] + ["resize-background-ready panels=12"]
        self.assertIn("blended_pixels=6220800", resize.background_evidence("\n".join(rows), 1920, 1200))
        for bad in (rows[1:], rows[:-1], [rows[0]] + rows,
                    rows[:1] + [rows[1].replace("width=864", "width=865")] + rows[2:],
                    rows + [rows[0]]):
            with self.assertRaises(RuntimeError):
                resize.background_evidence("\n".join(bad), 1920, 1200)
        with self.assertRaises(RuntimeError):
            resize.background_panels(8192, 1200)

    def test_compare_requires_same_scene_and_client_work(self):
        rows = [
            "resize-background-PASS panels=12 blended_pixels=6220800 output=1920x1200",
            "resize-background-stable: all 12 presented panels retained",
            "resize-workload-PASS: fixed trajectory, real client commits and clean release",
            "resize-workload output=1920x1200 requests=720 hz=59 elapsed_s=12.203 worst_late_ms=0.031",
            "resize-compositor-cpu_s=0.800 elapsed_s=12.203 mean_core_percent=6.556",
            "resize-client-metrics requests=720 changed=720 matched=720 unmatched=0 unmatched_client=0 request_to_configure_p50_ms=0.044",
            "clint-kms head=0 queued=740 completed=740 abandoned=0 gpu=740 software=0 failed=0",
        ]
        faster = [row.replace("cpu_s=0.800", "cpu_s=0.600") for row in rows]
        self.assertIn("capacity_cpu_change_percent=-25.0", comparison.compare(rows, faster))
        missing = [row.replace("matched=720", "matched=719") for row in faster]
        self.assertIn("comparison-INCOMPLETE", comparison.compare(rows, missing))
        for other in (faster[1:], faster + [faster[0]],
                      [row.replace("6220800", "6220801") for row in faster],
                      [row.replace("1920x1200", "1280x720") for row in faster],
                      [row.replace("failed=0", "failed=1") for row in faster]):
            with self.assertRaises(RuntimeError):
                comparison.compare(rows, other)

    def test_gpu_comparison_and_fail_closed_coverage(self):
        def rows(primary=0, window=0, background=0, proof=0, per_sample=500_000):
            result = ["clint-resize-gpu supported=1 stopped=1 invalid=0 disjoint=0"]
            for kind, n in (("primary", primary), ("window", window), ("background", background), ("proof", proof)):
                result.append(f"clint-resize-gpu-pass kind={kind} attempts={n} samples={n} dropped=0 "
                              f"total_ns={n*per_sample} mean_us={per_sample//1000 if n else 0} "
                              f"p95_upper_us=600 max_us=500" if n else
                              f"clint-resize-gpu-pass kind={kind} attempts=0 samples=0 dropped=0 total_ns=0 mean_us=0 p95_upper_us=0 max_us=0")
            return result
        a = rows(primary=720)
        b = rows(window=720, background=25, proof=4, per_sample=250_000)
        self.assertIn("legacy_gpu_ms=360.000", comparison.compare_gpu(a,b))
        self.assertIn("capacity_gpu_ms=187.250", comparison.compare_gpu(a,b))
        for bad in (b[1:], b[:-1], b + [b[1]], rows(window=600, background=25, proof=4),
                    rows(window=720, proof=4), rows(window=720, background=25, proof=2),
                    [r.replace("disjoint=0", "disjoint=1") for r in b],
                    [r.replace("dropped=0", "dropped=1") for r in b]):
            with self.assertRaises(RuntimeError):
                comparison.compare_gpu(a,bad)
        with self.assertRaises(RuntimeError):
            comparison.compare_gpu(b,b)

    def test_comparison_runs_both_modes_even_on_failure(self):
        children = []
        def launch(command, **kwargs):
            child = MagicMock()
            child.__enter__.return_value = child
            child.stdout = []
            child.wait.return_value = 1 if not children else 0
            children.append(command)
            return child
        args = ["hardware_resize_compare.py", "--head", "revision",
                "--prefix", "/tmp/prefix", "--card", "/dev/dri/card1", "--reverse"]
        with patch.object(comparison.sys, "argv", args), patch.object(comparison.subprocess, "Popen", side_effect=launch), redirect_stdout(io.StringIO()):
            self.assertEqual(comparison.main(), 1)
        self.assertEqual([cmd[cmd.index("--overlay-resize-benchmark")+1] for cmd in children], ["capacity", "legacy"])
        for cmd in children:
            self.assertEqual(cmd[cmd.index("--resize-scene")+1], "complex")
            self.assertEqual(cmd[cmd.index("--duration")+1], "45")
            self.assertIn("--supervised", cmd)
        children.clear()
        with patch.object(comparison.sys, "argv", args + ["--damage-repair"]), patch.object(comparison.subprocess, "Popen", side_effect=launch), redirect_stdout(io.StringIO()):
            self.assertEqual(comparison.main(), 1)
        self.assertEqual([cmd[cmd.index("--overlay-resize-benchmark")+1] for cmd in children],
                         ["capacity", "damage", "legacy"])

    def test_damage_repair_requires_real_partial_rendering(self):
        line = "clint-kms-repair head=0 full=2 partial=720 clean=8 pixels=100000 extent_pixels=500000"
        self.assertIn("area_change_percent=-80.0", resize.repair_coverage([line]))
        for rows in ([], [line, line], [line.replace("partial=720", "partial=2")],
                     [line.replace("pixels=100000", "pixels=500000")]):
            with self.assertRaises(RuntimeError):
                resize.repair_coverage(rows)

    def test_repair_proof_requires_both_slots_and_no_failures(self):
        line = "clint-kms-repair-proof head=0 slot0=12 slot1=11 failed=0"
        self.assertIn("RGB=pixel-exact", resize.repair_proof_coverage([line]))
        for rows in ([], [line, line], [line.replace("slot1=11", "slot1=0")],
                     [line.replace("failed=0", "failed=1")]):
            with self.assertRaises(RuntimeError):
                resize.repair_proof_coverage(rows)

    def test_sparse_promotion_does_not_pass(self):
        row = "clint-live-overlay resize attempts=710 deferred=1 rejected=9 accepted=700 completed=700 size_changes=600 current=500 waiting=200 max_gap_px=5 readbacks=38 readback_failed=0"
        self.assertIn("resize-PASS", resize.benchmark_coverage([row]))
        with self.assertRaisesRegex(RuntimeError, "sparse"):
            resize.benchmark_coverage([row.replace("size_changes=600", "size_changes=16").replace("readbacks=38", "readbacks=1")])


if __name__ == "__main__":
    unittest.main()
