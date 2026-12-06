#!/usr/bin/env python3
"""Quiescent fixture evidence, anchored at a caller-owned directory fd.

Linux mount IDs are read from proc fdinfo. No claim of atomic snapshots,
incarnation proof, or containment against concurrent hostile mount changes.
Caller supplies a private, trusted root and establishes quiescence.
"""
import hashlib
import os
import stat
import tempfile
import unittest
from pathlib import Path

from shared_filesystem_integrity import Evidence, fingerprint


class EvidenceError(Exception):
    pass


def mount_id(fd):
    with open(f"/proc/self/fdinfo/{fd}", encoding="ascii") as stream:
        for line in stream:
            if line.startswith("mnt_id:"):
                return int(line.split()[1])
    raise EvidenceError("mount identity unavailable")


def collect(root_fd, *, max_entries=1024, max_depth=16, max_bytes=16*1024*1024):
    """Return complete tree or unknown; never return a truncated success.

    Root fd remains caller-owned. Directory descriptors are bounded by depth.
    Only regular files, directories and leaf symlinks are supported.
    """
    if not (1 <= max_entries <= 100000 and 0 <= max_depth <= 64
            and 0 <= max_bytes <= 1024**3):
        raise ValueError("invalid evidence budget")
    remaining_entries = max_entries
    remaining_bytes = max_bytes
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK

    def charge(depth):
        nonlocal remaining_entries
        if depth > max_depth or remaining_entries <= 0:
            raise EvidenceError("entry/depth budget exhausted")
        remaining_entries -= 1

    def node(info, payload):
        return Evidence("present", (info.st_dev, info.st_ino),
                        fingerprint(info)[2:], payload)

    def walk(fd, depth):
        nonlocal remaining_bytes
        before = os.fstat(fd)
        if mount_id(fd) != root_mount:
            raise EvidenceError("mount boundary")
        children = []
        with os.scandir(fd) as entries:
            for entry in entries:
                charge(depth + 1)
                name = entry.name
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISLNK(info.st_mode):
                    result = node(info, ("symlink", os.readlink(name, dir_fd=fd)))
                elif stat.S_ISDIR(info.st_mode) or stat.S_ISREG(info.st_mode):
                    is_dir = stat.S_ISDIR(info.st_mode)
                    child = os.open(name, flags | (os.O_DIRECTORY if is_dir else 0),
                                    dir_fd=fd)
                    try:
                        opened = os.fstat(child)
                        if fingerprint(opened) != fingerprint(info):
                            raise EvidenceError("entry replaced during acquisition")
                        if mount_id(child) != root_mount:
                            raise EvidenceError("mount boundary")
                        if is_dir:
                            result = walk(child, depth + 1)
                        else:
                            if info.st_size > remaining_bytes:
                                raise EvidenceError("byte budget exhausted")
                            digest = hashlib.sha256()
                            left = info.st_size
                            while left:
                                chunk = os.read(child, min(left, 65536))
                                if not chunk:
                                    raise EvidenceError("file truncated")
                                digest.update(chunk)
                                left -= len(chunk)
                                remaining_bytes -= len(chunk)
                            if fingerprint(os.fstat(child)) != fingerprint(info):
                                raise EvidenceError("file changed")
                            result = node(info, ("file", info.st_size, digest.hexdigest()))
                    finally:
                        os.close(child)
                else:
                    raise EvidenceError("unsupported object type")
                if fingerprint(os.stat(name, dir_fd=fd, follow_symlinks=False)) != fingerprint(info):
                    raise EvidenceError("namespace changed")
                children.append((name, result))
        if fingerprint(os.fstat(fd)) != fingerprint(before):
            raise EvidenceError("directory changed")
        return node(before, ("directory", tuple(sorted(children))))

    try:
        if not stat.S_ISDIR(os.fstat(root_fd).st_mode):
            raise EvidenceError("root is not a directory")
        root_mount = mount_id(root_fd)
        charge(0)
        return walk(root_fd, 0)
    except (OSError, EvidenceError, ValueError) as exc:
        return Evidence("unknown", reason=str(exc))


class CollectorControls(unittest.TestCase):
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

    def test_recursive_identity(self):
        directory = self.root / "nested"
        directory.mkdir()
        leaf = directory / "file"
        leaf.write_bytes(b"same")
        before = collect(self.fd)
        self.assertEqual(before.state, "present")
        replacement = directory / "replacement"
        replacement.write_bytes(b"same")
        replacement.replace(leaf)
        after = collect(self.fd)
        self.assertEqual(after.state, "present")
        old = dict(dict(before.payload[1])["nested"].payload[1])["file"]
        new = dict(dict(after.payload[1])["nested"].payload[1])["file"]
        self.assertEqual(old.payload, new.payload)
        self.assertNotEqual(old.identity, new.identity)

    def test_symlink_is_leaf(self):
        (self.root / "link").symlink_to("/nonexistent-qa-target")
        result = collect(self.fd)
        self.assertEqual(result.state, "present")
        self.assertEqual(dict(result.payload[1])["link"].payload,
                         ("symlink", "/nonexistent-qa-target"))

    def test_entry_budget(self):
        (self.root / "file").touch()
        self.assertEqual(collect(self.fd, max_entries=1).state, "unknown")

    def test_depth_budget(self):
        (self.root / "dir").mkdir()
        self.assertEqual(collect(self.fd, max_depth=0).state, "unknown")

    def test_byte_budget(self):
        (self.root / "file").write_bytes(b"abc")
        self.assertEqual(collect(self.fd, max_bytes=2).state, "unknown")
        self.assertEqual(collect(self.fd, max_bytes=3).state, "present")

    def test_special_file(self):
        os.mkfifo(self.root / "fifo")
        self.assertEqual(collect(self.fd).state, "unknown")

    def test_unintended_descendant(self):
        (self.root / "dir").mkdir()
        before = collect(self.fd)
        (self.root / "dir" / "unexpected").touch()
        after = collect(self.fd)
        self.assertEqual(before.state, "present")
        self.assertEqual(after.state, "present")
        self.assertNotEqual(before, after)

    def test_caller_retains_descriptor(self):
        collect(self.fd)
        self.assertTrue(stat.S_ISDIR(os.fstat(self.fd).st_mode))


if __name__ == "__main__":
    unittest.main()
