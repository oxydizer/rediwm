#!/usr/bin/env python3
"""Check installed Neumorph hybrid themes without user theme directories."""
from pathlib import Path
import hashlib
import sys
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


if __name__ == "__main__":
    source = Path("assets/neumorph/themes.tar.xz")
    check_archive(source)
    check_install(Path(sys.argv[1]) if len(sys.argv) > 1 else Path("zig-out/share/icons"))
