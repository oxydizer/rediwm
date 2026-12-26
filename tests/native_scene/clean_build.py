"""Build and exercise native targets in an empty Arch Linux user namespace.

Read installed package manifests to assemble an allowlist. This never
installs packages or exposes the current desktop or its runtime directory.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HEADERS = """glibc linux-api-headers wayland pixman libffi libglvnd libdrm mesa seatd libinput systemd-libs
wayland-protocols cairo fontconfig freetype2 glib2 glib2-devel gdk-pixbuf2
harfbuzz libjpeg-turbo libpng librsvg libwebp libxkbcommon libx11 xorgproto
giflib libtiff lcms2 libpulse libpipewire
zlib libxcb libxau pam vulkan-headers ffmpeg libva pango poppler-glib poppler readline libarchive fribidi""".split()
TOOLS = """cc gcc as ld ar ranlib zig python3 bash sh make pkg-config
wayland-scanner wayland-info mkdir rm readelf env patch fc-cache""".split()
LIBRARIES = """wayland-client wayland-server pixman-1 EGL GLESv2 drm gbm seat input udev rsvg-2
gdk_pixbuf-2.0 cairo xkbcommon fontconfig harfbuzz freetype jpeg png16 webp gif tiff lcms2 pulse pipewire-0.3
gio-2.0 gobject-2.0 glib-2.0 xcb xcb-composite xcb-xfixes Xau archive avformat avcodec avutil swscale swresample
va va-drm pam vulkan poppler-glib readline pango-1.0 pangocairo-1.0""".split()
TOOLCHAIN = """lib/zig lib/gcc lib/gconv lib/python3.* share/wayland-protocols share/wayland
share/fonts share/fontconfig share/poppler share/xkeyboard-config-* share/X11/locale lib/glib-2.0 lib/*.o lib/libc_nonshared.a lib/libc.so lib/libm.so
lib/libmvec.so* lib/libpthread.a lib/libdl.a lib/libutil.a lib/libresolv.so*
lib/libanl.a lib/librt.a lib/libgcc_s.so lib/libgcc_s.so.1 lib/libpthread.so.0
lib/libunwind.so*""".split()


def output(*args):
    return subprocess.check_output(args, text=True, env={"PATH": "/usr/bin", "LC_ALL": "C"})


def sandbox(temp, package=None):
    command = ["bwrap", "--unshare-all", "--die-with-parent", "--clearenv",
               "--setenv", "PATH", "/usr/bin", "--setenv", "HOME", "/tmp",
               "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--tmpfs", "/build",
               "--dir", "/var/cache/fontconfig",
               "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64",
               "--symlink", "lib", "/usr/lib64", "--symlink", "usr/bin", "/bin"]

    def bind(path, destination=None):
        command.extend(["--ro-bind", str(path), str(destination or path)])

    headers = [path for path in output("pacman", "-Qlq", *HEADERS).splitlines()
               if path.startswith("/usr/include/") and not path.endswith("/")]
    subprocess.run(["cp", "-a", "--parents", *headers, temp], check=True)
    bind(temp / "usr/include", "/usr/include")
    for part in ("usr/lib/pkgconfig", "usr/share/pkgconfig"):
        shutil.copytree("/" + part, temp / part, symlinks=True, ignore=shutil.ignore_patterns("*wlroots*"))
        bind(temp / part, "/" + part)
    for pattern in TOOLCHAIN:
        for path in Path("/usr").glob(pattern):
            bind(path)
    bind("/etc/fonts")

    tools = [f"/usr/bin/{name}" for name in TOOLS]
    libraries = [f"/usr/lib/lib{name}.so" for name in LIBRARIES]
    for path in tools + libraries:
        bind(path)
    helpers = [path for pattern in ("gcc/*/*/cc1", "gcc/*/*/collect2", "gcc/*/*/liblto_plugin.so",
                                     "python3.*/lib-dynload/*.so", "python3.*/site-packages/PIL/*.so")
               for path in Path("/usr/lib").glob(pattern)]
    if package is None:
        # Select the actual compiler even when /usr/bin/rustc is a rustup shim.
        # Only the locked SVG sources enter the namespace, never the user's
        # Cargo home, its credentials, or any previously compiled artifacts.
        sysroot = Path(subprocess.check_output(["rustc", "--print", "sysroot"], text=True).strip())
        for tool in ("cargo", "rustc"):
            binary = sysroot / "bin" / tool
            bind(binary, "/usr/bin/" + tool)
            tools.append(str(binary))
        bind(sysroot / "lib/rustlib", "/usr/lib/rustlib")
        vendor = temp / "vendor"
        subprocess.run(["cargo", "vendor", "--offline", "--locked", "--quiet", "--manifest-path",
                        ROOT / "src/svg/Cargo.toml", vendor], check=True, stdout=subprocess.DEVNULL)
        bind(vendor, "/vendor")
        config = temp / "config.toml"
        config.write_text('[source.crates-io]\nreplace-with = "vendor"\n[source.vendor]\ndirectory = "/vendor"\n')
        bind(config, "/build/.cargo/config.toml")
        command.extend(["--setenv", "CARGO_NET_OFFLINE", "true"])
    dependencies = output("ldd", *tools, *libraries, *helpers)
    for path in sorted(set(re.findall(r"(/[^\s]+) \(0x", dependencies))):
        if "wlroots" in path.lower():
            raise RuntimeError(f"Toolchain unexpectedly depends on {path}")
        if package is None and Path(os.path.normpath(path)).parent == sysroot / "lib":
            bind(os.path.normpath(path), "/usr/lib/" + Path(path).name)
            continue
        if path.startswith("/lib"):
            path = "/usr" + path
        bind(path.replace("/usr/lib64/", "/usr/lib/"))
    for path in libraries:
        soname = re.search(r"SONAME.*\[(.*)\]", output("readelf", "-d", path))
        if soname:
            bind(path, "/usr/lib/" + soname[1])

    # No previous Zig cache, generated headers or built executables.
    for name in ("src", "build", "build.zig", "build.zig.zon", "zig-pkg", "data", "tools",
                 "protocol", "assets", "po", "third_party", "tests"):
        bind(ROOT / name, "/build/" + name)
    args = ["--chdir", "/build", "python3", "tests/native_scene/clean_build.py", "--inside"]
    if package:
        bind(package, str(PREFIX))
        args.append("--package")
    return command + args


