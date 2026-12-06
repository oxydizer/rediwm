#!/usr/bin/env python3
"""Independent strict rejection contract for directory replacement fixtures.

Original and replacement trees remain separately named. No production
hooks, extra production descriptors, or claims of incarnation proof.
"""
from dataclasses import dataclass
from types import MappingProxyType
import os
from pathlib import Path
import tempfile
import unittest

from shared_filesystem_integration import observe_domains
from shared_filesystem_evidence import mount_id, EvidenceError
from shared_filesystem_integrity import Evidence, Outcome
from shared_filesystem_verdict import Qualification, Report, Verdict


def domain(name):
    return ("domain", name)


def namespace(*names):
    return Evidence("present", payload=("names", tuple(sorted(names))))


def complete(snapshot):
    return all(e.state in ("present", "absent") for e in snapshot.values())


@dataclass(frozen=True)
class ReplacementContract:
    original: object
    target: str
    retired: str

    @classmethod
    def capture(cls, snapshot, target, retired):
        if target == retired or not complete(snapshot):
            raise ValueError("invalid original authorization evidence")
        if (snapshot[domain(target)].state != "present"
                or snapshot[domain(retired)].state != "absent"):
            raise ValueError("target must exist and retired name must be absent")
        return cls(MappingProxyType(dict(snapshot)), target, retired)

    def verify_injection(self, snapshot):
        """Verify the prescribed rename and independent replacement.

        Rename may change the original directory ctime only. All descendants
        and unrelated domains must remain unchanged. Replacement must have
        the same child payloads, but independent object identities.
        """
        if set(snapshot) != set(self.original) or not complete(snapshot):
            return False
        old = self.original[domain(self.target)]
        saved = snapshot[domain(self.retired)]
        new = snapshot[domain(self.target)]
        if any(e.state != "present" or not e.payload
               or e.payload[0] != "directory" or e.identity is None
               or e.metadata is None for e in (old, saved, new)):
            return False
        if (saved.identity != old.identity or saved.payload != old.payload
                or saved.metadata[:-1] != old.metadata[:-1]
                or new.identity == old.identity):
            return False

        def identities_and_contents(node):
            if node.payload[0] == "directory":
                ids = {node.identity}
                contents = []
                for name, child in node.payload[1]:
                    child_ids, child_contents = identities_and_contents(child)
                    ids.update(child_ids)
                    contents.append((name, child_contents))
                return ids, ("directory", tuple(contents))
            return {node.identity}, node.payload

        old_ids, old_contents = identities_and_contents(old)
        new_ids, new_contents = identities_and_contents(new)
        if old_ids & new_ids or old_contents != new_contents:
            return False
        names = self.original[("namespace",)].payload[1]
        if snapshot[("namespace",)] != namespace(*names, self.retired):
            return False
        return all(snapshot[k] == v for k, v in self.original.items()
                   if k not in (domain(self.target), domain(self.retired),
                                ("namespace",)))

    def bind(self, injected):
        if not self.verify_injection(injected):
            raise ValueError("injection not independently verified")
        return BoundRejection(self, MappingProxyType(dict(injected)))


@dataclass(frozen=True)
class BoundRejection:
    authorization: ReplacementContract
    injected: object

    def evaluate(self, actual, *, reported=None, terminal=None,
                 retired=None, quiescent=False):
        # This case permits rejection only. Neither the original at its
        # retired name nor the replacement is authorized for mutation.
        def result(outcome, verdict, reason):
            return Qualification(outcome, reported, verdict, reason)
        if not quiescent:
            return result(Outcome.UNKNOWN, Verdict.INCONCLUSIVE, "not quiescent")
        if set(actual) - set(self.injected):
            raise ValueError("unexpected evidence subject")
        known = {k: v for k, v in actual.items() if v.state != "unknown"}
        if any(self.injected[k] != v for k, v in known.items()):
            return result(Outcome.UNAUTHORIZED_MUTATION, Verdict.FAIL,
                          "protected post-injection state changed")
        if set(known) != set(self.injected):
            return result(Outcome.UNKNOWN, Verdict.INCONCLUSIVE, "missing evidence")
        if reported is not None and reported not in (Report.REJECTED, Report.FAILED):
            return result(Outcome.SAFE_REJECTION, Verdict.FAIL, "incorrect report")
        if reported is None or terminal is not True or retired is not True:
            return result(Outcome.SAFE_REJECTION, Verdict.INCONCLUSIVE,
                          "report or lifecycle evidence missing")
        return result(Outcome.SAFE_REJECTION, Verdict.PASS, "both trees preserved")


