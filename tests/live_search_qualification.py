"""Independent Live Search fixture and exact-path oracle (no production imports)."""
from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

INITIAL = ("alpha/needle-one.txt", "alphabet/needle-two.txt", "needle-root.txt")
B_INITIAL = ("needle-independent.txt",)
EXPECTED = {
    "LS-Q01": INITIAL,
    "LS-Q02": (*INITIAL, "alpha/needle-new.txt"),
    "LS-Q03": INITIAL[1:],
    "LS-Q04": (*INITIAL, "alpha/needle-new.txt"),
    "LS-Q05": INITIAL[:2],
    "LS-Q06": ("renamed/needle-one.txt", *INITIAL[1:]),
    "LS-Q07": INITIAL[1:],
    "LS-Q08": (*INITIAL, "copied/needle-one.txt"),
    "LS-Q09": ("alpha/other.txt",),
    "LS-Q10": INITIAL[1:],
    "LS-Q11": INITIAL,
    "LS-Q12": INITIAL,
}

def make_fixture(root):
    root = Path(root)
    for relative in (*("A/" + p for p in INITIAL), "A/alpha/other.txt",
                     "B/needle-independent.txt"):
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(relative + "\n", encoding="utf-8")
    (root / "outside").mkdir()
    return root / "A", root / "B"

def compare_paths(expected, observed):
    """Return discrepancies; preserve duplicate observations."""
    want, got = Counter(expected), Counter(observed)
    return {
        "missing": dict(want - got),
        "unexpected": dict(got - want),
        "duplicates": {p: n for p, n in got.items() if n > 1},
    }

def assert_observation(case, observed_a, observed_b, selected_a=None):
    expected_b = (*B_INITIAL, "needle-new.txt") if case == "LS-Q12" else B_INITIAL
    for label, expected, observed in (
        ("A", EXPECTED[case], observed_a), ("B", expected_b, observed_b)
    ):
        differences = compare_paths(expected, observed)
        if any(differences.values()):
            raise AssertionError(f"{case} root {label}: {differences}")
    if case == "LS-Q10" and Counter(selected_a or ()) != Counter(
        ("alphabet/needle-two.txt",)
    ):
        raise AssertionError(f"{case}: incorrect surviving selection")

class OracleTests(unittest.TestCase):
    def test_fixture(self):
        with TemporaryDirectory() as root:
            a, b = make_fixture(root)
            paths = lambda p: [f.relative_to(p).as_posix()
                               for f in p.rglob("*") if f.is_file()
                               and "needle" in f.name]
            assert_observation("LS-Q01", paths(a), paths(b))
            self.assertTrue((a / "alpha/other.txt").is_file())

    def test_all_expected_sets(self):
        for case, expected in EXPECTED.items():
            with self.subTest(case=case):
                b = (*B_INITIAL, "needle-new.txt") if case == "LS-Q12" else B_INITIAL
                assert_observation(case, reversed(expected), b,
                                   ["alphabet/needle-two.txt"])

    def test_duplicate(self):
        with self.assertRaises(AssertionError):
            assert_observation("LS-Q01", (*INITIAL, INITIAL[0]), B_INITIAL)

    def test_missing(self):
        with self.assertRaises(AssertionError):
            assert_observation("LS-Q01", INITIAL[1:], B_INITIAL)

    def test_wrong_path_same_basename(self):
        with self.assertRaises(AssertionError):
            assert_observation("LS-Q01", ("wrong/needle-one.txt", *INITIAL[1:]), B_INITIAL)

    def test_independent_root(self):
        with self.assertRaises(AssertionError):
            assert_observation("LS-Q12", INITIAL, B_INITIAL)

    def test_wrong_selection(self):
        with self.assertRaises(AssertionError):
            assert_observation("LS-Q10", EXPECTED["LS-Q10"], B_INITIAL,
                               ["needle-root.txt"])

    def test_missing_selection(self):
        with self.assertRaises(AssertionError):
            assert_observation("LS-Q10", EXPECTED["LS-Q10"], B_INITIAL)

if __name__ == "__main__":
    unittest.main()