def verify(package=False):
    for pattern in ("lib/libwlroots*", "include/wlroots*", "include/wlr", "*/pkgconfig/*wlroots*"):
        if any(Path("/usr").glob(pattern)):
            raise RuntimeError(f"Unexpected wlroots path matching {pattern}")
    if subprocess.run(["pkg-config", "--exists", "wlroots-0.20"]).returncode == 0:
        raise RuntimeError("Found wlroots through pkg-config")
    if package:
        # Sandboxed PDF has no writable font cache. Supply the same
        # system cache generated when fonts are installed on Arch.
        subprocess.run(["fc-cache", "--system-only"], check=True)
        verify_suite(PREFIX)
        subprocess.run(["make", "-C", "tests/native_scene", "smoke"], check=True)
        for entry in ([], ["--session", "--launchers"]):
            subprocess.run(["python3", "tests/native_scene/smoke.py", "zig-out/native-scene", "--nested",
                            "--desktop", PREFIX / "bin/rediwm-native-desktop", "--bundled", *entry], check=True)
        # Exercise input and a saved file with the actual archive binaries.
        # The isolated namespace has no DRM nodes or physical input devices.
        subprocess.run(["python3", "tests/native_scene/kms.py", "--editor",
                        PREFIX / "bin/rediwm-editor", PREFIX / "bin/rediwm-native-desktop"], check=True)
        return
    subprocess.run(["make", "-C", "tests/native_scene", "apps-build"], check=True)
    subprocess.run(["make", "-C", "tests/native_scene", "desktop"], check=True)
    subprocess.run(["python3", "tests/native_scene/smoke.py", "zig-out/native-scene", "--nested",
                    "--desktop", "zig-out/native-suite/bin/rediwm-native-desktop", "--bundled"], check=True)
    subprocess.run(["make", "-C", "tests/native_scene", "renderer=gles",
                    "out=../../zig-out/native-gles", "nested"], check=True)
    subprocess.run(["make", "-C", "tests/native_scene", "kms",
                    "editor=../../zig-out/native-suite/bin/rediwm-editor"], check=True)
    subprocess.run(["make", "-C", "tests/native_scene", "xwayland-build"], check=True)
    subprocess.run(["make", "-C", "tests/native_scene", "auth-build"], check=True)
    subprocess.run(["make", "-C", "tests/native_scene", "vulkan-build"], check=True)
    subprocess.run(["python3", "tests/native_scene/smoke.py", "zig-out/native-vulkan", "--nested",
                    "--desktop", "zig-out/native-desktop-vulkan/bin/rediwm-native-desktop"], check=True)
    verify_suite(Path("zig-out/native-suite"))
    for renderer, directory in (("pixman", "native-scene"), ("gles", "native-gles"), ("vulkan", "native-vulkan")):
        programs = [f"{directory}/rediwm-native-headless", f"{directory}/rediwm-native-nested",
                    f"native-desktop-{renderer}/bin/rediwm-native-desktop",
                    f"native-kms-{renderer}/bin/rediwm-native-desktop"]
        if renderer != "vulkan":
            programs.extend([f"native-auth-{renderer}/bin/rediwm-native-desktop",
                             f"native-auth-{renderer}/bin/rediwm-native-session",
                             f"native-x11-{renderer}/bin/rediwm-native-desktop",
                             f"native-x11-{renderer}/bin/rediwm-native-session"])
        for binary in programs:
            artifact = Path("zig-out") / binary
            verify_dependencies(artifact, interpreter(artifact))


