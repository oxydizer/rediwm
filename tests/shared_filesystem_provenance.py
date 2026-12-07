"""QA-only artifact consistency checks; not proof of observer coverage."""
from dataclasses import dataclass, replace
from enum import Enum
import hashlib
import os
import re
import stat
import tempfile
import unittest


class Provenance(Enum):
    VERIFIED = "verified"
    INVALID = "invalid"
    UNKNOWN = "unknown"


@dataclass(frozen=True)
class AttemptContract:
    case: str
    attempt: str
    build_digest: str
    observer_digest: str
    artifacts: tuple


@dataclass(frozen=True)
class ArtifactManifest:
    name: str
    size: int
    digest: str


@dataclass(frozen=True)
class ProvenanceAssessment:
    result: Provenance
    reason: str


def digest_valid(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def valid_name(value):
    return isinstance(value, str) and bool(value) and value not in (".", "..") and "/" not in value and "\x00" not in value


def fingerprint(st):
    return (st.st_dev, st.st_ino, st.st_mode, st.st_size,
            st.st_mtime_ns, st.st_ctime_ns)


def verify(root_fd, expected, claimed, manifest, *, max_artifacts=32,
           max_bytes=16 * 1024 * 1024):
    """Expected contract and manifest must be independently retained.
    The caller owns root_fd and must establish its trusted namespace.
    Results concern collected bytes only, not future pathname use.
    """
    def result(status, reason):
        return ProvenanceAssessment(status, reason)

    if not isinstance(expected, AttemptContract):
        raise ValueError("independent expected contract required")
    if (not expected.case or not expected.attempt
            or not digest_valid(expected.build_digest)
            or not digest_valid(expected.observer_digest)
            or not isinstance(expected.artifacts, tuple)
            or not expected.artifacts
            or not all(valid_name(n) for n in expected.artifacts)
            or len(set(expected.artifacts)) != len(expected.artifacts)):
        raise ValueError("invalid expected contract")
    if type(max_artifacts) is not int or type(max_bytes) is not int or min(max_artifacts, max_bytes) <= 0:
        raise ValueError("positive integer budgets required")
    if claimed is None or manifest is None:
        return result(Provenance.UNKNOWN, "missing evidence")
    if claimed != expected:
        return result(Provenance.INVALID, "attempt contract mismatch")
    if len(expected.artifacts) > max_artifacts:
        return result(Provenance.UNKNOWN, "artifact count budget")
    entries = {}
    for entry in manifest:
        if len(entries) >= max_artifacts:
            return result(Provenance.UNKNOWN, "manifest count budget")
        if (not isinstance(entry, ArtifactManifest) or not valid_name(entry.name)
                or type(entry.size) is not int or entry.size < 0
                or not digest_valid(entry.digest) or entry.name in entries):
            return result(Provenance.INVALID, "invalid or duplicate manifest entry")
        entries[entry.name] = entry
    if set(entries) - set(expected.artifacts):
        return result(Provenance.INVALID, "unexpected manifest entry")
    if set(entries) != set(expected.artifacts):
        return result(Provenance.UNKNOWN, "missing manifest entry")
    if sum(e.size for e in entries.values()) > max_bytes:
        return result(Provenance.UNKNOWN, "byte budget")
    if not hasattr(os, "O_NOFOLLOW") or not hasattr(os, "O_NONBLOCK"):
        return result(Provenance.UNKNOWN, "safe acquisition unavailable")
    remaining = max_bytes
    for name, entry in entries.items():
        try:
            before = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
            if not stat.S_ISREG(before.st_mode):
                return result(Provenance.INVALID, "nonregular artifact")
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                         dir_fd=root_fd)
            try:
                acquired = os.fstat(fd)
                if fingerprint(before) != fingerprint(acquired):
                    return result(Provenance.UNKNOWN, "acquisition changed")
                if acquired.st_size != entry.size:
                    return result(Provenance.INVALID, "size mismatch")
                digest = hashlib.sha256()
                left = entry.size
                while left:
                    chunk = os.read(fd, min(left, 65536))
                    if not chunk:
                        return result(Provenance.UNKNOWN, "short read")
                    digest.update(chunk)
                    left -= len(chunk)
                    remaining -= len(chunk)
                if remaining < 0:
                    return result(Provenance.UNKNOWN, "byte budget")
                after = os.fstat(fd)
                named = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
                if fingerprint(acquired) != fingerprint(after) or fingerprint(after) != fingerprint(named):
                    return result(Provenance.UNKNOWN, "artifact changed during collection")
                if digest.hexdigest() != entry.digest:
                    return result(Provenance.INVALID, "digest mismatch")
            finally:
                os.close(fd)
        except OSError:
            return result(Provenance.UNKNOWN, "artifact acquisition failed")
    return result(Provenance.VERIFIED, "manifest and collected bytes agree")


class ProvenanceControls(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.fd = os.open(self.temp.name, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.fd)
        self.path = os.path.join(self.temp.name, "trace")
        with open(self.path, "wb") as f:
            f.write(b"trace")
        self.expected = AttemptContract("case", "attempt-1", "a"*64, "b"*64, ("trace",))
        self.entry = ArtifactManifest("trace", 5, hashlib.sha256(b"trace").hexdigest())

    def check(self, claimed=None, manifest=None, **kwargs):
        return verify(self.fd, self.expected, self.expected if claimed is None else claimed,
                      (self.entry,) if manifest is None else manifest, **kwargs).result

    def test_valid(self):
        self.assertEqual(self.check(), Provenance.VERIFIED)

    def test_replay(self):
        self.assertEqual(self.check(replace(self.expected, attempt="old")), Provenance.INVALID)

    def test_wrong_build(self):
        self.assertEqual(self.check(replace(self.expected, build_digest="c"*64)), Provenance.INVALID)

    def test_wrong_observer(self):
        self.assertEqual(self.check(replace(self.expected, observer_digest="c"*64)), Provenance.INVALID)

    def test_wrong_case(self):
        self.assertEqual(self.check(replace(self.expected, case="other")), Provenance.INVALID)

    def test_changed_bytes(self):
        with open(self.path, "wb") as f:
            f.write(b"other")
        self.assertEqual(self.check(), Provenance.INVALID)

    def test_truncated(self):
        os.truncate(self.path, 2)
        self.assertEqual(self.check(), Provenance.INVALID)

    def test_missing(self):
        os.unlink(self.path)
        self.assertEqual(self.check(), Provenance.UNKNOWN)

    def test_missing_manifest(self):
        self.assertEqual(self.check(manifest=()), Provenance.UNKNOWN)

    def test_duplicate(self):
        self.assertEqual(self.check(manifest=(self.entry, self.entry)), Provenance.INVALID)

    def test_symlink(self):
        os.unlink(self.path)
        os.symlink("missing", self.path)
        self.assertEqual(self.check(), Provenance.INVALID)

    def test_fifo(self):
        os.unlink(self.path)
        os.mkfifo(self.path)
        self.assertEqual(self.check(), Provenance.INVALID)

    def test_budget(self):
        self.assertEqual(self.check(max_bytes=4), Provenance.UNKNOWN)

    def test_invalid_digest(self):
        self.assertEqual(self.check(manifest=(replace(self.entry, digest="bad"),)), Provenance.INVALID)


if __name__ == "__main__":
    unittest.main()
