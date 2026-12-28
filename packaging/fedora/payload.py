#!/usr/bin/env python3
"""Build an exact RPM file manifest and private ELF dependency filter."""
import os
import re
import stat
import subprocess
import sys
from pathlib import Path, PurePosixPath


def owned_directory(path: str) -> bool:
    for prefix in ("/usr/lib/rediwm", "/usr/share/rediwm", "/usr/share/licenses/rediwm"):
        if path == prefix or path.startswith(prefix + "/"):
            return True
    for parent, prefix in (("/usr/share/icons/", "phinger-"), ("/usr/share/plymouth/themes/", "rediwm-")):
        if path.startswith(parent) and path[len(parent):].split("/", 1)[0].startswith(prefix):
            return True
    return False


def quote(path: str) -> str:
    # Refuse names that could become RPM spec directives or glob patterns.
    if any(c in path for c in '\n\r\t%"\\*?[]'):
        raise ValueError(f"unsafe RPM path: {path!r}")
    return '"' + path + '"'


def private_regex(sonames: list[str]) -> str:
    if not sonames:
        return "^$"
    for name in sonames:
        if not re.fullmatch(r"[A-Za-z0-9_.+-]+", name):
            raise ValueError(f"invalid private SONAME: {name!r}")
    # Bracket quoting avoids an RPM macro expansion swallowing backslashes.
    alternatives = [name.replace(".", "[.]").replace("+", "[+]") for name in sorted(set(sonames))]
    return "^(" + "|".join(alternatives) + ")($|[(])"


def generate(root: Path) -> tuple[list[str], list[str]]:
    root = root.resolve(strict=True)
    if set(root.iterdir()) != {root / "usr"} or not (root / "usr").is_dir():
        raise ValueError("RPM payload must be staged exclusively under /usr")
    if (root / "usr/local").exists():
        raise ValueError("/usr/local is not a package-managed prefix")
    manifest = []
    sonames = set()
    for dirpath, dirs, files in os.walk(root, followlinks=False):
        for name in sorted(dirs + files):
            f = Path(dirpath) / name
            path = "/" + f.relative_to(root).as_posix()
            mode = f.lstat().st_mode
            if stat.S_ISDIR(mode):
                if owned_directory(path):
                    manifest.append("%dir " + quote(path))
                continue
            if stat.S_ISLNK(mode):
                link = os.readlink(f)
                if PurePosixPath(link).is_absolute():
                    target = root / link.lstrip("/")
                else:
                    target = f.parent / link
                # Reject accidental links outside the payload or dangling aliases.
                if not target.resolve(strict=True).is_relative_to(root):
                    raise ValueError(f"symlink escapes payload: {path}")
            elif not stat.S_ISREG(mode):
                raise ValueError(f"unexpected staged file type: {path}")
            if path.startswith("/usr/lib/systemd/") or path.startswith("/usr/lib/sysusers.d/") or path.startswith("/usr/lib/tmpfiles.d/"):
                raise ValueError(f"unexpected display-manager/system service payload: {path}")
            prefix = "%license " if path.startswith("/usr/share/licenses/rediwm/") else ""
            manifest.append(prefix + quote(path))
            if stat.S_ISREG(mode) and path.startswith("/usr/lib/rediwm/"):
                q = subprocess.run(["readelf", "-d", str(f)], capture_output=True, text=True)
                sonames.update(re.findall(r"\(SONAME\).*?\[([^\]]+)\]", q.stdout))
    if not (root / "usr/bin/rediwm").is_file() or not (root / "usr/share/wayland-sessions/rediwm-release-safe.desktop").is_file():
        raise ValueError("missing compositor or session entry")
    private_regex(list(sonames))  # validate before writing
    return sorted(manifest), sorted(sonames)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--requires-regex":
        print(private_regex(Path(sys.argv[2]).read_text().splitlines()))
    elif len(sys.argv) == 4:
        files, sonames = generate(Path(sys.argv[1]))
        Path(sys.argv[2]).write_text("\n".join(files) + "\n")
        Path(sys.argv[3]).write_text("\n".join(sonames) + ("\n" if sonames else ""))
    else:
        raise SystemExit("usage: payload.py ROOT MANIFEST SONAMES | --requires-regex SONAMES")