class AuthorizationControls(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.addCleanup(os.close, self.fd)
        try:
            mount_id(self.fd)
        except (OSError, EvidenceError, ValueError):
            self.skipTest("mount evidence unavailable")
        for name in ("target", "guard"):
            (self.root / name).mkdir()
            (self.root / name / "leaf").write_bytes(b"same")
        self.contract = ReplacementContract.capture(self.snapshot(), "target", "retired")

    def snapshot(self):
        return observe_domains(self.fd, ("target", "guard", "retired"))

    def inject(self):
        (self.root / "target").rename(self.root / "retired")
        (self.root / "target").mkdir()
        (self.root / "target" / "leaf").write_bytes(b"same")
        return self.snapshot()

    def evaluate(self, bound, actual=None, report=Report.REJECTED):
        return bound.evaluate(self.snapshot() if actual is None else actual,
                              reported=report, terminal=True, retired=True,
                              quiescent=True)

    def test_verified_rejection(self):
        self.assertEqual(self.evaluate(self.contract.bind(self.inject())).verdict,
                         Verdict.PASS)

    def test_original_authorization_immutable(self):
        bound = self.contract.bind(self.inject())
        self.assertNotEqual(bound.authorization.original[domain("target")].identity,
                            bound.injected[domain("target")].identity)
        with self.assertRaises(TypeError):
            bound.authorization.original[domain("target")] = Evidence("absent")

    def test_replacement_mutation_fails(self):
        bound = self.contract.bind(self.inject())
        (self.root / "target" / "leaf").unlink()
        self.assertEqual(self.evaluate(bound).filesystem, Outcome.UNAUTHORIZED_MUTATION)

    def test_original_mutation_fails(self):
        bound = self.contract.bind(self.inject())
        (self.root / "retired" / "leaf").unlink()
        self.assertEqual(self.evaluate(bound).verdict, Verdict.FAIL)

    def test_unrelated_injection_change_rejected(self):
        self.inject()
        (self.root / "guard" / "leaf").write_bytes(b"changed")
        with self.assertRaises(ValueError):
            self.contract.bind(self.snapshot())

    def test_missing_original_rejected(self):
        injected = self.inject()
        injected[domain("retired")] = Evidence("unknown")
        with self.assertRaises(ValueError):
            self.contract.bind(injected)

    def test_hardlinked_replacement_rejected(self):
        self.inject()
        leaf = self.root / "target" / "leaf"
        leaf.unlink()
        os.link(self.root / "retired" / "leaf", leaf)
        with self.assertRaises(ValueError):
            self.contract.bind(self.snapshot())

    def test_false_success_fails(self):
        bound = self.contract.bind(self.inject())
        self.assertEqual(self.evaluate(bound, report=Report.SUCCESS).verdict, Verdict.FAIL)

    def test_missing_final_evidence(self):
        bound = self.contract.bind(self.inject())
        actual = self.snapshot()
        actual[domain("target")] = Evidence("unknown")
        self.assertEqual(self.evaluate(bound, actual).verdict, Verdict.INCONCLUSIVE)

    def test_known_violation_with_missing_evidence(self):
        bound = self.contract.bind(self.inject())
        (self.root / "retired" / "leaf").unlink()
        actual = self.snapshot()
        actual[domain("target")] = Evidence("unknown")
        self.assertEqual(self.evaluate(bound, actual).verdict, Verdict.FAIL)


if __name__ == "__main__":
    unittest.main()
