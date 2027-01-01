#!/usr/bin/env python3
"""Uninstall tests: no writes outside temporary roots, no sudo or network."""
import importlib.util
import contextlib
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/install.sh"
# The production curl script is standalone; test its exact embedded Python.
SOURCE = SCRIPT.read_text().split("<<'REDIWM_UNINSTALL_PY'\n", 1)[1].split("\nREDIWM_UNINSTALL_PY", 1)[0]
un = types.ModuleType("rediwm_uninstall")
exec(compile(SOURCE, str(SCRIPT), "exec"), un.__dict__)
UID = os.getuid()


class Uninstall(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "root"
        self.root.mkdir()
        self.backup = Path(self.temp.name) / "backup"
        self.backup.mkdir(mode=0o700)
        self.anchor = self.put(un.ANCHOR, b"exact compositor")
        self.entries = {un.ANCHOR: un.fingerprint(self.anchor)}

    def put(self, name, value):
        path = self.root / name[1:]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(value)
        return path

    def add(self, name, value):
        path = self.put(name, value)
        self.entries[name] = un.fingerprint(path)
        return path

    def plan(self, owned=lambda _: False):
        return un.plan(self.root, self.entries, owned, UID)

    def test_path_validation(self):
        for name in ("/etc/passwd", "/usr/local/bin/other", "/usr/local/lib/rediwm/../other",
                     "/usr/local/lib/rediwm//other", "/usr/local/lib/rediwm/[anything]",
                     "/usr/local/lib/rediwm/name\nnew", "/usr/local/lib/rediwm", "relative"):
            self.assertFalse(un.allowed(name), name)
        self.assertTrue(un.allowed("/usr/local/share/icons/hicolor/128x128/apps/redi-fm-icon.png"))
        for name in un.SOUND_THEMES:
            self.assertTrue(un.allowed(f"/usr/local/share/sounds/{name}/stereo/bell.wav"))
            self.assertTrue(un.allowed(f"/usr/local/share/sounds/{name}/LICENSE"))
            self.assertFalse(un.allowed(f"/usr/local/share/sounds/{name}/stereo/../../other.wav"))
            self.assertFalse(un.allowed(f"/usr/local/share/sounds/{name}/stereo/other.oga"))
        self.assertFalse(un.allowed("/usr/local/share/sounds/freedesktop/stereo/bell.wav"))
        self.assertFalse(un.allowed("/usr/local/share/sounds/unrelated/index.theme"))
        forged = dict(self.entries, **{"/etc/passwd": ["file", "0" * 64]})
        with self.assertRaisesRegex(RuntimeError, "unsafe staged entry"):
            un.check_manifest(forged)

    def test_symlink_and_writable_ancestor(self):
        path = self.root / "usr/local/lib"
        path.symlink_to(self.root)
        self.entries["/usr/local/lib/rediwm/file"] = ["file", "0" * 64]
        with self.assertRaisesRegex(RuntimeError, "unsafe or writable"):
            self.plan()
        path.unlink()
        path.mkdir(mode=0o777)
        path.chmod(0o777)
        with self.assertRaisesRegex(RuntimeError, "unsafe or writable"):
            self.plan()

    def test_mismatching_or_package_anchor(self):
        with self.assertRaisesRegex(RuntimeError, "package-owned"):
            self.plan(lambda path: path == un.ANCHOR)
        self.anchor.write_bytes(b"newer or unrelated build")
        with self.assertRaisesRegex(RuntimeError, "does not match"):
            self.plan()

    def test_owned_modified_and_unlisted_files(self):
        kept = "/usr/local/bin/rediwm-owned"
        modified = "/usr/local/bin/rediwm-modified"
        self.add(kept, b"package file")
        self.add(modified, b"old").write_bytes(b"new")
        extra = self.put("/usr/local/bin/rediwm-unlisted", b"unlisted")
        remove, skip = self.plan(lambda name: name == kept)
        self.assertEqual(set(remove), {un.ANCHOR})
        self.assertEqual(skip, {kept: "package-owned", modified: "differs from cache"})
        un.apply(self.root, self.backup, remove, lambda name: name == kept, UID)
        self.assertFalse(self.anchor.exists())
        self.assertEqual((self.backup / un.ANCHOR[1:]).read_bytes(), b"exact compositor")
        self.assertTrue(extra.exists())
        self.assertTrue((self.root / kept[1:]).exists())
        self.assertEqual((self.root / modified[1:]).read_bytes(), b"new")

    def test_dm_config_only_with_manual_unit(self):
        config = "/etc/rediwm/dm.conf"
        self.add(config, b"original").write_bytes(b"administrator setting")
        remove, skip = self.plan()
        self.assertNotIn(config, remove)
        self.assertIn(config, skip)
        self.add(un.DM_UNIT, b"exact service")
        remove, skip = self.plan()
        self.assertIn(config, remove)
        un.apply(self.root, self.backup, remove, lambda _: False, UID)
        self.assertEqual((self.backup / config[1:]).read_bytes(), b"administrator setting")

    def test_backup_before_every_unlink_and_hardlinks(self):
        cursor = "/usr/local/share/icons/phinger-cursors-dark/cursors/arrow"
        first = self.add(cursor, b"cursor")
        alias = "/usr/local/share/icons/phinger-cursors-light/cursors/arrow"
        path = self.root / alias[1:]
        path.parent.mkdir(parents=True)
        os.link(first, path)
        self.entries[alias] = un.fingerprint(path)
        symlink = first.with_name("left_ptr")
        symlink.symlink_to("arrow")
        self.entries[cursor.rsplit("/", 1)[0] + "/left_ptr"] = un.fingerprint(symlink)
        remove, _ = self.plan()
        def unlink(leaf):
            for name, record in remove.items():
                self.assertEqual(un.fingerprint(self.backup / name[1:]), record)
            leaf.unlink()
        un.apply(self.root, self.backup, remove, lambda _: False, UID, unlink)
        self.assertFalse(first.exists())
        self.assertFalse(path.exists())
        self.assertFalse(symlink.is_symlink())

    def test_backup_failure_no_removal(self):
        other = self.add("/usr/local/bin/rediwm-other", b"other")
        remove, _ = self.plan()
        with mock.patch.object(un, "copy_leaf", side_effect=OSError("disk full")):
            with self.assertRaisesRegex(OSError, "disk full"):
                un.apply(self.root, self.backup, remove, lambda _: False, UID)
        self.assertTrue(self.anchor.exists())
        self.assertTrue(other.exists())

    def test_failure_rollback_and_backup_retained(self):
        other = self.add("/usr/local/bin/rediwm-other", b"other")
        remove, _ = self.plan()
        def unlink(leaf):
            if leaf == self.anchor:
                raise OSError("simulated unlink failure")
            leaf.unlink()
        with self.assertRaisesRegex(OSError, "simulated unlink"):
            un.apply(self.root, self.backup, remove, lambda _: False, UID, unlink)
        self.assertEqual(self.anchor.read_bytes(), b"exact compositor")
        self.assertEqual(other.read_bytes(), b"other")
        self.assertTrue((self.backup / "inventory.json").is_file())

    def test_database_change_stops_and_restores_partial_removal(self):
        first = self.add("/usr/local/bin/rediwm-first", b"first")
        second = self.add("/usr/local/bin/rediwm-second", b"second")
        remove, _ = self.plan()
        calls = []
        def owned(_):
            if calls:
                raise RuntimeError("pacman database changed")
            return False
        def unlink(leaf):
            calls.append(leaf)
            leaf.unlink()
        with self.assertRaisesRegex(RuntimeError, "database changed"):
            un.apply(self.root, self.backup, remove, owned, UID, unlink)
        self.assertEqual(calls, [first])
        self.assertEqual(first.read_bytes(), b"first")
        self.assertEqual(second.read_bytes(), b"second")
        self.assertEqual(self.anchor.read_bytes(), b"exact compositor")
        self.assertTrue((self.backup / "usr/local/bin/rediwm-first").is_file())

    def test_dm_recheck_after_backup(self):
        remove, _ = self.plan()
        def blocked():
            raise RuntimeError("DM became active")
        with self.assertRaisesRegex(RuntimeError, "DM became active"):
            un.apply(self.root, self.backup, remove, lambda _: False, UID, ready=blocked)
        self.assertTrue(self.anchor.exists())

    def test_active_dm_refusal(self):
        with mock.patch.object(Path, "is_symlink", return_value=False), \
             mock.patch.object(Path, "is_dir", return_value=True), \
             mock.patch.object(un, "command", side_effect=[
                 subprocess.CompletedProcess([], 0, stdout="active\n", stderr=""),
                 subprocess.CompletedProcess([], 0, stdout="enabled\n", stderr="")]):
            with self.assertRaisesRegex(RuntimeError, "stop/disable"):
                un.inactive()

    def test_active_desktop_dry_run_reports_without_applying(self):
        # Execute the production Python entry point with the real plan and
        # report functions, backed by temporary files and mocked discovery.
        plan = un.plan
        stdout, stderr = io.StringIO(), io.StringIO()
        with mock.patch.object(un.os, "geteuid", return_value=1000), \
             mock.patch.object(un, "plan", side_effect=lambda root, entries, owned: plan(self.root, entries, owned, UID)), \
             mock.patch.object(un, "owners", return_value=lambda _: False), \
             mock.patch.object(un, "read_cache", return_value=self.entries), \
             mock.patch.object(un, "inactive", side_effect=RuntimeError("rediwm-dm is active")), \
             mock.patch.object(un.subprocess, "run", side_effect=AssertionError("must not invoke sudo")), \
             mock.patch.object(un, "apply", side_effect=AssertionError("must not apply")), \
             mock.patch.object(un.sys, "argv", ["-c", "code", "dry-run"]), \
             contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            un.main()
            un.sys.argv[-1] = "yes"
            with self.assertRaisesRegex(RuntimeError, "active"):
                un.main()
        self.assertIn("Remove: " + un.ANCHOR, stdout.getvalue())
        self.assertIn("Dry run: nothing removed or backed up.", stdout.getvalue())
        self.assertIn("Apply would refuse: rediwm-dm is active", stderr.getvalue())
        self.assertTrue(self.anchor.exists())
        self.assertFalse(list(self.backup.iterdir()))

    def test_cursor_copy_uses_installer_owner_and_keeps_links(self):
        # Execute the actual copy line from the installer, using disposable
        # themes. A privileged runner may reproduce the original foreign UID.
        root_script = ROOT / "scripts/install-session-root.sh"
        lines = [line for line in root_script.read_text().splitlines()
                 if line.startswith("cp -a ") and line.endswith('"$cursor_stage/"')]
        self.assertEqual(len(lines), 1)
        source = Path(self.temp.name) / "cursor-source"
        dest = Path(self.temp.name) / "cursor-stage"
        dest.mkdir()
        themes = [source / name for name in ("dark", "light")]
        for theme in themes:
            (theme / "cursors").mkdir(parents=True)
        arrow = themes[0] / "cursors/arrow"
        alias = themes[1] / "cursors/arrow"
        arrow.write_bytes(b"cursor")
        os.link(arrow, alias)
        pointer = themes[0] / "cursors/left_ptr"
        pointer.symlink_to("arrow")
        if UID == 0:
            for path in (themes[0], themes[1], themes[0] / "cursors",
                         themes[1] / "cursors", arrow, pointer):
                os.chown(path, 65534, 65534, follow_symlinks=False)
        env = dict(os.environ, cursor_stage=str(dest))
        subprocess.run(["/bin/sh", "-c", lines[0], "copy", *map(str, themes)],
                       env=env, check=True)
        first = dest / "dark/cursors/arrow"
        second = dest / "light/cursors/arrow"
        self.assertEqual(first.stat().st_ino, second.stat().st_ino)
        self.assertEqual(first.read_bytes(), b"cursor")
        self.assertEqual(os.readlink(dest / "dark/cursors/left_ptr"), "arrow")
        for path in (dest / "dark", dest / "light", first, second,
                     dest / "dark/cursors/left_ptr"):
            self.assertEqual(path.lstat().st_uid, os.geteuid())
        # Also exercise the ownership contract in unprivileged CI, where
        # source and destination UIDs necessarily match.
        self.assertIn("--no-preserve=ownership", lines[0].split())

    def test_real_cached_installer_staging(self):
        if UID == 0:
            self.skipTest("staging must never execute as root")
        # Real root-install script stages the complete layout as an ordinary
        # user. REDIWM_LEGACY_INSTALLER can point to the exact older tag script
        # for a separate receipt without adding a second installer to source.
        source = Path(os.environ.get("REDIWM_LEGACY_INSTALLER",
                                     ROOT / "scripts/install-session-root.sh")).read_text()
        repo = Path(self.temp.name) / "cache"
        release = repo / "zig-out/release-safe"
        script = repo / "scripts/install-session-root.sh"
        script.parent.mkdir(parents=True)
        script.write_text(source)
        for owner, name in re.findall(r'"\$(repo_dir|release_dir)/([A-Za-z0-9./_-]+)"', source):
            path = (repo if owner == "repo_dir" else release) / name
            if name in ("lib/rediwm", "share/rediwm/wallpapers", "share/rediwm/shell-integration"):
                path.mkdir(parents=True, exist_ok=True)
                (path / "fixture").write_bytes(b"fixture")
            elif name == "share/icons":
                path.mkdir(parents=True, exist_ok=True)
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"fixture")
        (release / "install-prefix").write_text(un.PREFIX + "\n")
        (release / "programs").write_text("rediwm\nrediwm-terminal\n")
        for name in ("rediwm", "rediwm-terminal"):
            path = release / "bin" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"exe fixture")
            path.chmod(0o755)
        for name in un.CURSORS:
            path = release / "share/icons" / name / "cursors"
            path.mkdir(parents=True, exist_ok=True)
            (path / "arrow").write_bytes(b"cursor")
            (path / "left_ptr").symlink_to("arrow")
        for name in ("share/rediwm/themes/fixture", "share/plymouth/themes/rediwm-fixture"):
            path = release / name
            path.mkdir(parents=True, exist_ok=True)
            (path / "data").write_bytes(b"theme")
        # The exact current installer stages only the four known sound packs.
        # Older trusted installers do not include this new data.
        bundled_sounds = "Bundled sound themes." in source
        if bundled_sounds:
            for name in un.SOUND_THEMES:
                pack = release / "share/sounds" / name
                shutil.copytree(ROOT / "assets/sounds" / name, pack)
        entries = un.stage_cache(repo, release)
        if bundled_sounds:
            for name in un.SOUND_THEMES:
                for path in (ROOT / "assets/sounds" / name).rglob("*"):
                    if path.is_file():
                        relative = path.relative_to(ROOT / "assets/sounds")
                        self.assertEqual(entries[f"/usr/local/share/sounds/{relative}"], un.fingerprint(path))
        self.assertIn(un.ANCHOR, entries)
        self.assertIn(un.DM_UNIT, entries)
        self.assertIn("/etc/rediwm/dm.conf", entries)
        self.assertIn("/usr/share/wayland-sessions/rediwm-release-safe.desktop", entries)

    def test_modified_cached_installer_never_executes(self):
        repo = Path(self.temp.name) / "cache"
        script = repo / "scripts/install-session-root.sh"
        script.parent.mkdir(parents=True)
        script.write_text("#!/bin/sh\nexit 99\n")
        with mock.patch.object(un.subprocess, "run", side_effect=AssertionError("must not execute")):
            with self.assertRaisesRegex(RuntimeError, "unknown or modified"):
                un.stage_cache(repo, repo / "zig-out/release-safe")

    def test_arch_ownership_complete_snapshot_and_refresh(self):
        fake_os_release = 'ID=cachyos\nID_LIKE=arch\n'
        outputs = [
            subprocess.CompletedProcess([], 0, stdout="/var/lib/pacman/\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout="/usr/bin/rediwm\n/usr/lib/systemd/system/rediwm-dm.service\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout="/usr/local/bin/rediwm\n", stderr=""),
        ]
        with mock.patch.object(Path, "read_text", return_value=fake_os_release), \
             mock.patch.object(un, "arch_db_stamp", return_value=(1,)), \
             mock.patch.object(un, "command", side_effect=outputs):
            owned = un.owners()
            self.assertTrue(owned("/usr/bin/rediwm"))
            self.assertTrue(owned(un.DM_UNIT))
            self.assertFalse(owned(un.ANCHOR))
            owned.refresh()
            self.assertTrue(owned(un.ANCHOR))
            self.assertFalse(owned(un.DM_UNIT))
            with mock.patch.object(un, "arch_db_stamp", return_value=(2,)):
                with self.assertRaisesRegex(RuntimeError, "database changed"):
                    owned(un.ANCHOR)

    def test_arch_lock_refusal(self):
        db = Path(self.temp.name) / "pacman"
        local = db / "local"
        local.mkdir(parents=True)
        with mock.patch.object(un, "trusted_path", return_value=local / "placeholder"):
            self.assertTrue(un.arch_db_stamp())
            (db / "db.lck").write_text("transaction")
            with self.assertRaisesRegex(RuntimeError, "package transaction"):
                un.arch_db_stamp()

    def test_cached_symlink_directory_and_escape(self):
        tree = Path(self.temp.name) / "cache-tree"
        tree.mkdir()
        outside = Path(self.temp.name) / "private"
        outside.mkdir()
        link = tree / "bad"
        link.symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(RuntimeError, "unsafe cached directory link"):
            un.validate_cache_tree(tree)
        link.unlink()
        private_file = outside / "file"
        private_file.write_text("untouched")
        link.symlink_to(private_file)
        with self.assertRaisesRegex(RuntimeError, "unsafe cached file link"):
            un.validate_cache_tree(tree)
        link.unlink()
        inner = tree / "inside"
        inner.write_text("ok")
        link.symlink_to("inside")
        un.validate_cache_tree(tree)

    def test_ai_slop_is_standalone_and_side_effect_free(self):
        # Only cat is available. Even id, sudo, network and dependency tools
        # are absent; the Easter egg must exit before ordinary dispatch.
        bin_dir = Path(self.temp.name) / "meme-bin"
        bin_dir.mkdir()
        (bin_dir / "cat").symlink_to("/bin/cat")
        env = dict(os.environ, PATH=str(bin_dir), COLUMNS="80", LC_ALL="C")
        result = subprocess.run(["/bin/sh", str(SCRIPT), "--ai-slop"],
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("> AI SLOP <", result.stdout)
        self.assertEqual(result.stderr, "")
        def invoke(flag, width, locale):
            return subprocess.run(["/bin/sh", str(SCRIPT), flag],
                                  env=dict(env, COLUMNS=str(width), LC_ALL=locale),
                                  capture_output=True, encoding="utf-8")
        wide = invoke("--ai-slop", 104, "C.UTF-8")
        self.assertEqual(wide.returncode, 0, wide.stderr)
        self.assertIn("|  AI SLOP  |", wide.stdout)
        self.assertIn(chr(0x2800), wide.stdout)
        self.assertLessEqual(max(map(len, wide.stdout.splitlines())), 104)
        for flag, width, locale in (("--ai-slop", 80, "C.UTF-8"),
                                    ("--ai-slop", 200, "C"),
                                    ("--ai-slop=ascii", 200, "C.UTF-8")):
            compact = invoke(flag, width, locale)
            self.assertEqual(compact.returncode, 0, compact.stderr)
            self.assertIn("> AI SLOP <", compact.stdout)
            self.assertTrue(compact.stdout.isascii())
        forced = invoke("--ai-slop=wide", 20, "C")
        self.assertEqual(forced.stdout, wide.stdout)
        for flags in (["--uninstall", "--ai-slop"], ["--ai-slop", "--build"],
                      ["--ai-slop=wide", "--uninstall"]):
            mixed = subprocess.run(["/bin/sh", str(SCRIPT), *flags],
                                   env=env, capture_output=True, text=True)
            self.assertNotEqual(mixed.returncode, 0)
            self.assertIn("standalone command", mixed.stderr)
            self.assertNotIn("AI SLOP", mixed.stdout)

    def test_python_missing_refuses_before_install(self):
        bin_dir = Path(self.temp.name) / "missing-python"
        bin_dir.mkdir()
        identity = bin_dir / "id"
        identity.write_text("#!/bin/sh\necho 1000\n")
        identity.chmod(0o755)
        result = subprocess.run(["/bin/sh", str(SCRIPT), "--uninstall", "--dry-run"],
                                env=dict(os.environ, PATH=str(bin_dir)), capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("python3 is required", result.stderr)

    def test_shell_entrypoint_early_dispatch_no_install(self):
        bin_dir = Path(self.temp.name) / "bin"
        bin_dir.mkdir()
        # Intercept the exact standalone script at its Python dispatch point.
        # Any install-side command would fail with an unmistakable marker.
        stub = bin_dir / "python3"
        stub.write_text("#!/bin/sh\nprintf 'UNINSTALL %s\\n' \"$5\"\n")
        stub.chmod(0o755)
        for name in ("sudo", "curl", "git", "apt-get", "pacman", "dnf", "zig"):
            path = bin_dir / name
            path.write_text("#!/bin/sh\necho UNEXPECTED-INSTALL-COMMAND >&2\nexit 99\n")
            path.chmod(0o755)
        env = dict(os.environ, PATH=str(bin_dir) + ":/usr/bin:/bin")
        for flag, expected in (("--dry-run", "dry-run"), ("--yes", "yes")):
            result = subprocess.run(["sh", str(SCRIPT), "--uninstall", flag],
                                    env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, f"UNINSTALL {expected}\n")
            self.assertNotIn("UNEXPECTED-INSTALL", result.stderr)
        for flags in (["--dry-run"], ["--uninstall", "--build"], ["--uninstall", "--yes", "--dry-run"]):
            result = subprocess.run(["sh", str(SCRIPT), *flags],
                                    env=env, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("UNEXPECTED-INSTALL", result.stderr)


if __name__ == "__main__":
    unittest.main()
