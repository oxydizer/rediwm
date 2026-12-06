#!/usr/bin/env python3
"""Independent Desktop DnD evidence helpers; no production hooks.

Run self-tests: python3 tests/desktop_dnd_integrity.py
The gesture runner must supply an isolated runtime and disposable fixture.
"""
import hashlib
import json
import os
from pathlib import Path
import socket
import stat
import time
import unittest
import tempfile

TERMINAL = {"completed", "completed_with_errors", "failed", "cancelled"}


def manifest(path):
    """Snapshot without following symlinks, including dangling ones."""
    path = Path(path)
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if stat.S_ISLNK(info.st_mode):
        return ("symlink", os.readlink(path))
    if stat.S_ISREG(info.st_mode):
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        return ("file", info.st_size, digest)
    if stat.S_ISDIR(info.st_mode):
        return ("directory", tuple((p.name, manifest(p))
                                  for p in sorted(path.iterdir())))
    raise AssertionError(f"unsupported fixture type: {path}")


def verify_transfer(before, source, destination, *, move):
    if before is None:
        raise AssertionError("missing original fixture")
    if manifest(destination) != before:
        raise AssertionError(f"destination type/content mismatch: {destination}")
    expected = None if move else before
    if manifest(source) != expected:
        raise AssertionError(f"source preservation/removal mismatch: {source}")

    if not move:
        verify_independent(source, destination)


def verify_independent(source, destination):
    """Reject shared regular-file inodes, including inside copied trees."""
    source, destination = Path(source), Path(destination)
    left, right = source.lstat(), destination.lstat()
    if stat.S_ISREG(left.st_mode) and (left.st_dev, left.st_ino) == (right.st_dev, right.st_ino):
        raise AssertionError(f"copy shares source inode: {destination}")
    if stat.S_ISDIR(left.st_mode):
        for child in source.iterdir():
            verify_independent(child, destination / child.name)


class JobEvidence:
    """Correlate one isolated gesture with one new service job."""
    def __init__(self, baseline, kind, destination, source_count):
        self.baseline = set(baseline)
        self.kind = kind
        self.destination = str(destination)
        self.source_count = source_count
        self.related = {}
        self.matches = {}
        self.retired = set()

    def ingest(self, jobs):
        for job in jobs:
            ident = job["id"]
            if ident in self.baseline:
                continue
            if ident in self.related or (job.get("kind"), job.get("destination")) == (
                    self.kind, self.destination):
                self.related[ident] = job
            if ident not in self.matches:
                if (job.get("kind"), job.get("destination"),
                    job.get("source_count")) != (
                        self.kind, self.destination, self.source_count):
                    continue
            self.matches[ident] = job
            if job.get("removed"):
                self.retired.add(ident)

    def require_completed(self):
        if len(self.matches) != 1:
            raise AssertionError(f"expected one matching job, got {self.matches}")
        ident, job = next(iter(self.matches.items()))
        if job.get("state") != "completed" or ident not in self.retired:
            raise AssertionError(f"job not successfully retired: {job}")
        return ident

    def describe_timeout(self):
        if not self.related:
            return "No job with the expected kind and destination was observed"
        summaries = ", ".join(
            f"id={ident} source_count={job.get('source_count')} "
            f"state={job.get('state')} retired={bool(job.get('removed'))}"
            for ident, job in self.related.items()
        )
        return f"Expected {self.source_count} sources and completed retirement. Observed {summaries}"


