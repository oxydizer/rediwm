#!/usr/bin/env python3
"""Independent, quiescent filesystem evidence for disposable QA fixtures.

No production imports or synchronization hooks. Not an atomic snapshot.
Observe only after competing actors have stopped at a known boundary.
"""
from dataclasses import dataclass
from enum import Enum
import os
from pathlib import Path
import stat
import tempfile
import unittest

from desktop_dnd_integrity import manifest


@dataclass(frozen=True)
class Evidence:
    state: str
    identity: tuple | None = None
    metadata: tuple | None = None
    payload: tuple | None = None
    reason: str = ""


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink,
            info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def observe(path):
    """Observe one entry; errors and detected instability are unknown.

    Caller must ensure quiescence and trusted fixture ancestors. This
    helper does not establish mount identity or atomic namespace evidence.
    """
    path = Path(path)
    try:
        before = path.lstat()
    except FileNotFoundError:
        return Evidence("absent")
    except OSError as exc:
        return Evidence("unknown", reason=str(exc))
    try:
        payload = manifest(path)
        after = path.lstat()
        if payload is None or fingerprint(before) != fingerprint(after):
            return Evidence("unknown", reason="entry changed during observation")
        return Evidence("present", (before.st_dev, before.st_ino),
                        (before.st_mode, before.st_nlink, before.st_size,
                         before.st_mtime_ns, before.st_ctime_ns), payload)
    except (OSError, AssertionError) as exc:
        return Evidence("unknown", reason=str(exc))


class Outcome(Enum):
    AUTHORIZED_SUCCESS = "authorized_success"
    SAFE_REJECTION = "safe_rejection"
    PARTIAL_MUTATION = "partial_mutation"
    UNAUTHORIZED_MUTATION = "unauthorized_mutation"
    UNKNOWN = "unknown"


def classify(actual, success, rejection, *, partials=(), reported=None,
             quiescent=False):
    """Compare explicit complete expected snapshots of named subjects.

    Expectations come from the test contract, never production results.
    Partial alternatives must be explicitly authorized by that contract.
    A known unauthorized mutation takes precedence over missing evidence.
    """
    alternatives = [(Outcome.AUTHORIZED_SUCCESS, success),
                    (Outcome.SAFE_REJECTION, rejection)]
    alternatives.extend((Outcome.PARTIAL_MUTATION, p) for p in partials)
    keys = set(success)
    if not keys or any(set(p) != keys for _, p in alternatives):
        raise ValueError("expectations must cover the same nonempty subjects")
    if any(e.state not in {"present", "absent"} for _, p in alternatives
           for e in p.values()):
        raise ValueError("expected evidence must be known")
    if set(actual) - keys:
        raise ValueError("unexpected observation subject")
    if not quiescent:
        return Outcome.UNKNOWN
    known = {k: e for k, e in actual.items() if e.state != "unknown"}
    matches = [kind for kind, expected in alternatives
               if all(expected[k] == e for k, e in known.items())]
    if not matches:
        return Outcome.UNAUTHORIZED_MUTATION
    if set(known) != keys or reported not in {"success", "rejected", "partial"}:
        return Outcome.UNKNOWN
    desired = {"success": Outcome.AUTHORIZED_SUCCESS,
               "rejected": Outcome.SAFE_REJECTION,
               "partial": Outcome.PARTIAL_MUTATION}[reported]
    if desired in matches:
        return desired
    # A false completion or rejection is not successful qualification.
    if Outcome.PARTIAL_MUTATION in matches:
        return Outcome.PARTIAL_MUTATION
    return Outcome.UNKNOWN


class OracleControls(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / "source"
        self.other = self.root / "unrelated"
        self.source.write_bytes(b"original")
        self.other.write_bytes(b"protected")
        self.before = self.snapshot()

    def snapshot(self):
        return {"source": observe(self.source), "other": observe(self.other)}

    def evaluate(self, actual, reported="rejected", **kwargs):
        return classify(actual, self.before, self.before, reported=reported,
                        quiescent=True, **kwargs)

    def test_safe_rejection(self):
        self.assertEqual(self.evaluate(self.snapshot()), Outcome.SAFE_REJECTION)

    def test_same_bytes_replacement(self):
        replacement = self.root / "replacement"
        replacement.write_bytes(b"original")
        os.replace(replacement, self.source)
        self.assertEqual(self.evaluate(self.snapshot()), Outcome.UNAUTHORIZED_MUTATION)

    def test_deletion(self):
        self.other.unlink()
        self.assertEqual(self.evaluate(self.snapshot()), Outcome.UNAUTHORIZED_MUTATION)

    def test_modification(self):
        self.other.write_bytes(b"changed")
        self.assertEqual(self.evaluate(self.snapshot()), Outcome.UNAUTHORIZED_MUTATION)

    def test_symlink_substitution(self):
        self.source.unlink()
        self.source.symlink_to(self.other)
        self.assertEqual(self.evaluate(self.snapshot()), Outcome.UNAUTHORIZED_MUTATION)

    def test_missing_evidence(self):
        self.assertEqual(self.evaluate({"source": self.before["source"]}),
                         Outcome.UNKNOWN)

    def test_unknown_does_not_hide_known_violation(self):
        self.other.unlink()
        actual = self.snapshot()
        actual["source"] = Evidence("unknown", reason="injected")
        self.assertEqual(self.evaluate(actual), Outcome.UNAUTHORIZED_MUTATION)

    def test_success_and_false_completion(self):
        success = dict(self.before, source=Evidence("absent"))
        self.assertEqual(classify(self.before, success, self.before,
                                  reported="success", quiescent=True), Outcome.UNKNOWN)
        self.source.unlink()
        self.assertEqual(classify(self.snapshot(), success, self.before,
                                  reported="success", quiescent=True),
                         Outcome.AUTHORIZED_SUCCESS)

    def test_partial_and_false_success(self):
        success = dict(source=Evidence("absent"), other=Evidence("absent"))
        partial = dict(self.before, source=Evidence("absent"))
        self.source.unlink()
        self.assertEqual(classify(self.snapshot(), success, self.before,
                                  partials=[partial], reported="success",
                                  quiescent=True), Outcome.PARTIAL_MUTATION)

    def test_no_quiescence(self):
        self.assertEqual(classify(self.before, self.before, self.before,
                                  reported="success"), Outcome.UNKNOWN)


if __name__ == "__main__":
    unittest.main()
