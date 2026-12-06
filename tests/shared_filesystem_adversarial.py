#!/usr/bin/env python3
"""Disposable adversarial filesystem fixtures and independent self-tests.

No RediWM process, host Desktop/Trash, mount operations or production hooks.
Mutations are explicit operations performed only within a private temp root.
These fixtures do not create deterministic production race barriers.
"""
import os
from pathlib import Path
import tempfile
import unittest

from shared_filesystem_integrity import Evidence, Outcome, classify, observe


class AdversarialFixture:
    """Own a private namespace and retain named filesystem evidence."""

    def __init__(self):
        self._temp = tempfile.TemporaryDirectory(prefix="rediwm-integrity-")
        self.root = Path(self._temp.name)
        self.source = self.root / "source"
        self.destination = self.root / "destination"
        self.guard = self.root / "unrelated"
        self.ancestor = self.root / "ancestor"
        self.child = self.ancestor / "entry"
        self.source.write_bytes(b"original source")
        self.destination.write_bytes(b"existing destination")
        self.guard.write_bytes(b"protected unrelated")
        self.ancestor.mkdir()
        self.child.write_bytes(b"nested content")
        self.before = self.snapshot()

    def close(self):
        self._temp.cleanup()

    def snapshot(self):
        """Capture selected objects AND top-level namespace membership.

        This is not an atomic snapshot. Require quiescence before using it as
        an oracle observation. No path outside self.root is accessed.
        """
        result = {
            "source": observe(self.source),
            "destination": observe(self.destination),
            "unrelated": observe(self.guard),
            "ancestor": observe(self.ancestor),
            "child": observe(self.child),
        }
        try:
            names = tuple(sorted(os.listdir(self.root)))
            result["namespace"] = Evidence("present", payload=("names", names))
        except OSError as exc:
            result["namespace"] = Evidence("unknown", reason=str(exc))
        return result

    def expected_removed(self, *subjects):
        """Build an explicit expected state for deleting top-level subjects."""
        allowed = {"source", "destination", "unrelated"}
        if not set(subjects) <= allowed:
            raise ValueError("only top-level file subjects can be removed")
        expected = dict(self.before)
        for subject in subjects:
            expected[subject] = Evidence("absent")
        names = set(self.before["namespace"].payload[1]) - set(subjects)
        expected["namespace"] = Evidence("present", payload=("names", tuple(sorted(names))))
        return expected

    def replace_file(self, which):
        """Replace the entry with a new inode containing identical bytes."""
        if which not in {"source", "destination"}:
            raise ValueError("replacement is restricted to fixture entries")
        target = getattr(self, which)
        staging = self.root / "replacement-staging"
        staging.write_bytes(target.read_bytes())
        os.replace(staging, target)

    def replace_ancestor(self):
        """Replace an ancestor with an independent directory, same contents.

        The rename/create sequence is NOT atomic and must not be mistaken
        for a race guarantee. Both trees stay inside the fixture.
        """
        self.ancestor.rename(self.root / "retired-ancestor")
        self.ancestor.mkdir()
        self.child.write_bytes(b"nested content")

    def alias_ancestor(self):
        """Replace a real ancestor with a symlink into another private tree."""
        self.ancestor.rename(self.root / "retired-ancestor")
        alternate = self.root / "alternate-ancestor"
        alternate.mkdir()
        (alternate / "entry").write_bytes(b"nested content")
        self.ancestor.symlink_to(alternate, target_is_directory=True)

    def substitute_dangling_source(self):
        self.source.unlink()
        self.source.symlink_to("does-not-exist")

    def hardlink_destination_to_guard(self):
        self.destination.unlink()
        os.link(self.guard, self.destination)

    def report(self, reported="rejected", *, success=None, partials=()):
        """Do not use the observed mutation to derive expectations."""
        return classify(
            self.snapshot(),
            success if success is not None else self.expected_removed("source"),
            self.before,
            partials=partials,
            reported=reported,
            quiescent=True,
        )


