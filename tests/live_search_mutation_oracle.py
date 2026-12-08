"""Independent fixture and observation checks for mutation delivery.

Synthetic controls qualify the oracle only, not the Files delivery path.
"""
from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from live_search_qualification import make_fixture, compare_paths


def snapshot(root, query):
    """Read the private, quiescent fixture, independent of notification records."""
    root = Path(root)
    return tuple(sorted(p.relative_to(root).as_posix()
                        for p in root.rglob("*")
                        if p.is_file() and query in p.name))


def verify(root, query, observed, selected, expected_selection):
    differences = compare_paths(snapshot(root, query), observed)
    if any(differences.values()):
        raise AssertionError(differences)
    if Counter(selected) != Counter(expected_selection):
        raise AssertionError("selection mismatch")
    if not set(selected).issubset(observed):
        raise AssertionError("selection outside projection")


class MutationOracleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.a, self.b = make_fixture(self.tmp.name)
        self.before = snapshot(self.a, "needle")
        self.b_before = snapshot(self.b, "needle")
        self.selection = ("alphabet/needle-two.txt",)

    def check(self, observed=None, selected=None, query="needle"):
        verify(self.a, query,
               snapshot(self.a, query) if observed is None else observed,
               self.selection if selected is None else selected,
               self.selection if query == "needle" else ())
        verify(self.b, "needle", self.b_before, (), ())

    def test_m01_cross_root_move(self):
        (self.a / "alpha/needle-one.txt").rename(self.b / "needle-one.txt")
        verify(self.a, "needle", self.before[1:], self.selection, self.selection)
        verify(self.b, "needle", (*self.b_before, "needle-one.txt"), (), ())

    def test_m02_partial_effect(self):
        (self.a / "alpha/needle-one.txt").unlink()
        self.check(self.before[1:])
        with self.assertRaises(AssertionError):
            self.check(self.before)

    def test_m03_overflow_recovery(self):
        for i in range(64):
            (self.a / f"needle-new-{i}.txt").write_text("fixture")
        with self.assertRaises(AssertionError):
            self.check(self.before)
        self.check()

    def test_m04_duplicate_replay(self):
        with self.assertRaises(AssertionError):
            self.check((*self.before, self.before[0]))

    def test_m05_old_query(self):
        with self.assertRaises(AssertionError):
            self.check(self.before, (), "other")
        self.check(("alpha/other.txt",), (), "other")

    def test_m06_selection_and_isolation(self):
        self.check(self.before)
        with self.assertRaises(AssertionError):
            self.check(self.before, ("needle-root.txt",))
        with self.assertRaises(AssertionError):
            verify(self.b, "needle", self.before, (), ())


if __name__ == "__main__":
    unittest.main()
