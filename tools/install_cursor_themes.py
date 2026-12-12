#!/usr/bin/env python3
"""Install optimized bundled cursor themes from trusted build inputs."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

# Reuse the qualified transformations, with no third-party dependencies.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests"))
from cursor_storage_audit import THEMES
from neumorph_crop import THEME, crop
from cursor_deduplicate import inventory


def install(generated, archive, destination):
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".rediwm-cursors-", dir=destination) as temporary:
        stage = Path(temporary)
        for name in THEMES[:4]:
            shutil.copytree(generated / name, stage / name, symlinks=True)
        subprocess.run(["tar", "-xJf", str(archive), "-C", str(stage)], check=True)
        for path in sorted((stage / THEME / "cursors").iterdir()):
            if path.is_file() and not path.is_symlink():
                path.write_bytes(crop(path.read_bytes()))
        before = inventory(stage)
        groups = {}
        for relative, key in before.items():
            path = stage / relative
            canonical = groups.setdefault(key, path)
            if canonical == path or os.path.samefile(canonical, path):
                continue
            if canonical.read_bytes() != path.read_bytes():
                raise ValueError("hash collision")
            path.unlink()
            os.link(canonical, path)
        if inventory(stage) != before:
            raise ValueError("deduplication changed assets")
        # Never overwrite an old hardlinked inode. Replace only owned themes.
        for name in THEMES:
            target = destination / name
            if target.is_symlink() or target.is_file():
                target.unlink()
            elif target.exists():
                shutil.rmtree(target)
            os.rename(stage / name, target)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit("usage: install_cursor_themes.py GENERATED ARCHIVE DESTINATION")
    install(*(Path(arg).resolve() for arg in sys.argv[1:]))
