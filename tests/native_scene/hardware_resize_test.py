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

    def test_sparse_promotion_does_not_pass(self):
        row = "clint-live-overlay resize attempts=710 deferred=1 rejected=9 accepted=700 completed=700 size_changes=600 current=500 waiting=200 max_gap_px=5 readbacks=38 readback_failed=0"
        self.assertIn("resize-PASS", resize.benchmark_coverage([row]))
        with self.assertRaisesRegex(RuntimeError, "sparse"):
            resize.benchmark_coverage([row.replace("size_changes=600", "size_changes=16").replace("readbacks=38", "readbacks=1")])


if __name__ == "__main__":
    unittest.main()
