#!/usr/bin/env python3
"""Local fast Clint package: rebuild native desktop/supervisor over exact B10i.

Run as the normal makepkg user. Never installs a package or edits the original
PKGBUILD. The B10i archive remains the offline rollback.
"""
import argparse
import hashlib
import fcntl
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import subprocess
import tarfile

BASE = "10ee426b8ca1206e73c8100c6ec4a538b49c5abb"
TARGET = "0a870e0030a6880ba49272c0161e5000c622aba0"
BUILD_BLOB = "f66bc793142c663fd083bdb919e7de21d32f472c"
PKGNAME = "rediwm-git"
BINARIES = {"usr/bin/rediwm-native-desktop", "usr/bin/rediwm-native-session"}
REQUIRED = BINARIES | {
    "usr/bin/rediwm", "usr/bin/rediwm-session", "usr/bin/rediwm-dm",
    "usr/bin/rediwm-msg", "usr/bin/rediwm-files", "usr/bin/rediwm-settings",
    "usr/lib/systemd/system/rediwm-dm.service",
    "usr/share/wayland-sessions/rediwm-clint-experimental.desktop",
    "usr/share/wayland-sessions/rediwm-release-safe.desktop",
    "etc/rediwm/dm.conf", "etc/pam.d/rediwm-greeter",
    "etc/pam.d/rediwm-dm", "etc/pam.d/rediwm-dm-autologin",
}
BACKUPS = {"etc/rediwm/dm.conf", "etc/pam.d/rediwm-greeter",
           "etc/pam.d/rediwm-dm", "etc/pam.d/rediwm-dm-autologin"}
ALLOWED = {
    "src/native/Makefile",
    "src/native/desktop.h",
    "src/native/protocols.h",
    "src/native/server.h",
    "src/native_desktop.zig",
    "src/native_game.zig",
    "src/native_hints.zig",
    "src/native_kms.zig",
    "src/native_kms_gpu.zig",
    "src/native_kms_output.zig",
    "src/native_kms_timing.zig",
    "src/native_opaque.zig",
    "src/native_protocols.zig",
    "src/native_server.zig",
    "src/native_surface.zig",
    "src/native_transaction.zig",
    "tests/game_client.c",
    "tests/native_scene/gamma_fixture.c",
    "tests/native_scene/hints.zig",
    "tests/native_scene/kms_fixture.c",
    "tests/native_scene/protocols.zig",
    "tests/native_scene/server.zig",
    "tests/native_scene/settings_app.py",
    "tests/wlr_protocols.py",
    "tests/wlr_protocols_client.c",
}
META = {".PKGINFO", ".BUILDINFO", ".MTREE"}
META_IGNORE = {"pkgver", "builddate", "size", "packager"}
MARKER = "# Generated local Clint fast package (B10i baseline)"

def run(args, **kw):
    return subprocess.run(args, check=True, **kw)

def output(args, **kw):
    return run(args, text=True, stdout=subprocess.PIPE, **kw).stdout.strip()

def require(ok, message):
    if not ok:
        raise SystemExit(message)

def hash_stream(stream):
    h = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        h.update(block)
    return h.hexdigest()

def hash_file(path):
    with open(path, "rb") as f:
        return hash_stream(f)

def name_of(name):
    p = PurePosixPath(name)
    require(not p.is_absolute() and ".." not in p.parts, f"Unsafe archive member: {name}")
    return str(p)

def manifest(path):
    rows, meta = {}, {}
    require(str(path).endswith(".pkg.tar.zst"), "Expected an Arch .pkg.tar.zst archive")
    with subprocess.Popen(["zstd", "-dc", "--", str(path)], stdout=subprocess.PIPE) as proc:
        with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
            for member in archive:
                name = name_of(member.name)
                if name == ".":
                    continue
                require(name not in rows, f"Duplicate archive member: {name}")
                if name == ".PKGINFO":
                    require(not meta and member.isfile(), "Invalid package metadata")
                    for line in archive.extractfile(member).read().decode().splitlines():
                        if " = " in line:
                            key, val = line.split(" = ", 1)
                            meta.setdefault(key, []).append(val)
                    continue
                if name in META:
                    continue
                require(name not in {".INSTALL", ".CHANGELOG"}, "Package has install/changelog handling; use a full build")
                if member.isfile():
                    data = hash_stream(archive.extractfile(member))
                    kind = "file"
                elif member.isdir():
                    kind, data = "directory", ""
                elif member.issym():
                    kind, data = "symlink", member.linkname
                elif member.islnk():
                    kind, data = "hardlink", name_of(member.linkname)
                else:
                    raise SystemExit(f"Unsupported archive member: {name}")
                rows[name] = (kind, member.mode, member.uid, member.gid, data)
        # zstd may still have tar padding after the end marker. Drain to EOF.
        while proc.stdout.read(1024 * 1024):
            pass
        require(proc.wait() == 0, "Unable to decode package")
    require(meta.get("pkgname") == [PKGNAME], f"Expected {PKGNAME} package")
    return meta, rows

