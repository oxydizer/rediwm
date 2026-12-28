#!/usr/bin/env python3
"""Exercise the RPM manifest and private library filtering without rpmbuild."""
import importlib.util
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("payload", ROOT / "packaging/fedora/payload.py")
payload = importlib.util.module_from_spec(spec)
spec.loader.exec_module(payload)


class TestPayload(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.file("usr/bin/rediwm", b"session")
        self.file("usr/share/wayland-sessions/rediwm-release-safe.desktop", b"Exec=/usr/bin/rediwm\n")
        self.file("usr/share/licenses/rediwm/LICENSE-MIT", b"license")

    def file(self, name, data=b"x"):
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def test_manifest_exact_and_private_dependencies(self):
        lib = self.file("usr/lib/rediwm/libprivate.so.1")
        subprocess.run(["cc", "-x", "c", "-shared", "-Wl,-soname,libprivate.so.1", "-o", str(lib), "-"],
                       input=b"int x(void) { return 0; }", check=True)
        (lib.parent / "libprivate.so").symlink_to(lib.name)
        first = self.file("usr/share/icons/phinger-cursors-dark/cursors/default")
        second = self.root / "usr/share/icons/phinger-cursors-light/cursors/default"
        second.parent.mkdir(parents=True)
        os.link(first, second)
        files, sonames = payload.generate(self.root)
        self.assertEqual(sonames, ["libprivate.so.1"])
        self.assertIn('%dir "/usr/lib/rediwm"', files)
        self.assertIn('"/usr/lib/rediwm/libprivate.so"', files)
        self.assertIn('%license "/usr/share/licenses/rediwm/LICENSE-MIT"', files)
        self.assertEqual(len([x for x in files if 'cursors/default"' in x]), 2)
        self.assertTrue(first.samefile(second))
        self.assertNotIn('%dir "/usr/share/icons"', files)
        regex = re.compile(payload.private_regex(sonames))
        self.assertIsNotNone(regex.match("libprivate.so.1()(64bit)"))
        self.assertIsNotNone(regex.match("libprivate.so.1(FEATURE)(64bit)"))
        self.assertIsNone(regex.match("libprivate.so.10()(64bit)"))
        self.assertIsNone(regex.match("libc.so.6(GLIBC_2.40)(64bit)"))

    def test_unsafe_root_service_and_symlink(self):
        local = self.file("usr/local/bin/rediwm")
        with self.assertRaises(ValueError): payload.generate(self.root)
        local.unlink(); local.parent.rmdir(); local.parent.parent.rmdir()
        service = self.file("usr/lib/systemd/system/rediwm-dm.service")
        with self.assertRaises(ValueError): payload.generate(self.root)
        service.unlink()
        p = self.root / "usr/bin/bad"
        p.symlink_to("../../outside")
        with self.assertRaises((ValueError, FileNotFoundError)): payload.generate(self.root)

    def test_refuse_non_manifest_safe_names(self):
        self.file("usr/share/rediwm/unsafe%name")
        with self.assertRaises(ValueError): payload.generate(self.root)
        with self.assertRaises(ValueError): payload.private_regex(["bad regex*"])


if __name__ == "__main__":
    unittest.main()
