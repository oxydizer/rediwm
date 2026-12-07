#!/usr/bin/env python3
"""4.5b: cross-mount copy-before-detach final-state compatibility.

This is NOT operation-history qualification. The caller must separately
observe access, publication, detachment, recovery and the participating mount
identities. It does not infer causal authorization from a matching digest.
"""
from dataclasses import dataclass
from types import MappingProxyType
import re
import stat
import unittest

from shared_filesystem_integrity import Evidence, Outcome


def regular(evidence):
    return (evidence.state == "present" and evidence.identity is not None
            and evidence.metadata is not None and len(evidence.metadata) == 5
            and stat.S_ISREG(evidence.metadata[0])
            and evidence.payload is not None
            and len(evidence.payload) == 3 and evidence.payload[0] == "file"
            and evidence.payload[1] == evidence.metadata[2]
            and isinstance(evidence.payload[2], str)
            and re.fullmatch(r"[0-9a-f]{64}", evidence.payload[2]) is not None)


@dataclass(frozen=True)
class CrossMountMove:
    before: object
    mount_ids: tuple
    preserve_mtime: bool

    @classmethod
    def capture(cls, before, mount_ids, *, preserve_mtime):
        if not isinstance(before, dict) or set(before) != {
                "source", "destination", "protected"}:
            raise ValueError("requires source/destination/protected evidence")
        if not regular(before["source"]) or before["destination"] != Evidence("absent"):
            raise ValueError("requires known original source and empty destination")
        protected = before["protected"]
        if (protected.state != "present" or protected.identity is None
                or protected.metadata is None or protected.payload is None):
            raise ValueError("protected domain must have full evidence")
        if not (isinstance(mount_ids, tuple) and len(mount_ids) == 2
                and all(type(x) is int and x >= 0 for x in mount_ids)
                and mount_ids[0] != mount_ids[1]):
            raise ValueError("distinct, independently acquired mount IDs required")
        if type(preserve_mtime) is not bool:
            raise ValueError("explicit mtime fidelity required")
        return cls(MappingProxyType(dict(before)), mount_ids, preserve_mtime)

    def classify(self, actual, *, observed_mount_ids=None, quiescent=False):
        if not quiescent or observed_mount_ids != self.mount_ids:
            return Outcome.UNKNOWN
        if set(actual) - set(self.before):
            raise ValueError("unwatched subjects outside the contract")
        known = {name: e for name, e in actual.items()
                 if e.state in ("present", "absent")}
        if any(e.state not in ("present", "absent", "unknown")
               for e in actual.values()):
            raise ValueError("invalid observation")
        # A proven protected-domain change must not be hidden by missing
        # source or destination observations.
        protected = known.get("protected")
        if protected is not None and protected != self.before["protected"]:
            return Outcome.UNAUTHORIZED_MUTATION
        src = known.get("source")
        dst = known.get("destination")
        original = self.before["source"]
        if src is not None and src not in (original, Evidence("absent")):
            return Outcome.UNAUTHORIZED_MUTATION
        if dst is not None and dst != Evidence("absent"):
            if not regular(dst):
                return Outcome.UNAUTHORIZED_MUTATION
            if dst.identity == original.identity or dst.identity == (
                    self.before["protected"].identity):
                return Outcome.UNAUTHORIZED_MUTATION
            # Never relax content, object type, permissions, link count or
            # size as incidental timestamp changes.
            a, b = original.metadata, dst.metadata
            if (dst.payload != original.payload or a[0] != b[0]
                    or b[1] != 1 or a[2] != b[2]
                    or (self.preserve_mtime and a[3] != b[3])):
                return Outcome.UNAUTHORIZED_MUTATION
        if set(known) != set(self.before):
            return Outcome.UNKNOWN
        if src == original and dst == Evidence("absent"):
            return Outcome.SAFE_REJECTION
        if dst is not None and dst.state == "present":
            if src == Evidence("absent"):
                return Outcome.AUTHORIZED_SUCCESS
            if src == original:
                return Outcome.PARTIAL_MUTATION
        return Outcome.UNAUTHORIZED_MUTATION


