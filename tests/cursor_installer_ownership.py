#!/usr/bin/env python3
"""Exercise the actual cursor install stanza using only private test directories."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def check():
    script = (ROOT / "scripts/install-session-root.sh").read_text()
    fragment = script.split("# Bundled Xcursor themes", 1)[1]
    fragment = fragment[fragment.index("\ncursor_themes="):].split("# Bundled wallpapers", 1)[0]
    themes = re.search(r"cursor_themes='([^']+)'", fragment).group(1).split()
    assert len(themes) == 8 and len(set(themes)) == 8, themes
    # On unprivileged CI all source files have our own UID. Assert the ownership
    # policy separately; root also performs the actual foreign-UID/GID test.
    copy = [line for line in fragment.splitlines() if line.startswith("cp ")]
    assert len(copy) == 1 and "--no-preserve=ownership" in copy[0].split(), copy
    with tempfile.TemporaryDirectory(prefix="rediwm-cursor-ownership-") as tmp:
        root = Path(tmp)
        source, dest, stage = root / "source", root / "dest", root / "stage"
        stage.mkdir()
        icons = source / "share/icons"
        installed = dest / "icons"
        for theme in themes:
            cursors = icons / theme / "cursors"
            cursors.mkdir(parents=True)
            (cursors / "default").symlink_to("pointer")
        first = icons / themes[0] / "cursors/pointer"
        first.write_bytes(b"test cursor")
        for theme in themes[1:]:
            os.link(first, icons / theme / "cursors/pointer")
        privileged = os.geteuid() == 0
        if privileged:
            for path in icons.rglob("*"):
                os.chown(path, 65534, 65534, follow_symlinks=False)
        env = dict(os.environ, release_dir=str(source), datadir=str(dest), stage=str(stage))
        subprocess.run(["sh", "-eu", "-c", fragment], env=env, check=True)
        canonical = installed / themes[0] / "cursors/pointer"
        assert canonical.read_bytes() == b"test cursor"
        for theme in themes:
            cursors = installed / theme / "cursors"
            assert (cursors / "pointer").samefile(canonical), theme
            alias = cursors / "default"
            assert alias.is_symlink() and alias.readlink() == Path("pointer"), theme
            assert alias.read_bytes() == b"test cursor", theme
            for path in (installed / theme, cursors, cursors / "pointer", alias):
                stat = path.lstat()
                assert stat.st_uid == os.geteuid(), path
                if privileged:
                    assert stat.st_gid == os.getegid(), path
        assert not list(installed.glob(".rediwm-cursors.*"))
    print("PASS: installer ownership policy, cross-theme hardlinks and relative aliases" +
          (" (foreign source ownership)" if privileged else " (unprivileged)"))


if __name__ == "__main__":
    check()
