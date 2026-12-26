import contextlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

from hardware_clint_morning import lanes, run_lanes


class MorningTest(unittest.TestCase):
    def test_all_lanes_keep_separate_timing_proof_and_trace(self):
        plain = lanes(False)
        traced = lanes(True)
        self.assertIn("--reverse", plain["primary"][0])
        self.assertIn("--ioctl-only", plain["padded"][0])
        self.assertNotIn("--ioctl-only", traced["padded"][0])
        self.assertEqual(plain["schedule"], traced["schedule"])
        self.assertEqual(plain["shm"][0], ("hardware_shm_retired_compare.py",))
        self.assertIn("--shm-partial", plain["shm"][1])
        self.assertIn("damage-proof", plain["layers"][1])
        self.assertIn("--writer-floor-comparison", plain["schedule"][0])
        self.assertIn("--overlay-modifier-proof", plain["combined"][0])
        self.assertIn("--integrated-repair", plain["combined"][0])
        self.assertNotIn("--primary-modifier", plain["combined"][0])
        self.assertTrue(any("--gpu-capture" in row for row in plain["record"]))

    def test_continue_after_failure_and_record_all(self):
        jobs = {"a": [("a.py", "--foo"), ("a.py", "--bar")], "b": [("b.py",)]}
        children = []
        for code in (0, 7, 0):
            proc = MagicMock()
            proc.__enter__.return_value = proc
            proc.stdout = iter((f"child exit {code}\n",))
            proc.wait.return_value = code
            children.append(proc)
        with tempfile.TemporaryDirectory() as path, patch("hardware_clint_morning.subprocess.Popen",
                side_effect=children) as run, contextlib.redirect_stdout(io.StringIO()) as output:
            summary = Path(path) / "summary.tsv"
            self.assertEqual(run_lanes(["a", "a", "b"], jobs, ["--head", "xyz"], summary), 1)
            self.assertEqual(run.call_count, 3)
            self.assertIn("a\t2\ta.py\t7\ta-2.log", summary.read_text())
            self.assertIn("b\t1\tb.py\t0\tb-1.log", summary.read_text())
            self.assertEqual(summary.with_name("a-2.log").read_text(), "child exit 7\n")
            self.assertEqual(summary.with_name("b-1.log").read_text(), "child exit 0\n")
            self.assertIn("clint-morning-FAIL failures=a:2", output.getvalue())


if __name__ == "__main__":
    unittest.main()
