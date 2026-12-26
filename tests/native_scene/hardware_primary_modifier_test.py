import unittest
from hardware_primary_modifier import coverage


class Coverage(unittest.TestCase):
    def rows(self, tiled=True):
        mod = "200000000401901" if tiled else "0"
        return [
            f"clint-primary-modifier active requested={mod} selected={mod} fb=216 fallback=0",
            f"clint-primary-modifier summary requested={mod} selected={mod} fallback=0 slot0=360 slot1=360 readback0=6 readback1=6 failed=0 reference=linear",
            "clint-kms completed=720 queued=720 gpu=720 software=0 bypass=0 abandoned=0 failed=0",
            "clint-kms-target eligible=710 unclassified=10 matched=708 later=2 earlier=0 abandoned=0 query_failed=0",
        ] + ([f"clint-primary-modifier preflight slot={slot} modifier={mod} fb={218+slot} test_only=1 RGB=pixel-exact" for slot in range(2)] if tiled else [])

    def test_exact_coverage(self):
        self.assertIn("presented=720", coverage(self.rows(), "0x0200000000401901"))
        self.assertIn("modifier=0", coverage(self.rows(False), "linear"))

    def test_fallback_or_missing_slot_or_corrupt_accounting(self):
        baseline = self.rows()
        for rows in (baseline[:-1], baseline + ["clint-primary-modifier fallback reason=allocation"],
                     [row.replace("readback1=6", "readback1=0") for row in baseline],
                     [row.replace("matched=708", "matched=707") for row in baseline],
                     [row.replace("selected=200000000401901", "selected=0") for row in baseline]):
            with self.assertRaises(RuntimeError):
                coverage(rows, "0x0200000000401901")


if __name__ == "__main__":
    unittest.main()
