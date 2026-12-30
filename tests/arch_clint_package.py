#!/usr/bin/env python3
"""Focused build-prefix and package validator regression; no real build or install."""
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

SCRIPT = Path(__file__).resolve().parents[1] / "packaging/arch/clint-only-stage.py"
spec = importlib.util.spec_from_file_location("clint_stage", SCRIPT)
stage_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stage_module)

def write(path, value="fixture\n"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value)

def fake_prefix(root):
    write(root / "install-prefix", "/usr\n")
    write(root / "programs", "\n".join(sorted(stage_module.PROGRAMS)) + "\n")
    for name in stage_module.PROGRAMS:
        target = root / "bin" / name
        if name == "rediwm-clint-login":
            write(target, "#!/bin/sh\nexec /usr/bin/rediwm-native-session --xwayland-gl --seat-card \"$card\"\n")
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(shutil.which("true"), target)
            target.chmod(0o755)
    for name in stage_module.LIBS:
        target = root / "lib" / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(shutil.which("true"), target)
    for name in stage_module.REQUIRED:
        write(root / name)
    for cursor in stage_module.CURSORS:
        folder = root / "share/icons" / cursor / "cursors"
        write(folder / "left_ptr")
        (folder / "default").symlink_to("left_ptr")
    write(root / "share/rediwm/shell-integration/bash/rediterm.bash")
    write(root / "share/wayland-sessions" / stage_module.SESSION,
          "[Desktop Entry]\nExec=/usr/bin/rediwm-clint-login\nTryExec=/usr/bin/rediwm-clint-login\nDesktopNames=rediwm\n")