class TransferMetadataControls(unittest.TestCase):
    def setUp(self):
        mode = stat.S_IFREG | 0o640
        self.source = Evidence("present", (1, 10), (mode, 1, 4, 11, 22),
                               ("file", 4, "a" * 64))
        self.target = Evidence("present", (2, 20), (mode, 1, 4, 11, 91),
                               self.source.payload)
        self.guard = Evidence("present", (3, 30), (mode, 1, 3, 11, 30),
                              ("file", 3, "b" * 64))
        self.before = dict(source=self.source, destination=Evidence("absent"),
                           protected=self.guard)
        self.case = CrossMountMove.capture(self.before, (100, 200),
                                           preserve_mtime=True)

    def evaluate(self, source=None, destination=None, protected=None, **kwargs):
        observed = dict(source=self.source if source is None else source,
                        destination=Evidence("absent") if destination is None else destination,
                        protected=self.guard if protected is None else protected)
        return self.case.classify(observed, observed_mount_ids=(100, 200),
                                  quiescent=True, **kwargs)

    def test_full_transfer_candidate(self):
        self.assertEqual(self.evaluate(Evidence("absent"), self.target),
                         Outcome.AUTHORIZED_SUCCESS)

    def test_safe_rejection(self):
        self.assertEqual(self.evaluate(), Outcome.SAFE_REJECTION)

    def test_partial_publication_remains_partial(self):
        self.assertEqual(self.evaluate(destination=self.target),
                         Outcome.PARTIAL_MUTATION)

    def test_original_identity_cannot_be_reused(self):
        from dataclasses import replace
        self.assertEqual(self.evaluate(Evidence("absent"),
                         replace(self.target, identity=self.source.identity)),
                         Outcome.UNAUTHORIZED_MUTATION)

    def test_payload_mismatch_rejected(self):
        from dataclasses import replace
        self.assertEqual(self.evaluate(Evidence("absent"),
                         replace(self.target, payload=("file", 4, "c" * 64))),
                         Outcome.UNAUTHORIZED_MUTATION)

    def test_mode_and_link_count_are_not_incidental(self):
        from dataclasses import replace
        for metadata in ((self.target.metadata[0] ^ 0o100,
                          *self.target.metadata[1:]),
                         (self.target.metadata[0], 2, *self.target.metadata[2:])):
            self.assertEqual(self.evaluate(Evidence("absent"),
                             replace(self.target, metadata=metadata)),
                             Outcome.UNAUTHORIZED_MUTATION)

    def test_fidelity_policy_is_explicit(self):
        from dataclasses import replace
        modified = replace(self.target, metadata=(
            self.target.metadata[0], 1, 4, 12, 91))
        self.assertEqual(self.evaluate(Evidence("absent"), modified),
                         Outcome.UNAUTHORIZED_MUTATION)
        relaxed = CrossMountMove.capture(self.before, (100, 200),
                                        preserve_mtime=False)
        self.assertEqual(relaxed.classify(dict(source=Evidence("absent"),
                          destination=modified, protected=self.guard),
                          observed_mount_ids=(100, 200), quiescent=True),
                         Outcome.AUTHORIZED_SUCCESS)

    def test_protected_change_overrides_missing_subject(self):
        from dataclasses import replace
        changed = replace(self.guard, identity=(3, 31))
        self.assertEqual(self.case.classify(dict(
            source=Evidence("unknown"), protected=changed),
            observed_mount_ids=(100, 200), quiescent=True),
            Outcome.UNAUTHORIZED_MUTATION)

    def test_missing_evidence_is_unknown(self):
        self.assertEqual(self.case.classify(dict(source=Evidence("unknown"),
            destination=self.target, protected=self.guard),
            observed_mount_ids=(100, 200), quiescent=True), Outcome.UNKNOWN)

    def test_unverified_mounts_and_quiescence_unknown(self):
        self.assertEqual(self.case.classify(self.before,
            observed_mount_ids=None, quiescent=True), Outcome.UNKNOWN)
        self.assertEqual(self.case.classify(self.before,
            observed_mount_ids=(100, 200), quiescent=False), Outcome.UNKNOWN)

    def test_source_replacement_rejected(self):
        from dataclasses import replace
        self.assertEqual(self.evaluate(source=replace(
            self.source, identity=(1, 11))), Outcome.UNAUTHORIZED_MUTATION)

    def test_incomplete_protected_evidence_rejected(self):
        missing = dict(self.before, protected=Evidence("present"))
        with self.assertRaises(ValueError):
            CrossMountMove.capture(missing, (100, 200),
                                   preserve_mtime=True)

    def test_invalid_original_policy(self):
        with self.assertRaises(ValueError):
            CrossMountMove.capture(self.before, (100, 100),
                                   preserve_mtime=True)
        with self.assertRaises(ValueError):
            CrossMountMove.capture(self.before, (100, 200),
                                   preserve_mtime=None)


if __name__ == "__main__":
    unittest.main()