def version(meta):
    vals = meta.get("pkgver", [])
    require(len(vals) == 1, "Missing package version")
    return vals[0]

def pin_matches(ver, pin):
    match = re.search(r"\.([0-9a-f]{7,40})-[0-9]+(?:\.[0-9]+)?$", ver)
    return bool(match and pin.startswith(match[1]))

def check_baseline(meta, rows):
    require(pin_matches(version(meta), BASE), f"Not exact B10i package version: {version(meta)}")
    require(meta.get("arch") == ["x86_64"], "Expected x86_64 B10i")
    require(REQUIRED <= rows.keys(), f"Baseline is incomplete: {sorted(REQUIRED-rows.keys())}")
    require(BACKUPS <= set(meta.get("backup", [])), "Baseline lacks expected Pacman backup declarations")
    for p in REQUIRED:
        require(rows[p][0] == "file", f"Expected regular file: {p}")
    for p in BINARIES | {"usr/bin/rediwm", "usr/bin/rediwm-dm"}:
        require(rows[p][1] & 0o111 != 0, f"Not executable: {p}")

def check_installed(meta, rows):
    require(output(["pacman", "-Q", PKGNAME]) == f"{PKGNAME} {version(meta)}",
            "Installed package is not the selected exact B10i rollback archive")
    for p in BINARIES | {"usr/bin/rediwm", "usr/bin/rediwm-dm"}:
        path = "/" + p
        require(output(["pacman", "-Qoq", path]) == PKGNAME, f"Wrong package owner: {path}")
        require(hash_file(path) == rows[p][4], f"Installed {path} differs from baseline archive")

def compare_packages(old_meta, old_rows, new_meta, new_rows, target):
    require(pin_matches(version(new_meta), target), f"Wrong new package source revision: {version(new_meta)}")
    require(old_rows.keys() == new_rows.keys(), f"Payload inventory changed: {sorted(old_rows.keys() ^ new_rows.keys())}")
    changed = {p for p in old_rows if old_rows[p] != new_rows[p]}
    require(changed <= BINARIES, f"Unexpected file/mode/owner/link change: {sorted(changed-BINARIES)}")
    for p in BINARIES:
        require(new_rows[p][:4] == old_rows[p][:4], f"Native binary ownership or permissions changed: {p}")
        require(new_rows[p][0] == "file", f"Native binary is not regular: {p}")
    def metadata(meta):
        return {k: sorted(v) for k, v in meta.items() if k not in META_IGNORE}
    require(metadata(old_meta) == metadata(new_meta), "Package dependency, backup, identity, or other metadata changed")
    return changed

