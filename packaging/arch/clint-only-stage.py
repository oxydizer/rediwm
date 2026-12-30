#!/usr/bin/env python3
"""Validate and stage a fresh native /usr prefix, never install to the host."""
import argparse
import os
import re
from pathlib import Path
import stat
import subprocess

PROGRAMS = {
    "rediwm-native-desktop", "rediwm-native-session", "rediwm-clint-login",
    "rediwm-msg", "rediwm-image-decode", "rediwm-files", "rediwm-files-terminal",
    "rediwm-images", "rediwm-monitor", "rediwm-calculator", "rediwm-widget-factory",
    "rediwm-theme-editor", "rediwm-clock", "rediwm-settings", "rediwm-terminal",
    "rediwm-editor", "rediwm-pdf", "rediwm-share-picker", "rediwm-video",
    "rediwm-player", "rediwm-recorder", "rediwm-gsettings", "rediwm-keys",
    "rediwm-firewall-helper", "rediwm-theme",
}
LIBS = {
    "rediwm/ladspa/rediwm-bass.so", "rediwm/files-bash.so",
    "rediwm/qt5/styles/librediwm-style.so", "rediwm/qt6/styles/librediwm-style.so",
}
APPS = {
    "rediwm-theme", "rediwm-files", "rediwm-images", "rediwm-monitor",
    "rediwm-calculator", "rediwm-widget-factory", "rediwm-theme-editor",
    "rediwm-clock", "rediwm-settings", "rediwm-terminal", "rediwm-editor",
    "rediwm-pdf", "rediwm-video", "rediwm-player",
}
CURSORS = {
    "phinger-cursors-dark", "phinger-cursors-dark-left", "phinger-cursors-light",
    "phinger-cursors-light-left", "phinger-cursors-neumorph-dark",
    "phinger-cursors-neumorph-light", "phinger-cursors-neumorph-light-left",
    "phinger-neumorph-dark-left-inverted-hybrid",
}
THEMES = {
    "amber-dawn", "amber-dusk", "arctic-blue", "blackout", "candy-arcade",
    "classic-95", "gold", "graphite-amber", "graphite-scarlet", "gruvbox-ember",
    "lime-dusk", "monolith", "paper-slate", "redi-blue", "redi-mocha",
    "rose-dusk", "teal-dusk",
}
SESSION = "rediwm-clint-experimental.desktop"
SHARE = {
    "applications", "icons", "licenses", "mime", "polkit-1", "rediwm",
    "wayland-sessions", "xdg-desktop-portal",
}
REQUIRED = {
    "share/mime/packages/rediwm-theme.xml",
    "share/applications/rediwm-mimeapps.list",
    "share/polkit-1/actions/org.rediwm.firewall.policy",
    "share/xdg-desktop-portal/rediwm-portals.conf",
    "share/xdg-desktop-portal/portals/rediwm.portal",
    "share/licenses/rediwm/libvterm-LICENSE",
    "share/licenses/rediwm/miniaudio-LICENSE",
    "share/licenses/rediwm/UNICODE-LICENSE.txt",
    "share/icons/hicolor/128x128/apps/redi-fm-icon.png",
    "share/icons/hicolor/128x128/apps/rediwm-settings.png",
    "share/rediwm/wallpapers/wallpaper-gold.png",
    "share/wayland-sessions/" + SESSION,
} | {"share/applications/" + app + ".desktop" for app in APPS} | {
    "share/rediwm/themes/" + theme + "/theme.toml" for theme in THEMES
}
FORBIDDEN = {
    "rediwm", "rediwm-session", "rediwm-dm", "rediwm-greeter",
    "rediwm-release-safe.desktop", "rediwm.desktop", "rediwm-dm.service",
    "rediwm-dm.conf", "xdg-desktop-portal-wlr", "pam.d", "systemd",
    "sysusers.d", "tmpfiles.d", "org.rediwm.accounts.policy",
}

def require(ok, message):
    if not ok:
        raise ValueError(message)

def names(directory):
    return {p.name for p in directory.iterdir()}

def regular(path):
    return path.is_file() and not path.is_symlink() and path.stat().st_size > 0

