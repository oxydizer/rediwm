import unittest

from hardware_shm_upload import coverage


class UploadProbeTest(unittest.TestCase):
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
