#!/usr/bin/env python3
"""Device-free trajectory, timing attribution and coverage tests."""
import unittest
import hardware_resize as resize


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

    def test_sparse_promotion_does_not_pass(self):
        row = "clint-live-overlay resize attempts=710 deferred=1 rejected=9 accepted=700 completed=700 size_changes=600 current=500 waiting=200 max_gap_px=5 readbacks=38 readback_failed=0"
        self.assertIn("resize-PASS", resize.benchmark_coverage([row]))
        with self.assertRaisesRegex(RuntimeError, "sparse"):
            resize.benchmark_coverage([row.replace("size_changes=600", "size_changes=16").replace("readbacks=38", "readbacks=1")])


if __name__ == "__main__":
    unittest.main()
