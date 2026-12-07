#!/usr/bin/env python3
"""4.5a: final-state directory metadata comparison, not history proof.

Expected tree membership and identities are supplied by the case, never
learned from the final observation. Only explicitly named surviving
directories may vary size/mtime/ctime. Link count and mode remain exact.
No claim about uid/gid, ACLs, xattrs, atime or persistent incarnation:
the current collector does not record those fields.
"""
from dataclasses import replace
import os
import stat
import tempfile
import unittest
from pathlib import Path

from shared_filesystem_evidence import collect, mount_id, EvidenceError
from shared_filesystem_integrity import Evidence


def compare_tree(expected, actual, *, incidental=()):
    """Return True, False or None (incomplete), for final state only.

    Paths are tuples of literal child names relative to the observed root.
    Permissions apply to this expected alternative only, not rejection.
    """
    allowed = frozenset(incidental)
    visited = set()

    def directory(node):
        return (node.state == "present" and node.payload
                and node.payload[0] == "directory")

    def walk(want, got, path):
        permitted = path in allowed
        if permitted:
            if not directory(want) or want.identity is None:
                raise ValueError("permission requires an identified directory")
            visited.add(path)
        if got.state == "unknown":
            return None
        if want.state != got.state or want.identity != got.identity:
            return False
        if want.state == "absent":
            return want == got
        if want.state != "present":
            raise ValueError("expected evidence must be complete")
        if permitted:
            if not directory(got) or not want.metadata or not got.metadata:
                return False
            if len(want.metadata) != 5 or len(got.metadata) != 5:
                raise ValueError("unexpected fingerprint shape")
            if not stat.S_ISDIR(want.metadata[0]):
                raise ValueError("invalid directory metadata")
            if want.metadata[:2] != got.metadata[:2]:
                return False
        elif want.metadata != got.metadata:
            return False
        if not directory(want):
            return want.payload == got.payload
        if not directory(got):
            return False
        children = dict(want.payload[1])
        observed = dict(got.payload[1])
        if children.keys() != observed.keys():
            return False
        results = [walk(child, observed[name], path + (name,))
                   for name, child in children.items()]
        return False if False in results else None if None in results else True

    # Validate permissions independently of actual evidence, including
    # paths below an unavailable observation.
    for path in allowed:
        if not isinstance(path, tuple):
            raise ValueError("permission path must be a tuple")
        node = expected
        for name in path:
            if not directory(node) or name not in dict(node.payload[1]):
                raise ValueError("permission outside expected tree")
            node = dict(node.payload[1])[name]
        if not directory(node) or node.identity is None:
            raise ValueError("permission requires an identified directory")
    return walk(expected, actual, ())


class MetadataControls(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.fd)
        try:
            mount_id(self.fd)
        except (OSError, EvidenceError, ValueError):
            self.skipTest("mount evidence unavailable")
        for name in ("target", "guard"):
            (self.root / name).mkdir()
            (self.root / name / "leaf").write_bytes(b"original")
        self.before = collect(self.fd)
        self.assertEqual(self.before.state, "present")
        children = dict(self.before.payload[1])
        children["target"] = replace(children["target"], payload=("directory", ()))
        self.success = replace(self.before, payload=("directory", tuple(sorted(children.items()))))

    def remove(self):
        (self.root / "target/leaf").unlink()

    def compare(self, actual=None):
        return compare_tree(self.success, collect(self.fd) if actual is None else actual,
                            incidental=(("target",),))

    def test_authorized_child_removal(self):
        self.remove()
        self.assertIs(self.compare(), True)

    def test_rejection_exact(self):
        self.assertIs(compare_tree(self.before, collect(self.fd)), True)

    def test_mode_change_rejected(self):
        self.remove()
        target = self.root / "target"
        target.chmod(stat.S_IMODE(target.stat().st_mode) ^ 0o100)
        self.assertIs(self.compare(), False)

    def test_replacement_rejected(self):
        self.remove()
        (self.root / "target").rename(self.root / "retired")
        (self.root / "target").mkdir()
        actual = collect(self.fd)
        # Restrict to the expected names to isolate identity comparison.
        actual = replace(actual, metadata=self.before.metadata,
                         payload=("directory", tuple((n, e) for n, e in actual.payload[1]
                                                     if n != "retired")))
        self.assertIs(self.compare(actual), False)

    def test_unrelated_change_rejected(self):
        self.remove()
        (self.root / "guard/leaf").write_bytes(b"changed")
        self.assertIs(self.compare(), False)

    def test_unexpected_child_rejected(self):
        self.remove()
        (self.root / "target/extra").touch()
        self.assertIs(self.compare(), False)

    def test_missing_evidence(self):
        self.assertIsNone(self.compare(Evidence("unknown")))

    def test_invalid_permission(self):
        with self.assertRaises(ValueError):
            compare_tree(self.before, self.before, incidental=(("guard", "leaf"),))

    def test_link_count_not_ignored(self):
        self.remove()
        actual = collect(self.fd)
        children = dict(actual.payload[1])
        target = children["target"]
        children["target"] = replace(target, metadata=(target.metadata[0],
            target.metadata[1]+1, *target.metadata[2:]))
        actual = replace(actual, payload=("directory", tuple(sorted(children.items()))))
        self.assertIs(self.compare(actual), False)


if __name__ == "__main__":
    unittest.main()
