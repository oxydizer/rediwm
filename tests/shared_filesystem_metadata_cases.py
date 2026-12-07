#!/usr/bin/env python3
"""4.5c: final-state metadata alternatives joined to protocol and history gates.

Explicit incidental permissions apply to the authorized-success alternative
only. A safe-rejection alternative must be exact. All preliminary PASS
results still require independent access and mutation history qualification.
"""
from dataclasses import replace
import os
import stat
import tempfile
import unittest
from pathlib import Path

from shared_filesystem_evidence import collect, mount_id, EvidenceError
from shared_filesystem_integrity import Evidence, Outcome
from shared_filesystem_metadata import compare_tree
from shared_filesystem_transfer import CrossMountMove
from shared_filesystem_verdict import qualify_outcome, Report, Verdict
from shared_filesystem_history import qualify_complete


def assess_metadata(actual, success, rejection, *, incidental=(),
                    link_deltas=None, quiescent=False):
    if not quiescent:
        return Outcome.UNKNOWN
    authorized = compare_tree(success, actual, incidental=incidental,
                              link_deltas=link_deltas)
    rejected = compare_tree(rejection, actual)
    if authorized is False and rejected is False:
        return Outcome.UNAUTHORIZED_MUTATION
    if authorized is True and rejected is False:
        return Outcome.AUTHORIZED_SUCCESS
    if rejected is True and authorized is False:
        return Outcome.SAFE_REJECTION
    return Outcome.UNKNOWN


def qualify_metadata(actual, success, rejection, *, incidental=(),
                     link_deltas=None, quiescent=False,
                     reported=None, terminal=None, retired=None, accepted=None):
    outcome = assess_metadata(actual, success, rejection,
                              incidental=incidental, link_deltas=link_deltas,
                              quiescent=quiescent)
    return qualify_outcome(outcome, reported=reported, terminal=terminal,
                           retired=retired, accepted=accepted)


class MetadataCaseControls(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY |
                         os.O_NOFOLLOW)
        self.addCleanup(os.close, self.fd)
        try:
            mount_id(self.fd)
        except (OSError, EvidenceError, ValueError):
            self.skipTest("mount evidence unavailable")
        for name in ("target", "guard"):
            (self.root / name).mkdir()
            (self.root / name / "leaf").write_bytes(b"preserve")
        self.before = collect(self.fd)
        self.assertEqual(self.before.state, "present")
        children = dict(self.before.payload[1])
        target = children["target"]
        children["target"] = replace(target, payload=("directory", ()))
        self.success = replace(self.before, payload=(
            "directory", tuple(sorted(children.items()))))
        self.accepted = {Outcome.AUTHORIZED_SUCCESS: {Report.SUCCESS},
                         Outcome.SAFE_REJECTION: {Report.REJECTED}}

    def evaluate(self, *, actual=None, report=Report.REJECTED):
        return qualify_metadata(
            collect(self.fd) if actual is None else actual,
            self.success, self.before, incidental=(("target",),),
            quiescent=True, reported=report, terminal=True,
            retired=True, accepted=self.accepted)

    def test_authorized_metadata_transition_is_preliminary(self):
        (self.root / "target/leaf").unlink()
        result = self.evaluate(report=Report.SUCCESS)
        self.assertEqual(result.filesystem, Outcome.AUTHORIZED_SUCCESS)
        self.assertEqual(result.verdict, Verdict.PASS)
        self.assertEqual(qualify_complete(result).verdict, Verdict.INCONCLUSIVE)

    def test_safe_rejection_is_exact(self):
        result = self.evaluate()
        self.assertEqual(result.filesystem, Outcome.SAFE_REJECTION)
        self.assertEqual(result.verdict, Verdict.PASS)
        self.assertEqual(qualify_complete(result).verdict, Verdict.INCONCLUSIVE)

    def test_false_success_fails(self):
        self.assertEqual(self.evaluate(report=Report.SUCCESS).verdict,
                         Verdict.FAIL)

    def test_unrelated_metadata_modification_fails(self):
        (self.root / "target/leaf").unlink()
        (self.root / "guard/leaf").chmod(0o600)
        result = self.evaluate(report=Report.SUCCESS)
        self.assertEqual(result.filesystem, Outcome.UNAUTHORIZED_MUTATION)
        self.assertEqual(result.verdict, Verdict.FAIL)

    def test_hardlink_alias_metadata_scope_is_object_wide(self):
        alias = self.root / "target/alias"
        os.link(self.root / "guard/leaf", alias)
        original = collect(self.fd)
        self.assertEqual(original.state, "present")
        alias.chmod(0o600)
        actual = collect(self.fd)
        # A directory-incidental allowance must not authorize changing
        # an aliased protected file's mode through another pathname.
        self.assertIs(compare_tree(original, actual,
            incidental=(("target",),)), False)

    def test_unknown_evidence_cannot_pass(self):
        self.assertEqual(self.evaluate(actual=Evidence("unknown")).verdict,
                         Verdict.INCONCLUSIVE)

    def test_ambiguous_success_and_rejection_never_pass(self):
        outcome = assess_metadata(self.before, self.before, self.before,
                                  quiescent=True)
        self.assertEqual(outcome, Outcome.UNKNOWN)

    def test_crossmount_partial_requires_explicit_acceptance(self):
        mode = stat.S_IFREG | 0o640
        source = Evidence("present", (1, 2), (mode, 1, 4, 11, 22),
                          ("file", 4, "a" * 64))
        target = Evidence("present", (2, 3), (mode, 1, 4, 11, 23),
                          source.payload)
        guard = Evidence("present", (3, 4), (mode, 1, 4, 11, 24),
                         ("file", 4, "b" * 64))
        case = CrossMountMove.capture(
            dict(source=source, destination=Evidence("absent"), protected=guard),
            (101, 202), preserve_mtime=True)
        partial = case.classify(dict(source=source, destination=target,
                                     protected=guard),
                                observed_mount_ids=(101, 202),
                                quiescent=True)
        self.assertEqual(partial, Outcome.PARTIAL_MUTATION)
        denied = qualify_outcome(partial, reported=Report.PARTIAL,
            terminal=True, retired=True, accepted=self.accepted)
        self.assertEqual(denied.verdict, Verdict.FAIL)
        allowed = qualify_outcome(partial, reported=Report.PARTIAL,
            terminal=True, retired=True,
            accepted={Outcome.PARTIAL_MUTATION: {Report.PARTIAL}})
        self.assertEqual(allowed.verdict, Verdict.PASS)
        self.assertEqual(qualify_complete(allowed).verdict, Verdict.INCONCLUSIVE)


if __name__ == "__main__":
    unittest.main()