def inventory(root):
    """No absolute/escaping aliases, special files or privilege bits."""
    for directory, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            path = Path(directory) / name
            relative = path.relative_to(root)
            info = path.lstat()
            require(name not in FORBIDDEN or relative.parts[0] == "share" and
                    name == "rediwm" and relative.as_posix() in {"share/rediwm", "share/licenses/rediwm"}
                    or relative.as_posix() == "lib/rediwm", f"Forbidden payload: {relative}")
            require("wlroots" not in name.lower(), f"Forbidden wlroots file: {relative}")
            if stat.S_ISLNK(info.st_mode):
                target = os.readlink(path)
                require(not os.path.isabs(target), f"Absolute symlink: {relative}")
                require(path.resolve(strict=True).is_relative_to(root), f"Escaping symlink: {relative}")
            else:
                require(stat.S_ISREG(info.st_mode) or stat.S_ISDIR(info.st_mode),
                        f"Special file: {relative}")
                require(not info.st_mode & (stat.S_ISUID | stat.S_ISGID),
                        f"Privileged file: {relative}")
            yield path, info

def verify(root):
    root = root.resolve(strict=True)
    require(root.is_dir() and root != Path("/"), "Expected a private prefix")
    require(names(root) == {"bin", "lib", "share", "programs", "install-prefix"},
            "Unexpected or incomplete prefix top-level inventory")
    for sub in ("bin", "lib", "share"):
        require((root / sub).is_dir() and not (root / sub).is_symlink(),
                f"Expected a real directory: {sub}")
    for filename in ("install-prefix", "programs"):
        require(regular(root / filename), f"Missing build manifest: {filename}")
    require((root / "install-prefix").read_text().strip() == "/usr", "Runtime prefix is not /usr")
    programs = (root / "programs").read_text().splitlines()
    require(len(programs) == len(set(programs)) and set(programs) == PROGRAMS,
            f"Program manifest mismatch: {sorted(set(programs) ^ PROGRAMS)}")
    require(names(root / "bin") == PROGRAMS, "Stale or missing program in bin/")
    require(names(root / "share") == SHARE, "Unexpected or missing share/ inventory")
    require(names(root / "share/wayland-sessions") == {SESSION}, "Unexpected session entry")
    require(names(root / "share/xdg-desktop-portal") == {"rediwm-portals.conf", "portals"},
            "Unexpected portal backend data")
    require(names(root / "share/xdg-desktop-portal/portals") == {"rediwm.portal"},
            "Unexpected portal descriptor")
    require(names(root / "share/polkit-1/actions") == {"org.rediwm.firewall.policy"},
            "Unexpected privileged policy")
    require(names(root / "share/applications") == {app + ".desktop" for app in APPS} |
            {"rediwm-mimeapps.list"}, "Unexpected application entry")
    require(names(root / "share/rediwm") == {"wallpapers", "themes", "shell-integration"},
            "Unexpected RediWM data or DM residue")
    require(names(root / "share/icons") == CURSORS | {"hicolor"}, "Unexpected cursor inventory")
    for cursor in CURSORS:
        require((root / "share/icons" / cursor / "cursors").is_dir(), f"Missing cursor theme: {cursor}")
    for file in REQUIRED:
        require(regular(root / file), f"Missing data file: {file}")
    all_lib_entries = {
        p.relative_to(root / "lib").as_posix() for p in (root / "lib").rglob("*")
        if p.is_file() or p.is_symlink()
    }
    require(all_lib_entries == LIBS, f"Unexpected or missing plugin: {sorted(all_lib_entries ^ LIBS)}")
    require(all(regular(root / "lib" / p) for p in LIBS), "Expected regular shared plugins")
    session = (root / "share/wayland-sessions" / SESSION).read_text()
    require("Exec=/usr/bin/rediwm-clint-login\n" in session and
            "TryExec=/usr/bin/rediwm-clint-login\n" in session and
            "DesktopNames=rediwm\n" in session, "Invalid native session entry")
    portal = (root / "share/xdg-desktop-portal/rediwm-portals.conf").read_text()
    require("=wlr" not in portal and "ScreenCast" not in portal, "Classic screen cast backend configured")
    for program in PROGRAMS:
        path = root / "bin" / program
        require(regular(path), f"Invalid program: {program}")
        with path.open("rb") as stream:
            magic = stream.read(4)
        if program == "rediwm-clint-login":
            require(magic == b"#!/b" and "/usr/bin/rediwm-native-session --xwayland-gl --seat-card" in path.read_text(),
                    "Invalid explicit-card login wrapper")
        else:
            require(magic == b"\x7fELF" and path.stat().st_mode & 0o111, f"Not an executable ELF program: {program}")
    for path, info in inventory(root):
        if not stat.S_ISREG(info.st_mode):
            continue
        with path.open("rb") as stream:
            if stream.read(4) != b"\x7fELF":
                continue
        dynamic = subprocess.run(["readelf", "-d", str(path)], check=True, text=True,
                                 stdout=subprocess.PIPE).stdout.lower()
        require("wlroots" not in dynamic, f"Classic ELF dependency: {path.relative_to(root)}")
    print(f"PASS: native program manifest ({len(PROGRAMS)} programs), assets, session and ELF dependencies")

