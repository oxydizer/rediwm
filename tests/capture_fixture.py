"""Build the ext-image-copy client with its independent dma-buf readback."""
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent


def build_client(tmp, *, shm_only=False):
    protocols = Path(subprocess.check_output(
        ["pkg-config", "--variable=pkgdatadir", "wayland-protocols"], text=True).strip())
    sources = []
    for name, path in (
        ("xdg-shell", "stable/xdg-shell/xdg-shell.xml"),
        ("viewporter", "stable/viewporter/viewporter.xml"),
        ("single-pixel-buffer", "staging/single-pixel-buffer/single-pixel-buffer-v1.xml"),
        ("linux-dmabuf-v1", "stable/linux-dmabuf/linux-dmabuf-v1.xml"),
        ("ext-image-copy-capture-v1", "staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml"),
        ("ext-image-capture-source-v1", "staging/ext-image-capture-source/ext-image-capture-source-v1.xml"),
        # Stage 3: the client binds this directly to discover its own
        # toplevel handle and request a per-window capture source through
        # ext-image-capture-source-v1's foreign-toplevel manager.
        ("ext-foreign-toplevel-list-v1", "staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml"),
        ("xdg-decoration", "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml"),
    ):
        for mode, suffix in (("client-header", "client-protocol.h"), ("private-code", "protocol.c")):
            subprocess.run(["wayland-scanner", mode, str(protocols / path),
                            str(tmp / f"{name}-{suffix}")], check=True)
        sources.append(str(tmp / f"{name}-protocol.c"))
    readback_flags = ["-DCAPTURE_SHM_ONLY"] if shm_only else [
        "-lgbm", *subprocess.check_output(
            ["pkg-config", "--cflags", "--libs", "wlroots-0.20"], text=True).split()]
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", f"-I{tmp}",
                    str(ROOT / "tests/capture_client.c"), *sources,
                    "-lwayland-client", *readback_flags, "-o", str(tmp / "client")], check=True)