def verify_suite(suite):
    assert (suite / "install-prefix").read_text().strip() == str(suite.resolve())
    programs = (suite / "programs").read_text().splitlines()
    assert programs == sorted(item.name for item in (suite / "bin").iterdir()), programs
    assert "rediwm" not in programs and "rediwm-session" not in programs, programs
    for entry in (suite / "share/applications").glob("*.desktop"):
        executable, = [line[5:].split()[0] for line in entry.read_text().splitlines() if line.startswith("Exec=")]
        assert Path(executable).parent == (suite / "bin").resolve() and Path(executable).is_file(), entry
    loader = interpreter(suite / "bin/rediwm-native-desktop")
    for artifact in sorted(suite.rglob("*")):
        if artifact.is_file():
            with artifact.open("rb") as stream:
                if stream.read(4) == b"\x7fELF":
                    verify_dependencies(artifact, loader)


def interpreter(artifact):
    headers = output("readelf", "-lW", artifact)
    loader = re.search(r"Requesting program interpreter: (/[^\]]+)\]", headers)
    if not loader:
        raise RuntimeError(f"No ELF loader for {artifact}")
    return loader[1]


def verify_dependencies(artifact, loader):
    linked = output(loader, "--list", artifact)
    if "wlroots" in linked.lower() or "not found" in linked:
        raise RuntimeError(linked)
    print(f"Verified dynamic dependencies for {artifact}")


PREFIX = Path("/usr/lib/rediwm-native")


def unpack(archive, temp):
    # This is for locally built preview archives. Inspect the package
    # manager's dependency graph independently of the ELF checks.
    metadata = output("bsdtar", "-xOf", archive, ".PKGINFO")
    assert "pkgname = rediwm-native-preview" in metadata.splitlines()
    packages = set()
    for dependency in re.findall(r"^depend = ([^<>=\s]+)", metadata, re.MULTILINE):
        packages.update(output("pactree", "-u", dependency).splitlines())
    assert packages and not any("wlroots" in item.lower() for item in packages), sorted(packages)
    print(f"Verified {len(packages)} required packages in the local Arch dependency closure", flush=True)
    for name in output("bsdtar", "-tf", archive).splitlines():
        if name.endswith("/") or name in (".PKGINFO", ".BUILDINFO", ".MTREE"):
            continue
        assert ".." not in Path(name).parts and name.startswith(
            ("usr/lib/rediwm-native/", "usr/share/licenses/rediwm-native-preview/")), name
    subprocess.run(["bsdtar", "-xf", archive, "-C", temp, "usr/lib/rediwm-native"], check=True)
    return temp / PREFIX.relative_to("/")


if __name__ == "__main__":
    os.umask(0o077)
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("--inside", action="store_true")
    parser.add_argument("--package", action="store_true")
    parser.add_argument("--archive", type=Path)
    args = parser.parse_args()
    if args.inside:
        verify(args.package)
    else:
        with tempfile.TemporaryDirectory() as directory:
            temp = Path(directory)
            package = unpack(args.archive.resolve(strict=True), temp) if args.archive else None
            raise SystemExit(subprocess.run(sandbox(temp, package)).returncode)
