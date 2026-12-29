#!/usr/bin/env python3
"""Synthetic package preservation regression: no real package or device needed."""
import importlib.util
import io
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("fast", Path(__file__).with_name("clint-fast.py"))
fast = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fast)

def write_package(root, name, pin, edit=None):
    raw = root/(name+".tar")
    out = root/(name+".pkg.tar.zst")
    edit = edit or {}
    with tarfile.open(raw, "w") as tar:
        meta = {"pkgname": ["rediwm-git"], "pkgbase": ["rediwm-git"],
                "pkgver": [f"0.4.5.r100.{pin[:8]}-1"], "arch": ["x86_64"],
                "depends": ["wayland"], "backup": sorted(fast.BACKUPS)}
        if edit.get("metadata"):
            meta["depends"].append("unexpected")
        data = ("\n".join(f"{k} = {v}" for k, vals in meta.items() for v in vals)+"\n").encode()
        info = tarfile.TarInfo(".PKGINFO")
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
        for path in sorted(fast.REQUIRED):
            data = path.encode()
            if path in fast.BINARIES and pin != fast.BASE:
                data += b"new"
            if edit.get("shared") == path:
                data += b"changed"
            entry = tarfile.TarInfo(path)
            entry.size = len(data)
            entry.mode = 0o755 if path.startswith("usr/bin/") else 0o644
            if edit.get("mode") == path:
                entry.mode ^= 0o200
            tar.addfile(entry, io.BytesIO(data))
        directory = tarfile.TarInfo("usr/share/link-fixture")
        directory.type = tarfile.DIRTYPE
        directory.mode = 0o755
        tar.addfile(directory)
        symlink = tarfile.TarInfo("usr/share/link-fixture/soft")
        symlink.type = tarfile.SYMTYPE
        symlink.linkname = "elsewhere" if edit.get("symlink") else "../../bin/rediwm"
        symlink.mode = 0o777
        tar.addfile(symlink)
        hardlink = tarfile.TarInfo("usr/share/link-fixture/hard")
        hardlink.type = tarfile.LNKTYPE
        hardlink.linkname = "usr/bin/rediwm"
        hardlink.mode = 0o755
        tar.addfile(hardlink)
    subprocess.run(["zstd", "-q", "-f", raw, "-o", out], check=True)
    return out

class TestFast(unittest.TestCase):
    def test_exact_payload_and_metadata_preserved_or_refused(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            baseline = write_package(root, "old", fast.BASE)
            old_meta, old_rows = fast.manifest(baseline)
            fast.check_baseline(old_meta, old_rows)
            proper = write_package(root, "good", fast.TARGET)
            new_meta, new_rows = fast.manifest(proper)
            self.assertEqual(fast.BINARIES, fast.compare_packages(old_meta, old_rows, new_meta, new_rows, fast.TARGET))
            for edit in ({"shared":"usr/bin/rediwm"}, {"mode":"etc/pam.d/rediwm-dm"}, {"metadata":True}, {"symlink":True}):
                bad = write_package(root, "bad", fast.TARGET, edit)
                m, r = fast.manifest(bad)
                with self.assertRaises(SystemExit):
                    fast.compare_packages(old_meta, old_rows, m, r, fast.TARGET)
            with self.assertRaises(SystemExit):
                fast.check_baseline(new_meta, new_rows)
            recipe = fast.make_recipe("pkgname=rediwm-git\nsource=(abc)\n", fast.TARGET, baseline, fast.hash_file(baseline))
            p = root/"PKGBUILD.fast"
            p.write_text(recipe)
            subprocess.run(["bash","-n",p],check=True)

if __name__ == "__main__":
    unittest.main()
