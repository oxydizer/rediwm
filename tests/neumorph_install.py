#!/usr/bin/env python3
"""Check installed Neumorph hybrid themes without user theme directories."""
from pathlib import Path
import hashlib
import sys
import os
import subprocess
import tempfile
import tarfile
import zipfile

EXPECTED_SHA256 = "87f23d87b14aba7de65f936ea7a21bf51061e69161031dc1d13cecef60be405a"
THEMES = (
    "phinger-cursors-neumorph-light",
    "phinger-cursors-neumorph-dark",
    "phinger-cursors-neumorph-light-left",
    "phinger-neumorph-dark-left-inverted-hybrid",
)


def check_archive(path):
    assert hashlib.sha256(path.read_bytes()).hexdigest() == EXPECTED_SHA256, path
    with tarfile.open(path, "r:xz") as archive:
        for member in archive:
            parts = Path(member.name).parts
            if not parts:  # Tar root entry: "."
                assert member.isdir(), member.name
                continue
            assert not Path(member.name).is_absolute() and ".." not in parts, member.name
            assert not member.islnk(), member.name
            if member.issym():
                target = Path(member.linkname)
                assert not target.is_absolute() and ".." not in target.parts, member.name


def check_install(root):
    for theme in THEMES:
        directory = root / theme
        assert (directory / "manifest.hl").is_file(), theme
        assert (directory / "index.theme").is_file(), theme
        assert (directory / "LICENSE").is_file(), theme
        cursors = directory / "cursors"
        native = directory / "hyprcursors"
        shapes = sorted(p for p in cursors.iterdir() if not p.is_symlink())
        aliases = sorted(p for p in cursors.iterdir() if p.is_symlink())
        archives = sorted(native.glob("*.hlc"))
        assert len(shapes) == 44 and len(aliases) == 63, theme
        assert len(archives) == 44, theme
        for alias in aliases:
            assert alias.exists() and not alias.readlink().is_absolute(), alias
        for xcursor in shapes:
            assert xcursor.read_bytes()[:4] == b"Xcur", xcursor
            assert (native / (xcursor.name + ".hlc")).is_file(), xcursor
        for item in archives:
            with zipfile.ZipFile(item) as package:
                assert "meta.hl" in package.namelist(), item
                assert any(name.endswith(".png") for name in package.namelist()), item
    print("PASS: four installed Neumorph hybrid themes, aliases, native archives and licenses")


def check_shared_storage(root):
    from cursor_deduplicate import inventory, unique_bytes
    from cursor_storage_audit import audit_xcursor
    assets = inventory(root)
    logical = sum(key[1] for key in assets.values())
    physical = unique_bytes(root, assets)
    assert len(assets) == 528, len(assets)
    # Derive the expected storage from current artwork, not renderer-specific sizes.
    expected = sum(key[1] for key in set(assets.values()))
    assert physical == expected, (physical, expected)
    assert physical < logical, (physical, logical)
    groups = {}
    for relative, key in assets.items():
        path = root / relative
        canonical = groups.setdefault(key, path)
        assert path.samefile(canonical), (path, canonical)
    for relative, key in assets.items():
        if key[0] == "cursors":
            assert audit_xcursor((root / relative).read_bytes())[0] == 0, relative
    print(f"PASS: optimized cursor storage: {logical} logical, {physical} unique bytes")


def check_session_install(root):
    repo = Path(__file__).resolve().parents[1]
    prefix = root.resolve().parent.parent
    runtime_prefix = (prefix / "install-prefix").read_text().strip()
    assert runtime_prefix.startswith("/"), runtime_prefix
    with tempfile.TemporaryDirectory(prefix="rediwm-neumorph-stage-") as stage:
        env = dict(os.environ, DESTDIR=stage)
        subprocess.run(
            ["sh", str(repo / "scripts/install-session-root.sh"),
             str(repo), str(prefix), "no"],
            env=env, check=True,
        )
        icons = Path(stage) / runtime_prefix.lstrip("/") / "share/icons"
        check_install(icons)
        check_shared_storage(icons)
        for variant in ("dark", "dark-left", "light", "light-left"):
            assert (icons / ("phinger-cursors-" + variant) / "cursors/default").is_file()
        print("PASS: session installer stages all eight bundled cursor themes")


if __name__ == "__main__":
    source = Path("assets/neumorph/themes.tar.xz")
    check_archive(source)
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("zig-out/share/icons")
    check_install(root)
    check_shared_storage(root)
    check_session_install(root)
