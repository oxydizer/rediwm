#!/usr/bin/env python3
"""Integrate bounded recursive evidence with the independent verdict.

Each top-level directory is a separate observation domain. An unreadable
domain cannot erase evidence from its siblings. Quiescence is required.
"""
import os
import stat
import tempfile
import unittest
from pathlib import Path

from shared_filesystem_evidence import collect, mount_id, EvidenceError
from shared_filesystem_integrity import Evidence, fingerprint, Outcome
from shared_filesystem_verdict import qualify, Report, Verdict


def observe_domains(root_fd, names, *, max_domains=32, **budgets):
    """Observe a fixed set of directory domains and exact root membership.

    Budgets apply per domain; max_domains bounds aggregate work.
    Missing names are absent only after complete stable root enumeration.
    Unexpected names are recorded without opening them.
    """
    names = tuple(names)
    if not 1 <= max_domains <= 32 or len(names) > max_domains:
        raise ValueError("domain budget exceeded")
    if len(set(names)) != len(names) or any(
            not isinstance(n, str) or n in ("", ".", "..") or "/" in n
            or "\x00" in n for n in names):
        raise ValueError("invalid domain names")
    unknown = Evidence("unknown", reason="root evidence unavailable")
    result = {("domain", n): unknown for n in names}
    result[("namespace",)] = unknown
    try:
        before = os.fstat(root_fd)
        root_mount = mount_id(root_fd)
        seen = set()
        with os.scandir(root_fd) as entries:
            for entry in entries:
                seen.add(entry.name)
                if len(seen) > max_domains:
                    # A bounded incomplete enumeration cannot prove absence.
                    return result
        for name in names:
            key = ("domain", name)
            if name not in seen:
                result[key] = Evidence("absent")
                continue
            try:
                info = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
                if not stat.S_ISDIR(info.st_mode):
                    # Detect a stable-name replacement between acquisition
                    # and completion; this is not an atomic identity fence.
                    if fingerprint(os.stat(name, dir_fd=root_fd,
                                           follow_symlinks=False)) != fingerprint(info):
                        raise EvidenceError("non-directory domain changed")
                    result[key] = Evidence("present", (info.st_dev, info.st_ino),
                                           fingerprint(info)[2:], ("not-directory",))
                    continue
                fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY |
                             os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=root_fd)
                try:
                    if fingerprint(os.fstat(fd)) != fingerprint(info):
                        raise EvidenceError("domain replaced")
                    if mount_id(fd) != root_mount:
                        raise EvidenceError("domain mount boundary")
                    evidence = collect(fd, **budgets)
                    if fingerprint(os.stat(name, dir_fd=root_fd,
                                           follow_symlinks=False)) != fingerprint(info):
                        raise EvidenceError("domain changed")
                    result[key] = evidence
                finally:
                    os.close(fd)
            except (OSError, EvidenceError, ValueError) as exc:
                result[key] = Evidence("unknown", reason=str(exc))
        if fingerprint(os.fstat(root_fd)) != fingerprint(before):
            raise EvidenceError("root changed")
        result[("namespace",)] = Evidence("present", payload=("names", tuple(sorted(seen))))
        return result
    except (OSError, EvidenceError, ValueError):
        return {key: unknown for key in result}


class IntegrationControls(unittest.TestCase):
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
        for name in ("source", "guard"):
            (self.root / name / "nested").mkdir(parents=True)
            (self.root / name / "nested" / "leaf").write_bytes(b"original")
        self.before = self.snapshot()
        self.assertTrue(all(e.state == "present" for e in self.before.values()))
        self.success = dict(self.before)
        self.success[("domain", "source")] = Evidence("absent")
        self.success[("namespace",)] = Evidence("present", payload=("names", ("guard",)))

    def snapshot(self, **kwargs):
        return observe_domains(self.fd, ("source", "guard"), **kwargs)

    def evaluate(self, actual=None, report=Report.REJECTED):
        return qualify(self.snapshot() if actual is None else actual,
                       self.success, self.before, quiescent=True,
                       reported=report, terminal=True, retired=True,
                       accepted={Outcome.SAFE_REJECTION: {Report.REJECTED},
                                 Outcome.AUTHORIZED_SUCCESS: {Report.SUCCESS}})

    def test_complete_rejection(self):
        self.assertEqual(self.evaluate().verdict, Verdict.PASS)

    def test_deep_modification(self):
        (self.root / "guard/nested/leaf").write_bytes(b"changed")
        self.assertEqual(self.evaluate().filesystem, Outcome.UNAUTHORIZED_MUTATION)

    def test_unexpected_nested_entry(self):
        (self.root / "guard/nested/extra").touch()
        self.assertEqual(self.evaluate().verdict, Verdict.FAIL)

    def test_unexpected_root_entry(self):
        (self.root / "extra").touch()
        self.assertEqual(self.evaluate().verdict, Verdict.FAIL)

    def test_budget_failure_cannot_pass(self):
        self.assertEqual(self.evaluate(self.snapshot(max_bytes=0)).verdict,
                         Verdict.INCONCLUSIVE)

    def test_known_sibling_violation_survives_unknown_domain(self):
        (self.root / "source/nested/leaf").write_bytes(b"x" * 100)
        (self.root / "guard/nested/leaf").write_bytes(b"changed")
        actual = self.snapshot(max_bytes=16)
        self.assertEqual(actual[("domain", "source")].state, "unknown")
        self.assertEqual(actual[("domain", "guard")].state, "present")
        self.assertEqual(self.evaluate(actual).verdict, Verdict.FAIL)

    def test_confirmed_absence(self):
        import shutil
        shutil.rmtree(self.root / "source")
        self.assertEqual(self.snapshot()[("domain", "source")].state, "absent")
        self.assertEqual(self.evaluate(report=Report.SUCCESS).verdict, Verdict.PASS)

    def test_incomplete_namespace_cannot_prove_absence(self):
        actual = self.snapshot(max_domains=2)
        self.assertEqual(actual[("namespace",)].state, "present")
        (self.root / "extra").touch()
        actual = self.snapshot(max_domains=2)
        self.assertEqual(actual[("namespace",)].state, "unknown")
        self.assertEqual(self.evaluate(actual).verdict, Verdict.INCONCLUSIVE)

    def test_domain_symlink_is_not_followed(self):
        (self.root / "source").rename(self.root / "retired")
        (self.root / "source").symlink_to(self.root / "guard")
        self.assertEqual(self.snapshot()[("domain", "source")].payload,
                         ("not-directory",))
        self.assertEqual(self.evaluate().verdict, Verdict.FAIL)

    def test_non_directory_recheck_detects_identity_change(self):
        from unittest.mock import patch
        (self.root / "link").symlink_to("guard")
        actual_stat = os.stat
        observations = 0

        def substituted(name, *args, **kwargs):
            nonlocal observations
            if (name == "link" and kwargs.get("dir_fd") == self.fd
                    and kwargs.get("follow_symlinks") is False):
                observations += 1
                if observations == 2:
                    # Synthetic replacement between two independent stats:
                    # no timing assumption or real host mutation.
                    return actual_stat("guard", dir_fd=self.fd,
                                       follow_symlinks=False)
            return actual_stat(name, *args, **kwargs)

        with patch.object(os, "stat", side_effect=substituted):
            result = observe_domains(self.fd, ("source", "guard", "link"))
        self.assertEqual(observations, 2)
        self.assertEqual(result[("domain", "link")].state, "unknown")

    def test_invalid_domain(self):
        with self.assertRaises(ValueError):
            observe_domains(self.fd, ("../outside",))


if __name__ == "__main__":
    unittest.main()
