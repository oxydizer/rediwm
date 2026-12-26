import unittest
from hardware_overlay_modifier import coverage


class Coverage(unittest.TestCase):
    def rows(self, tiled=True, proof=False):
        mod = "200000000401901" if tiled else "0"
        return [
            f"clint-overlay-modifier allocation requested={mod} fallback=0 linear={0 if tiled else 8} tiled={8 if tiled else 0} background_modifier=0",
            f"clint-overlay-modifier presented modifier={mod} mixed=0 slot0=360 slot1=360 readback0=6 readback1=6 failed=0",
            f"clint-overlay-modifier proof slot0={12 if proof else 0} slot1={12 if proof else 0} failed=0 translucent0={512 if proof else 0} translucent1={512 if proof else 0} transparent0={256 if proof else 0} transparent1={256 if proof else 0} padding0={2048 if proof else 0} padding1={2048 if proof else 0}",
            "clint-live-overlay resize accepted=720 completed=720 rejected=0 readback_failed=0",
            "clint-kms completed=740 queued=740 gpu=740 software=0 bypass=0 abandoned=0 failed=0",
            "clint-kms-target eligible=730 unclassified=10 matched=728 later=2 earlier=0 abandoned=0 query_failed=0",
        ]

    def test_timed_and_proof(self):
        self.assertIn("overlays=720", coverage(self.rows(), "0x0200000000401901"))
        self.assertIn("modifier=0", coverage(self.rows(False), "linear"))
        self.assertIn("proof0=12", coverage(self.rows(True, True), "0x0200000000401901", True))

    def test_refuses_fallback_mixed_or_incomplete(self):
        base = self.rows()
        for left, right in (("fallback=0", "fallback=1"), ("mixed=0", "mixed=1"),
                            ("background_modifier=0", "background_modifier=200000000401901"),
                            ("slot1=360", "slot1=0"), ("matched=728", "matched=727")):
            with self.assertRaises(RuntimeError):
                coverage([row.replace(left, right) for row in base], "0x0200000000401901")
        with self.assertRaises(RuntimeError):
            coverage(self.rows(True, True), "0x0200000000401901")
        with self.assertRaises(RuntimeError):
            coverage([row.replace("transparent1=256", "transparent1=0") for row in self.rows(True, True)], "0x0200000000401901", True)


if __name__ == "__main__":
    unittest.main()