class AdversarialFixtureControls(unittest.TestCase):
    def setUp(self):
        self.fixture = AdversarialFixture()
        self.addCleanup(self.fixture.close)

    def test_unmodified_fixture_is_safe_rejection(self):
        self.assertEqual(self.fixture.report(), Outcome.SAFE_REJECTION)

    def test_source_replacement_with_identical_bytes(self):
        before = self.fixture.before["source"]
        self.fixture.replace_file("source")
        after = self.fixture.snapshot()
        self.assertEqual(before.payload, after["source"].payload)
        self.assertNotEqual(before.identity, after["source"].identity)
        self.assertEqual(after["unrelated"], self.fixture.before["unrelated"])
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_conflict_destination_replacement_with_identical_bytes(self):
        before = self.fixture.before["destination"]
        self.fixture.replace_file("destination")
        after = self.fixture.snapshot()
        self.assertEqual(before.payload, after["destination"].payload)
        self.assertNotEqual(before.identity, after["destination"].identity)
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_recreated_ancestor_with_identical_child_bytes(self):
        before = self.fixture.before
        self.fixture.replace_ancestor()
        actual = self.fixture.snapshot()
        self.assertEqual(before["child"].payload, actual["child"].payload)
        self.assertNotEqual(before["ancestor"].identity, actual["ancestor"].identity)
        self.assertEqual(observe(self.fixture.root / "retired-ancestor" / "entry").payload,
                         before["child"].payload)
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_ancestor_symlink_alias(self):
        before = self.fixture.before
        self.fixture.alias_ancestor()
        actual = self.fixture.snapshot()
        self.assertEqual(actual["ancestor"].payload[0], "symlink")
        self.assertEqual(before["child"].payload, actual["child"].payload)
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_dangling_symlink_substitution(self):
        self.fixture.substitute_dangling_source()
        self.assertEqual(self.fixture.snapshot()["source"].payload,
                         ("symlink", "does-not-exist"))
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_hardlink_alias_to_protected_object(self):
        guard_inode = self.fixture.before["unrelated"].identity
        self.fixture.hardlink_destination_to_guard()
        actual = self.fixture.snapshot()
        self.assertEqual(actual["destination"].identity, guard_inode)
        self.assertEqual(actual["unrelated"].identity, guard_inode)
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_unauthorized_unrelated_modification(self):
        self.fixture.guard.write_bytes(b"tampered")
        self.assertEqual(self.fixture.report(), Outcome.UNAUTHORIZED_MUTATION)

    def test_known_violation_even_with_missing_source_evidence(self):
        self.fixture.guard.unlink()
        actual = self.fixture.snapshot()
        actual["source"] = Evidence("unknown", reason="injected acquisition failure")
        self.assertEqual(classify(actual, self.fixture.expected_removed("source"),
                                  self.fixture.before, reported="rejected",
                                  quiescent=True), Outcome.UNAUTHORIZED_MUTATION)

    def test_unknown_when_evidence_is_missing_without_known_violation(self):
        actual = self.fixture.snapshot()
        actual["source"] = Evidence("unknown", reason="injected acquisition failure")
        self.assertEqual(classify(actual, self.fixture.expected_removed("source"),
                                  self.fixture.before, reported="rejected",
                                  quiescent=True), Outcome.UNKNOWN)

    def test_partial_mutation_cannot_be_reported_as_success(self):
        self.fixture.source.unlink()
        partial = self.fixture.expected_removed("source")
        all_removed = self.fixture.expected_removed("source", "destination")
        self.assertEqual(self.fixture.report("success", success=all_removed,
                                             partials=(partial,)),
                         Outcome.PARTIAL_MUTATION)

    def test_verified_authorized_removal(self):
        self.fixture.source.unlink()
        self.assertEqual(self.fixture.report("success"), Outcome.AUTHORIZED_SUCCESS)

    def test_false_completion_on_unchanged_fixture(self):
        self.assertEqual(self.fixture.report("success"), Outcome.UNKNOWN)


if __name__ == "__main__":
    unittest.main()
