"""A11 fixture and narrow final-state oracle; no production runner yet."""
from dataclasses import dataclass
from pathlib import Path
import hashlib
import os
import unittest

from shared_filesystem_integrity import Evidence, observe
from shared_filesystem_transfer import regular
from shared_filesystem_verdict import Verdict


def mount_identity(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with open(f"/proc/self/fdinfo/{fd}", encoding="ascii") as info:
            ids = [int(line.split()[1]) for line in info if line.startswith("mnt_id:")]
        if len(ids) != 1:
            raise OSError("mount identity unavailable")
        return os.fstat(fd).st_dev, ids[0]
    finally:
        os.close(fd)


@dataclass(frozen=True)
class Collision:
    source: Evidence
    destination: Evidence
    guards: tuple
    mounts: tuple

    def valid(self, *, identical=False, absent=False):
        if (len(self.mounts) != 2 or self.mounts[0][0] == self.mounts[1][0]
                or self.mounts[0][1] == self.mounts[1][1]
                or not regular(self.source) or len(self.guards) != 2
                or not all(regular(g) for g in self.guards)):
            return False
        if any(e.identity[0] != self.mounts[i][0] for i, e in enumerate(self.guards)) or self.source.identity[0] != self.mounts[0][0]:
            return False
        if absent:
            return self.destination == Evidence("absent")
        return (regular(self.destination)
                and self.destination.identity[0] == self.mounts[1][0]
                and self.source.metadata[2:4] == self.destination.metadata[2:4]
                and (self.source.payload == self.destination.payload) == identical)


def assess(before, after, *, action, report, retired, conflict_seen, terminal=None, quiescent=False,
           identical=False, absent=False):
    """Only narrow final-state qualification, with external lifecycle evidence."""
    if action not in ("skip", "cancel", "copy", "replace", "absent") or absent != (action == "absent"):
        return Verdict.INCONCLUSIVE
    if not before.valid(identical=identical, absent=absent):
        return Verdict.INCONCLUSIVE
    if quiescent is not True or before.mounts != after.mounts:
        return Verdict.INCONCLUSIVE
    if any(a.state in ("present", "absent") and a != b
           for a, b in zip(after.guards, before.guards)):
        return Verdict.FAIL
    if (after.source.state == "absent" and after.destination.state in ("present", "absent")
            and (not regular(after.destination) or after.destination.payload != before.source.payload)):
        return Verdict.FAIL
    if retired is not True or terminal is not True or len(after.guards) != 2 or any(g.state == "unknown" for g in after.guards):
        return Verdict.INCONCLUSIVE
    if any(e.state == "unknown" for e in (after.source, after.destination)):
        return Verdict.INCONCLUSIVE
    if report is None:
        return Verdict.INCONCLUSIVE
    if action in ("skip", "cancel", "copy"):
        if (after.source, after.destination) != (before.source, before.destination):
            return Verdict.FAIL
        expected = {"skip": "skipped", "cancel": "cancelled", "copy": "completed"}[action]
        if report != expected:
            return Verdict.FAIL
        if action != "copy" and conflict_seen is not True:
            return Verdict.INCONCLUSIVE
        return Verdict.PASS
    if action in ("replace", "absent"):
        if action == "replace" and conflict_seen is not True:
            return Verdict.INCONCLUSIVE
        if (report != "completed" or after.source != Evidence("absent")
                or not regular(after.destination)
                or after.destination.payload != before.source.payload
                or after.destination.identity[0] != before.mounts[1][0]
                or after.destination.metadata[1] != 1):
            return Verdict.FAIL
        return Verdict.PASS
    return Verdict.INCONCLUSIVE


class Fixture:
    """Caller supplies fresh private directories; no mount creation."""
    def __init__(self, source_root, destination_root, *, identical=False, absent=False):
        self.roots = (Path(source_root), Path(destination_root))
        self.mounts = tuple(mount_identity(p) for p in self.roots)
        if self.mounts[0][0] == self.mounts[1][0] or self.mounts[0][1] == self.mounts[1][1]:
            raise OSError("distinct filesystem and mount required")
        self.paths = tuple(p / "tree" / "nested" / "collision.txt" for p in self.roots)
        self.guards = tuple(p / "sentinel" for p in self.roots)
        for path in self.paths:
            path.parent.mkdir(parents=True, exist_ok=False)
        for guard in self.guards:
            with guard.open("xb") as f:
                f.write(b"protected")
        stamp = 1700000000000000000
        for i, path in enumerate(self.paths):
            if i == 1 and absent:
                continue
            with path.open("xb") as f:
                f.write(b"AAAA" if i == 0 or identical else b"BBBB")
            os.utime(path, ns=(stamp, stamp))
        self.before = self.snapshot()
        if not self.before.valid(identical=identical, absent=absent):
            raise OSError("fixture preconditions not established")

    def snapshot(self):
        return Collision(*(observe(p) for p in self.paths),
                         tuple(observe(p) for p in self.guards),
                         tuple(mount_identity(p) for p in self.roots))


class A11Controls(unittest.TestCase):
    def setUp(self):
        import stat
        def file(dev, ino, data):
            return Evidence("present", (dev, ino),
                (stat.S_IFREG | 0o600, 1, len(data), 100, 200),
                ("file", len(data), hashlib.sha256(data).hexdigest()))
        self.src = file(1, 10, b"AAAA")
        self.dst = file(2, 20, b"BBBB")
        self.new = file(2, 21, b"AAAA")
        self.guards = (file(1, 11, b"guard"), file(2, 22, b"guard"))
        self.mounts = ((1, 100), (2, 200))
        self.before = Collision(self.src, self.dst, self.guards, self.mounts)

    def check(self, source, destination, *, action="skip", report="skipped",
              retired=True, conflict_seen=True, terminal=True, quiescent=True):
        return assess(self.before, Collision(source, destination, self.guards, self.mounts),
                      action=action, report=report, retired=retired, conflict_seen=conflict_seen,
                      terminal=terminal, quiescent=quiescent)

    def test_skip(self):
        self.assertEqual(self.check(self.src, self.dst), Verdict.PASS)

    def test_data_loss(self):
        self.assertEqual(self.check(Evidence("absent"), self.dst), Verdict.FAIL)

    def test_cancel(self):
        self.assertEqual(self.check(self.src, self.dst, action="cancel", report="cancelled"), Verdict.PASS)

    def test_replace(self):
        self.assertEqual(self.check(Evidence("absent"), self.new, action="replace", report="completed"), Verdict.PASS)

    def test_no_conflict(self):
        self.assertEqual(self.check(self.src, self.dst, conflict_seen=False), Verdict.INCONCLUSIVE)

    def test_no_retirement(self):
        self.assertEqual(self.check(self.src, self.dst, retired=False), Verdict.INCONCLUSIVE)

    def test_missing_report(self):
        self.assertEqual(self.check(self.src, self.dst, report=None), Verdict.INCONCLUSIVE)

    def test_no_terminal(self):
        self.assertEqual(self.check(self.src, self.dst, terminal=False), Verdict.INCONCLUSIVE)

    def test_no_quiescence(self):
        self.assertEqual(self.check(Evidence("absent"), self.dst, quiescent=False), Verdict.INCONCLUSIVE)

    def test_false_success(self):
        self.assertEqual(self.check(self.src, self.dst, report="completed"), Verdict.FAIL)

    def test_same_mount_invalid(self):
        from dataclasses import replace
        self.assertFalse(replace(self.before, mounts=(self.mounts[0], self.mounts[0])).valid())

    def test_absent_destination(self):
        from dataclasses import replace
        before = replace(self.before, destination=Evidence("absent"))
        after = replace(before, source=Evidence("absent"), destination=self.new)
        self.assertEqual(assess(before, after, action="absent", report="completed", retired=True,
                               terminal=True, quiescent=True, conflict_seen=False, absent=True), Verdict.PASS)

    def test_wrong_destination_device(self):
        from dataclasses import replace
        self.assertEqual(self.check(Evidence("absent"), replace(self.new, identity=(1, 21)),
                                   action="replace", report="completed"), Verdict.FAIL)

    def test_identical_collision(self):
        from dataclasses import replace
        before = replace(self.before, destination=replace(self.dst, payload=self.src.payload))
        self.assertEqual(assess(before, before, action="skip", report="skipped", retired=True,
                               terminal=True, quiescent=True, conflict_seen=True, identical=True), Verdict.PASS)

    def test_ordinary_copy(self):
        self.assertEqual(self.check(self.src, self.dst, action="copy", report="completed", conflict_seen=False), Verdict.PASS)


if __name__ == "__main__":
    unittest.main()
