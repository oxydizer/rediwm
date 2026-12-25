import unittest

from hardware_shm_upload import coverage, actual_coverage, retired_coverage


class UploadProbeTest(unittest.TestCase):
    def test_actual_transfer_requires_copy_evidence_and_verified_pixels(self):
        small = "clint-shm-upload uploads=241 bytes=74035200 eligible=240 eligible_bytes=73728000 patch_bytes=245760 identical=0 failed=0"
        actual = "clint-shm-actual partial=240 actual_bytes=552960 gpu_copy_bytes=73728000 proofs=240 proof_failed=0"
        self.assertIn("shm-actual-PASS", actual_coverage([small], [actual], "small", True, True))
        for bad in (actual.replace("proof_failed=0", "proof_failed=1"),
                    actual.replace("gpu_copy_bytes=73728000", "gpu_copy_bytes=0"),
                    actual.replace("actual_bytes=552960", "actual_bytes=74035200")):
            with self.assertRaises(RuntimeError):
                actual_coverage([small], [bad], "small", True, True)
        self.assertIn("shm-actual-PASS", actual_coverage([small], [actual.replace("partial=240", "partial=0").replace("actual_bytes=552960", "actual_bytes=74035200").replace("gpu_copy_bytes=73728000", "gpu_copy_bytes=0").replace("proofs=240", "proofs=0")], "small", False))

    def test_retirement_accounting_requires_bounded_completed_reuses(self):
        actual = "clint-shm-actual partial=238 actual_bytes=1165312 gpu_copy_bytes=0 proofs=238 proof_failed=0"
        pool = ("clint-shm-retired offers=239 retired=239 attempts=241 claimed=238 older=238 patched=238 patch_failed=0 "
                "busy=238 invalid=0 evictions=0 peak_entries=2 peak_bytes=614400 remaining_entries=0 remaining_bytes=0 proof_failed=0")
        self.assertIn("shm-retired-PASS", retired_coverage([pool], [actual], "small", True))
        with self.assertRaises(RuntimeError):
            retired_coverage([pool.replace("older=238", "older=0")], [actual], "small", True)
        for bad in (pool.replace("peak_entries=2", "peak_entries=9"),
                    pool.replace("remaining_entries=0", "remaining_entries=1"),
                    pool.replace("patched=238", "patched=237"),
                    pool.replace("proof_failed=0", "proof_failed=1")):
            with self.assertRaises(RuntimeError):
                retired_coverage([bad], [actual], "small")
        with self.assertRaises(RuntimeError):
            retired_coverage([pool], [actual], "full")

    def test_observed_small_patch_and_full_fallback(self):
        small = "clint-shm-upload uploads=241 bytes=74035200 eligible=240 eligible_bytes=73728000 patch_bytes=245760 identical=0 failed=0"
        full = "clint-shm-upload uploads=241 bytes=74035200 eligible=0 eligible_bytes=0 patch_bytes=0 identical=0 failed=0"
        self.assertIn("upper_bound_percent=99.25", coverage([small], "small"))
        self.assertIn("potential_avoided_bytes=0", coverage([full], "full"))
        for bad in ([], [small, small], [full], [small.replace("failed=0", "failed=1")],
                    [small.replace("patch_bytes=245760", "patch_bytes=999999999")]):
            with self.assertRaises(RuntimeError):
                coverage(bad, "small")
        with self.assertRaises(RuntimeError):
            coverage([small], "full")


if __name__ == "__main__":
    unittest.main()