RECIPE = r'''
# Generated local fast path. The source pin and full rollback archive were checked.
source=("git+${url}.git#commit=${_clint_target}")
sha256sums=('SKIP')
# Do not re-strip, purge, compress or remove recycled package files.
_clint_options=("${options[@]}")
options=()
for _clint_opt in "${_clint_options[@]}"; do
  case "${_clint_opt#!}" in
    strip|debug|zipman|purge|emptydirs|docs|libtool|staticlibs) ;;
    *) options+=("$_clint_opt") ;;
  esac
done
options+=('!strip' '!debug' '!zipman' '!purge' 'emptydirs' 'docs' 'libtool' 'staticlibs')

prepare() {
  cd "$srcdir/rediwm"
  test "$(git rev-parse HEAD)" = "$_clint_target" || return 1
  test -z "$(git status --porcelain --untracked-files=normal)" || { printf "%s\n" "Tracked/untracked worktree changes: stop" >&2; return 1; }
  git merge-base --is-ancestor "$_clint_base" HEAD || return 1
  test "$(git hash-object build.zig)" = "$_clint_build_blob" || {
    printf '%s\n' 'Shared build graph changed; use a full package' >&2; return 1;
  }
  local changed
  changed=$(mktemp) || return 1
  git diff --no-renames --name-only -z "$_clint_base" HEAD > "$changed" || { rm -f "$changed"; return 1; }
  while IFS= read -r -d '' path; do
    case "$path" in
      src/native/Makefile|src/native/desktop.h|src/native/protocols.h|src/native/server.h|src/native_desktop.zig|src/native_game.zig|src/native_hints.zig|src/native_kms.zig|src/native_kms_gpu.zig|src/native_kms_output.zig|src/native_kms_timing.zig|src/native_opaque.zig|src/native_protocols.zig|src/native_server.zig|src/native_surface.zig|src/native_transaction.zig|tests/game_client.c|tests/native_scene/gamma_fixture.c|tests/native_scene/hints.zig|tests/native_scene/kms_fixture.c|tests/native_scene/protocols.zig|tests/native_scene/server.zig|tests/native_scene/settings_app.py|tests/wlr_protocols.py|tests/wlr_protocols_client.c) ;;
      *) printf 'Shared or unreviewed source changed: %s\n' "$path" >&2; rm -f "$changed"; return 1 ;;
    esac
  done < "$changed"
  rm -f "$changed"
}

build() (
  cd "$srcdir/rediwm" || exit 1
  test "$(git rev-parse HEAD)" = "$_clint_target" || exit 1
  test "$(git hash-object build.zig)" = "$_clint_build_blob" || exit 1
  original=$(mktemp)
  cp -p -- build.zig "$original" || exit 1
  trap 'if ! cp -p -- "$original" build.zig; then echo "Restore build.zig from $original" >&2; exit 1; fi; rm -f -- "$original"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  # Temporary graph-only change: default install still includes other programs.
  python3 - <<'PYGRAPH' || exit 1
from pathlib import Path
p = Path("build.zig")
s = p.read_text()
old = "        if (native_recorder) _ = @import(\"build/recorder.zig\").add(ctx);"
assert s.count(old) == 1
s = s.replace(old, "        const core_install = b.step(\"install-native-core\", \"Install native desktop and supervisor only\");\n        core_install.dependOn(&b.addInstallArtifact(native_desktop, .{}).step);\n"+old)
old = "            b.installArtifact(native_session);"
assert s.count(old) == 1
s = s.replace(old, old+"\n            core_install.dependOn(&b.addInstallArtifact(native_session, .{}).step);")
p.write_text(s)
PYGRAPH
  zig build install-native-core -Doptimize=ReleaseSafe -j"$(nproc)" \
    -Dinstall-prefix=/usr -Dnative-desktop=gles -Dnative-kms=true \
    -Dnative-xwayland=true -Dnative-auth=true -Dnative-recorder=true \
    -Dnative-session=true -Dnative-apps=false \
    --prefix "$srcdir/rediwm-native-build-prefix" || exit 1
)

package() {
  test "$(sha256sum -- "$_clint_archive" | cut -d ' ' -f 1)" = "$_clint_archive_hash" || return 1
  test "$(git -C "$srcdir/rediwm" rev-parse HEAD)" = "$_clint_target" || return 1
  test "$(git -C "$srcdir/rediwm" hash-object build.zig)" = "$_clint_build_blob" || return 1
  test -z "$(find "$pkgdir" -mindepth 1 -print -quit)" || return 1
  bsdtar -xpf "$_clint_archive" -C "$pkgdir" || return 1
  rm -f -- "$pkgdir/.PKGINFO" "$pkgdir/.BUILDINFO" "$pkgdir/.MTREE"
  for binary in rediwm-native-desktop rediwm-native-session; do
    test -x "$srcdir/rediwm-native-build-prefix/bin/$binary" || return 1
    test -f "$pkgdir/usr/bin/$binary" && test ! -L "$pkgdir/usr/bin/$binary" || return 1
    install -m755 "$srcdir/rediwm-native-build-prefix/bin/$binary" "$pkgdir/usr/bin/$binary" || return 1
  done
}
'''