class JobObserver:
    """Read-only NDJSON observer. Caller owns service and log lifetime."""
    def __init__(self, runtime, log):
        runtime = Path(runtime)
        if runtime.resolve() == Path(os.environ.get("XDG_RUNTIME_DIR", "/")).resolve():
            raise ValueError("pass a private runtime, not the current session")
        endpoints = list(runtime.glob("files-io-*.sock"))
        if len(endpoints) != 1 or not stat.S_ISSOCK(endpoints[0].lstat().st_mode):
            raise RuntimeError("expected exactly one private Files socket")
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.pending = bytearray()
        self.log = log
        self.sequence = None
        try:
            self.sock.settimeout(5)
            self.sock.connect(str(endpoints[0]))
            self.sock.sendall(b'{"version":1,"id":"audit","command":"Subscribe","params":{"scope":"all"}}\n')
        except BaseException:
            self.sock.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.sock.close()

    def read(self, deadline):
        while b"\n" not in self.pending:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Files observation deadline")
            self.sock.settimeout(remaining)
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("Files observer disconnected")
            self.pending.extend(chunk)
            if len(self.pending) > 4 * 1024 * 1024:
                raise ValueError("oversized Files event")
        line, _, rest = self.pending.partition(b"\n")
        self.pending = rest
        self.log.write(line.decode("utf-8") + "\n")
        self.log.flush()
        event = json.loads(line)
        if event.get("version") != 1 or "error" in event:
            raise RuntimeError(f"Files protocol failure: {event}")
        if event.get("event") in {"snapshot", "jobs"}:
            seq = event["sequence"]
            if self.sequence is not None and seq < self.sequence:
                raise RuntimeError("Files event sequence regressed")
            self.sequence = seq
        return event

    def baseline(self, timeout=5):
        deadline = time.monotonic() + timeout
        while True:
            event = self.read(deadline)
            if event.get("event") == "snapshot":
                return {job["id"] for job in event["jobs"]}

    def observe(self, evidence, timeout=10):
        deadline = time.monotonic() + timeout
        while True:
            event = self.read(deadline)
            if event.get("event") == "snapshot":
                raise RuntimeError("resync during gesture; outcome inconclusive")
            if event.get("event") == "jobs":
                evidence.ingest(event["jobs"])
                if len(evidence.matches) > 1:
                    raise AssertionError("ambiguous job correlation")
                if evidence.retired:
                    return evidence.require_completed()


class OracleTests(unittest.TestCase):
    def test_copy_move_and_wrong_link(self):
        with tempfile.TemporaryDirectory() as root:
            source, target = Path(root) / "source", Path(root) / "target"
            source.write_bytes(b"fixture")
            before = manifest(source)
            target.symlink_to(source)
            with self.assertRaises(AssertionError):
                verify_transfer(before, source, target, move=False)
            target.unlink()
            target.write_bytes(source.read_bytes())
            verify_transfer(before, source, target, move=False)
            source.unlink()
            verify_transfer(before, source, target, move=True)

    def test_hardlinked_copy_rejected(self):
        with tempfile.TemporaryDirectory() as root:
            source, target = Path(root) / "source", Path(root) / "target"
            source.write_bytes(b"fixture")
            os.link(source, target)
            with self.assertRaisesRegex(AssertionError, "shares source inode"):
                verify_transfer(manifest(source), source, target, move=False)

    def test_dangling_link_and_directory(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "link"
            path.symlink_to("missing")
            self.assertEqual(manifest(path), ("symlink", "missing"))
            self.assertEqual(manifest(root), ("directory", (
                ("link", ("symlink", "missing")),)))

    def test_job_requires_retirement(self):
        evidence = JobEvidence({1}, "move", "/fixture", 1)
        job = dict(id=2, kind="move", destination="/fixture",
                   source_count=1, state="completed", removed=False)
        evidence.ingest([job])
        with self.assertRaises(AssertionError):
            evidence.require_completed()
        evidence.ingest([dict(job, removed=True)])
        self.assertEqual(evidence.require_completed(), 2)
        evidence.ingest([dict(job, id=3, removed=True)])
        with self.assertRaises(AssertionError):
            evidence.require_completed()

    def test_failed_job_not_success(self):
        evidence = JobEvidence(set(), "copy", "/fixture", 1)
        evidence.ingest([dict(id=1, kind="copy", destination="/fixture",
                              source_count=1, state="failed", removed=True)])
        with self.assertRaises(AssertionError):
            evidence.require_completed()

    def test_retired_partial_job_is_reported_but_cannot_pass(self):
        evidence = JobEvidence(set(), "move", "/fixture", 2)
        self.assertIn("No job", evidence.describe_timeout())
        evidence.ingest([dict(id=3, kind="move", destination="/fixture",
                              source_count=1, state="completed", removed=True)])
        self.assertIn("id=3 source_count=1 state=completed retired=True",
                      evidence.describe_timeout())
        with self.assertRaises(AssertionError):
            evidence.require_completed()


if __name__ == "__main__":
    unittest.main()
