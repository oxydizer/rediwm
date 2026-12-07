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


def compare_tree(expected, actual, *, incidental=(), link_deltas=None):
    """Return True, False or None (incomplete), for final state only.

    Paths are tuples of literal child names relative to the observed root.
    Permissions apply to this expected alternative only, not rejection.
    """
    allowed = frozenset(incidental)
    deltas = {} if link_deltas is None else dict(link_deltas)
    if any(type(delta) is not int or delta == 0 for delta in deltas.values()):
        raise ValueError("link-count deltas must be nonzero integers")
    permitted_paths = allowed | deltas.keys()

    def validate_expected(node, depth=0):
        if depth > 64:
            raise ValueError("expected evidence too deep")
        if node.state == "absent":
            if node != Evidence("absent"):
                raise ValueError("invalid absent expectation")
            return
        if (node.state != "present" or not isinstance(node.identity, tuple)
                or len(node.identity) != 2
                or not isinstance(node.metadata, tuple)
                or len(node.metadata) != 5
                or not isinstance(node.payload, tuple) or not node.payload):
            raise ValueError("expected evidence must be complete")
        mode = node.metadata[0]
        if stat.S_ISDIR(mode):
            if len(node.payload) != 2 or node.payload[0] != "directory":
                raise ValueError("invalid directory payload")
            entries = node.payload[1]
            if not isinstance(entries, tuple):
                raise ValueError("invalid directory entries")
            seen = set()
            for name, child in entries:
                if (not isinstance(name, str) or name in ("", ".", "..")
                        or "/" in name or "\x00" in name or name in seen):
                    raise ValueError("invalid or duplicate child name")
                seen.add(name)
                validate_expected(child, depth + 1)
        elif stat.S_ISREG(mode):
            if len(node.payload) != 3 or node.payload[0] != "file":
                raise ValueError("invalid file payload")
        elif stat.S_ISLNK(mode):
            if len(node.payload) != 2 or node.payload[0] != "symlink":
                raise ValueError("invalid symlink payload")
        else:
            raise ValueError("unsupported expected type")

    validate_expected(expected)

    def directory(node):
        return (node.state == "present" and node.payload
                and node.payload[0] == "directory")

    def walk(want, got, path):
        permitted = path in permitted_paths
        if permitted:
            if not directory(want) or want.identity is None:
                raise ValueError("permission requires an identified directory")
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
            if want.metadata[0] != got.metadata[0]:
                return False
            if got.metadata[1] != want.metadata[1] + deltas.get(path, 0):
                return False
            if path not in allowed and want.metadata[2:] != got.metadata[2:]:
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
    for path in permitted_paths:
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

    def synthetic_link_change(self, subject, delta, *, mode_delta=0):
        children = dict(self.before.payload[1])
        item = children[subject]
        meta = item.metadata
        children[subject] = replace(item, metadata=(
            meta[0] ^ mode_delta, meta[1] + delta, *meta[2:]))
        return replace(self.before, payload=(
            "directory", tuple(sorted(children.items()))))

    def test_explicit_directory_link_count_delta(self):
        actual = self.synthetic_link_change("target", 1)
        self.assertIs(compare_tree(self.before, actual,
            incidental=(("target",),), link_deltas={("target",): 1}), True)
        self.assertIs(compare_tree(self.before, actual,
            incidental=(("target",),)), False)

    def test_wrong_directory_link_count_delta(self):
        actual = self.synthetic_link_change("target", 2)
        self.assertIs(compare_tree(self.before, actual,
            incidental=(("target",),), link_deltas={("target",): 1}), False)

    def test_permission_mode_not_bypassed_by_link_delta(self):
        actual = self.synthetic_link_change("target", 1, mode_delta=0o100)
        self.assertIs(compare_tree(self.before, actual,
            incidental=(("target",),), link_deltas={("target",): 1}), False)

    def test_unrelated_link_count_change_still_fails(self):
        actual = self.synthetic_link_change("guard", 1)
        self.assertIs(compare_tree(self.before, actual,
            incidental=(("target",),), link_deltas={("target",): 1}), False)

    def test_invalid_link_delta_permissions(self):
        with self.assertRaises(ValueError):
            compare_tree(self.before, self.before, link_deltas={("target",): True})
        with self.assertRaises(ValueError):
            compare_tree(self.before, self.before, link_deltas={("guard", "leaf"): 1})

    def test_unknown_expected_is_invalid(self):
        with self.assertRaises(ValueError):
            compare_tree(Evidence("unknown"), self.before)

    def test_incomplete_expected_is_invalid(self):
        with self.assertRaises(ValueError):
            compare_tree(Evidence("present"), self.before)

    def test_duplicate_expected_child_is_invalid(self):
        guard = dict(self.before.payload[1])["guard"]
        bad = replace(self.before, payload=(
            "directory", (("guard", guard), ("guard", guard))))
        with self.assertRaises(ValueError):
            compare_tree(bad, self.before)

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