def stage(root, destination):
    root = root.resolve(strict=True)
    require(destination.is_dir() and not destination.is_symlink(), "Expected an existing staging directory")
    destination = destination.resolve(strict=True)
    require(destination != Path("/") and not destination.is_relative_to(root) and
            not root.is_relative_to(destination) and not any(destination.iterdir()),
            "Destination must be an empty private staging directory")
    verify(root)
    usr = destination / "usr"
    usr.mkdir(mode=0o755)
    # One copy operation preserves relative symlinks and cross-theme hardlinks.
    subprocess.run(["cp", "-a", "--no-preserve=ownership", "--",
                    *(str(root / name) for name in ("bin", "lib", "share")), str(usr)], check=True)
    for path, info in inventory(usr):
        if stat.S_ISLNK(info.st_mode):
            continue
        if stat.S_ISDIR(info.st_mode):
            path.chmod(0o755)
        elif path.parent == usr / "bin":
            path.chmod(0o755)
        else:
            path.chmod(0o644)
    require(names(destination) == {"usr"}, "Unexpected staging layout")
    require(names(usr / "bin") == PROGRAMS, "Staged program inventory mismatch")
    print("PASS: private /usr staging only; no Classic, DM, PAM, service or system changes")

def verify_archive(archive, pin):
    require(re.fullmatch(r"[0-9a-f]{40}", pin or ""), "Expected exact source pin")
    require(archive.is_file(), "Package archive not found")
    def tar(*args):
        return subprocess.run(["bsdtar", *args, str(archive)], check=True, text=True,
                              stdout=subprocess.PIPE).stdout
    # bsdtar expects the member after the archive name.
    package_info = subprocess.run(["bsdtar", "-xOf", str(archive), ".PKGINFO"],
                                  check=True, text=True, stdout=subprocess.PIPE).stdout
    fields = {}
    for line in package_info.splitlines():
        if " = " in line:
            key, value = line.split(" = ", 1)
            fields.setdefault(key, []).append(value)
    require(fields.get("pkgname") == ["rediwm-clint-experimental"], "Wrong package identity")
    require(set(fields.get("conflict", [])) == {"rediwm", "rediwm-git"}, "Wrong package conflicts")
    require(not fields.get("provides") and not fields.get("backup"), "Unexpected Classic/PAM integration")
    require(all("wlroots" not in d.lower() and "portal-wlr" not in d.lower()
                for d in fields.get("depend", [])), "Classic runtime dependency")
    version, = fields.get("pkgver", [""])
    match = re.search(r"\.([0-9a-f]{7,40})-[0-9]+$", version)
    require(match and pin.startswith(match[1]), "Package filename metadata does not match source pin")
    members = []
    for entry in tar("-tf").splitlines():
        name = entry.removeprefix("./").rstrip("/")
        require(not name.startswith("/") and ".." not in Path(name).parts, "Unsafe package member")
        if name:
            members.append(name)
    require(len(members) == len(set(members)), "Duplicate package members")
    require(all(m in {".PKGINFO", ".BUILDINFO", ".MTREE", "usr"} or
                m.startswith(("usr/bin/", "usr/lib/", "usr/share/")) or
                m in {"usr/bin", "usr/lib", "usr/share"} for m in members),
            "Package contains host integration or install hook")
    actual_bins = {m.removeprefix("usr/bin/") for m in members if m.startswith("usr/bin/")}
    require(actual_bins == PROGRAMS, "Final archive program inventory mismatch")
    require({m.removeprefix("usr/share/wayland-sessions/") for m in members
             if m.startswith("usr/share/wayland-sessions/")} == {SESSION}, "Final archive session inventory mismatch")
    for name in members:
        parts = Path(name).parts
        require("wlroots" not in name.lower() and "portal-wlr" not in name.lower() and
                not (set(parts) & (FORBIDDEN - {"rediwm"})),
                f"Forbidden archive member: {name}")
    print(f"PASS: package {version}, exact pin, conflicts, native-only archive inventory")

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("verify", "stage", "archive"))
    parser.add_argument("prefix", type=Path)
    parser.add_argument("destination", nargs="?", type=Path)
    parser.add_argument("--pin")
    args = parser.parse_args()
    if args.action == "verify" and args.destination is None:
        verify(args.prefix)
    elif args.action == "stage" and args.destination is not None:
        stage(args.prefix, args.destination)
    elif args.action == "archive" and args.destination is None:
        verify_archive(args.prefix, args.pin)
    else:
        parser.error("stage requires a destination; verify and archive do not take one")

if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"FAIL: {error}")