def invoke(*args, success):
    result = subprocess.run([sys.executable, "-B", str(SCRIPT), *(str(a) for a in args)],
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    assert (result.returncode == 0) == success, result.stdout
    return result.stdout

def archive_test(stage, work):
    if not shutil.which("bsdtar"):
        print("SKIP: archive receipt test requires bsdtar")
        return
    pin = "0123456789abcdef0123456789abcdef01234567"
    def create(name, extra=""):
        write(stage / ".PKGINFO",
              "pkgname = rediwm-clint-experimental\npkgver = 0.4.2.r1.01234567-1\n"
              "conflict = rediwm\nconflict = rediwm-git\ndepend = mesa\n" + extra)
        path = work / name
        with tarfile.open(path, "w") as package:
            package.add(stage / "usr", arcname="usr")
            package.add(stage / ".PKGINFO", arcname=".PKGINFO")
        return path
    okay = create("good.tar")
    assert "exact pin" in invoke("archive", okay, "--pin", pin, success=True)
    bad = create("bad.tar", "depend = wlroots0.20\n")
    assert "Classic runtime dependency" in invoke("archive", bad, "--pin", pin, success=False)

def checkout_guards(work):
    """Exercise the real sourced recipe with Git failures even with empty stdout."""
    recipe = SCRIPT.with_name("PKGBUILD.clint-only")
    pin = "0123456789abcdef0123456789abcdef01234567"
    source_dir = work / "source"
    (source_dir / "rediwm").mkdir(parents=True)
    shell = r'''
source "$1" || exit 98
srcdir=$2
git() {
    case "$1" in
        rev-parse) printf '%s' "$MOCK_HEAD"; return "$MOCK_HEAD_RC" ;;
        status) printf '%s' "$MOCK_STATUS"; return "$MOCK_STATUS_RC" ;;
        describe) printf '%s' "$MOCK_DESCRIBE"; return "$MOCK_DESCRIBE_RC" ;;
        *) return 99 ;;
    esac
}
zig() { echo UNEXPECTED_BUILD; return 99; }
mktemp() { echo UNEXPECTED_BUILD; return 99; }
python3() { echo UNEXPECTED_STAGE; return 99; }
"$3"
'''
    def run(function, directory=source_dir, success=False, **overrides):
        env = dict(os.environ, REDIWM_CLINT_SOURCE_PIN=pin, MOCK_HEAD=pin,
                   MOCK_HEAD_RC="0", MOCK_STATUS="", MOCK_STATUS_RC="0",
                   MOCK_DESCRIBE="v0.4.5-1-g01234567", MOCK_DESCRIBE_RC="0")
        env.update(overrides)
        result = subprocess.run(["bash", "-c", shell, "guard-test", str(recipe),
                                 str(directory), function], env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        assert (result.returncode == 0) == success, (function, overrides, result)
        assert "UNEXPECTED_" not in result.stdout, result.stdout
        return result.stdout

    run("prepare", success=True)
    run("prepare", MOCK_STATUS=" M build.zig\n")
    run("prepare", MOCK_STATUS_RC="1")
    run("prepare", MOCK_STATUS=" M build.zig\n", MOCK_STATUS_RC="1")
    # A command that prints the expected pin but exits nonzero is still a failure.
    for function in ("prepare", "build", "check", "package", "pkgver"):
        run(function, MOCK_HEAD_RC="1")
        run(function, MOCK_HEAD="f" * 40)
        run(function, directory=work / "missing")
    assert run("pkgver", success=True).strip() == "0.4.5.r1.01234567"
    run("pkgver", MOCK_DESCRIBE_RC="1")
    print("PASS: checkout and version guards reject failed Git commands, dirty source, wrong pin and wrong directory")

def main():
    with tempfile.TemporaryDirectory(prefix="clint-package-test.") as temp:
        work = Path(temp)
        checkout_guards(work)
        prefix = work / "fresh-prefix"
        destination = work / "pkgdir"
        destination.mkdir()
        fake_prefix(prefix)
        assert "program manifest" in invoke("verify", prefix, success=True)
        assert "private /usr staging" in invoke("stage", prefix, destination, success=True)
        assert (destination / "usr/bin/rediwm-clint-login").stat().st_mode & 0o111
        assert not (destination / "etc").exists() and not (destination / "usr/bin/rediwm").exists()
        assert (destination / "usr/share/icons/phinger-cursors-dark/cursors/default").is_symlink()
        assert "empty private staging directory" in invoke("stage", prefix, destination, success=False)

        stale = prefix / "bin/rediwm"
        write(stale)
        assert "Stale or missing program" in invoke("verify", prefix, success=False)
        stale.unlink()
        missing = prefix / "share/rediwm/wallpapers/wallpaper-gold.png"
        missing.unlink()
        assert "Missing data file" in invoke("verify", prefix, success=False)
        write(missing)
        leaked = prefix / "share/rediwm/wallpapers/escaping"
        leaked.symlink_to("../../../../outside")
        write(work / "outside")
        assert "Escaping symlink" in invoke("verify", prefix, success=False)
        leaked.unlink()
        write(prefix / "share/rediwm/wallpapers/rediwm-dm.service")
        assert "Forbidden payload" in invoke("verify", prefix, success=False)
        (prefix / "share/rediwm/wallpapers/rediwm-dm.service").unlink()

        # Real ELF dependency check, not a mocked readelf response.
        if shutil.which("cc"):
            libsrc, mainsrc = work / "lib.c", work / "main.c"
            write(libsrc, "int probe(void){return 0;}\n")
            write(mainsrc, "int probe(void); int main(void){return probe();}\n")
            subprocess.run(["cc", "-shared", "-fPIC", str(libsrc), "-o", str(work / "libwlroots-probe.so")], check=True)
            subprocess.run(["cc", str(mainsrc), "-L" + str(work), "-lwlroots-probe",
                            "-o", str(prefix / "bin/rediwm-msg")], check=True)
            assert "Classic ELF dependency" in invoke("verify", prefix, success=False)
            shutil.copy2(shutil.which("true"), prefix / "bin/rediwm-msg")
        else:
            print("SKIP: ELF dependency negative case requires cc")
        archive_test(destination, work)
    print("PASS: native package validator and staging entry point rejected stale Classic, missing data, escapes, DM files and bad ELF dependencies")

if __name__ == "__main__":
    main()
