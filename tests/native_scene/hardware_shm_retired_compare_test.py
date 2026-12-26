import unittest
from contextlib import redirect_stdout
import io

from hardware_shm_retired_compare import compare


def report(damage, enabled=False, proof=False):
    small = damage == "small"
    partial = 238 if enabled and small else 0
    actual = 1409024 if partial else 74035200
    lines = [
        f"shm-fixture-PASS updates=240 width=320 height=240 patch_pixels={256 if small else 76800}",
        f"shm-workload-PASS mode={damage} updates=240 elapsed_s=4.100 cpu_s=0.260",
        f"clint-shm-upload uploads=241 bytes=74035200 eligible={240 if small else 0} eligible_bytes={73728000 if small else 0} patch_bytes={245760 if small else 0} identical=0 failed=0",
        f"clint-shm-actual partial={partial} actual_bytes={actual} gpu_copy_bytes=0 proofs={partial if proof else 0} proof_failed=0",
    ]
    if enabled:
        lines.append(f"clint-shm-retired offers={239 if small else 0} retired={239 if small else 0} attempts=241 claimed={partial} older={partial} patched={partial} patch_failed=0 busy={238 if small else 0} invalid=0 evictions=0 peak_entries={2 if small else 0} peak_bytes={614400 if small else 0} remaining_entries=0 remaining_bytes=0 proof_failed=0")
    if not proof:
        lines += ["clint-resize-gpu supported=1 stopped=1 invalid=0 disjoint=0",
                  "clint-resize-gpu-pass kind=primary attempts=242 samples=242 dropped=0 total_ns=242000000 mean_us=1000 p95_upper_us=1000 max_us=1000"]
        for kind in ("window", "background", "proof"):
            lines.append(f"clint-resize-gpu-pass kind={kind} attempts=0 samples=0 dropped=0 total_ns=0 mean_us=0 p95_upper_us=0 max_us=0")
    return lines


class ComparisonTest(unittest.TestCase):
    def test_matched_controls_and_separate_proof(self):
        reports = {"small-base": report("small"), "small-retired": report("small", True),
                   "full-base": report("full"), "full-retired": report("full", True),
                   "proof": report("small", True, True)}
        output = io.StringIO()
        with redirect_stdout(output):
            compare(reports)
        self.assertIn("shm-retired-comparison-PASS mode=small", output.getvalue())
        self.assertIn("shm-retired-comparison-PASS mode=full", output.getvalue())
        self.assertIn("shm-retired-proof-PASS proofs=238 failed=0", output.getvalue())
        reports["proof"].append("clint-resize-gpu supported=1 stopped=1 invalid=0 disjoint=0")
        with self.assertRaises(RuntimeError), redirect_stdout(io.StringIO()):
            compare(reports)


if __name__ == "__main__":
    unittest.main()
