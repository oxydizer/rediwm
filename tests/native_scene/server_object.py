"""Build only the server replay with its recorded C collaborators."""

from pathlib import Path
import subprocess
import sys
import tempfile


# The real layout and chip code imports these files for Zig helpers.
# Keep those helpers, but leave these C names to server.zig. In particular
# the surface request table must point at the recording callbacks.
collaborators = {
    "native_output_geometry.zig": ("output_intersections", "output_pixels", "output_blit"),
    "native_decoration.zig": ("init_decorations",),
    "native_shell_windows.zig": ("desktop_windows_changed",),
    "native_window.zig": ("window_bounds", "window_configure", "window_geometry",
                          "window_ack", "window_requests", "window_auto_place"),
}


def build(command):
    src = Path(__file__).resolve().parents[2] / "src"
    fixture = Path(__file__).with_name("server.zig").read_text()
    with tempfile.TemporaryDirectory(prefix="server-replay-") as directory:
        root = Path(directory)
        for path in src.iterdir():
            target = root / path.name
            if path.name == "native_server.zig":
                target.write_bytes(path.read_bytes())
                continue
            if path.name not in collaborators:
                target.symlink_to(path)
                continue
            source = path.read_text()
            for name in collaborators[path.name]:
                original = f"const {name}" if name == "window_requests" else f"fn {name}("
                if "export " + original not in fixture or source.count("export " + original) != 1:
                    raise RuntimeError(f"server replay collaborator changed: {name}")
                source = source.replace("pub export " + original, "export " + original)
                source = source.replace("export " + original, "pub " + original)
            target.write_text(source)
        arg = command.index("-Mroot=../native_server.zig")
        command[arg] = f"-Mroot={root / 'native_server.zig'}"
        subprocess.run(command, check=True)


if __name__ == "__main__":
    build(sys.argv[1:])