def make_recipe(original, target, archive, checksum):
    require(not re.search(r"(?m)^\s*prepare\s*\(\s*\)", original), "Original recipe has a prepare function; inspect before overriding")
    require(len(re.findall(r"(?m)^source=", original)) == 1, "Expected exactly one active source assignment")
    require(re.search(r"(?m)^pkgname=[\'\"]?rediwm-git[\'\"]?\s*$", original) is not None, "Expected original rediwm-git recipe")
    fields = {"_clint_target":target, "_clint_base":BASE, "_clint_build_blob":BUILD_BLOB,
              "_clint_archive":str(archive), "_clint_archive_hash":checksum}
    return original + "\n" + MARKER + "\n" + "\n".join(f"{k}={shlex.quote(v)}" for k,v in fields.items()) + "\n" + RECIPE

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, default=Path.home()/"Projects/clint-fifth-c0Zdpr")
    parser.add_argument("--target", default=TARGET, help="Exact reviewed native-only descendant of B10i")
    parser.add_argument("--base", type=Path, help="Exact B10i .pkg.tar.zst archive (autofind if omitted)")
    args = parser.parse_args()
    require(os.getuid() != 0, "Run as the ordinary makepkg user, not root")
    require(args.target == TARGET, "Use only the exact reviewed target; re-audit new source changes first")
    work = args.work.resolve()
    original = work/"PKGBUILD"
    require(original.is_file() and (work/"src/rediwm/.git").exists(), "Expected the warm package build directory")
    lock = open(work/".clint-fast.lock", "a+")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise SystemExit("Another fast package build is active")
    archive = args.base
    if archive is None:
        candidates = list(work.glob(f"rediwm-git-*{BASE[:8]}*.pkg.tar.zst")) + list((work/"clint-fast-packages").glob(f"rediwm-git-*{BASE[:8]}*.pkg.tar.zst"))
        require(len(candidates) == 1, "Pass --base with the exact B10i archive")
        archive = candidates[0]
    archive = archive.resolve()
    old_meta, old_rows = manifest(archive)
    check_baseline(old_meta, old_rows)
    check_installed(old_meta, old_rows)
    checksum = hash_file(archive)
    original_hash = hash_file(original)
    old = original.read_text()
    target_recipe = work/f"PKGBUILD.clint-fast.{args.target[:8]}"
    if target_recipe.exists():
        require(MARKER in target_recipe.read_text(), "Refusing to overwrite non-generated recipe")
    target_recipe.write_text(make_recipe(old, args.target, archive, checksum))
    destination = work/"clint-fast-packages"
    destination.mkdir(exist_ok=True)
    env = dict(os.environ, PKGDEST=str(destination))
    # No installation, no privilege escalation. The original recipe remains unchanged.
    run(["makepkg", "-p", target_recipe.name, "-f", "--nocheck"], cwd=work, env=env)
    require(hash_file(original) == original_hash, "Original PKGBUILD unexpectedly changed")
    checkout = work/"src/rediwm"
    require(output(["git", "rev-parse", "HEAD"], cwd=checkout) == args.target, "Incorrect source checkout")
    require(output(["git", "status", "--porcelain", "--untracked-files=normal"], cwd=checkout) == "", "Source checkout not restored cleanly")
    changed_source = output(["git", "diff", "--no-renames", "--name-only", BASE, args.target], cwd=checkout).splitlines()
    require(set(changed_source) == ALLOWED, "Unexpected shared source delta")
    require(hash_file(archive) == checksum, "Rollback archive unexpectedly changed")
    result = output(["makepkg", "-p", target_recipe.name, "--packagelist"], cwd=work, env=env).splitlines()
    require(len(result) == 1, "Expected exactly one output package")
    package = Path(result[0]).resolve()
    require(package.parent == destination and package != archive, "Unexpected output package location")
    new_meta, new_rows = manifest(package)
    changed = compare_packages(old_meta, old_rows, new_meta, new_rows, args.target)
    print("PASS: package metadata, backup/PAM declarations, all other payload bytes, ownership, modes and links match B10i")
    print("Changed native files:", ", ".join(sorted(changed)) or "(identical)")
    print("Package:", package)
    print("Rollback:", archive)
    print("Nothing installed. Install manually only if this PASS is present.")

if __name__ == "__main__":
    main()
