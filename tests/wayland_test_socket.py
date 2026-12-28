"""Discover the display socket of an explicitly supplied test runtime.

Classic and the isolated Clint fixture use different socket names. A test
may also run a Classic parent while testing Clint, so discover the socket
in the supplied directory rather than guessing from a global backend flag.
Never consult the host's WAYLAND_DISPLAY or XDG_RUNTIME_DIR.
"""
from pathlib import Path
import re
import stat
import time


def find_wayland_socket(runtime):
    """Return the unique real test Wayland socket, or None before it exists."""
    runtime = Path(runtime)
    matches = []
    for path in runtime.glob("wayland-*"):
        if re.fullmatch(r"wayland-[0-9]+", path.name):
            matches.append(path)
    # This is the exact name assigned by native_scene/ipc_suite.py.
    matches.append(runtime / "native-ipc-suite")
    sockets = []
    for path in matches:
        try:
            if stat.S_ISSOCK(path.lstat().st_mode):
                sockets.append(path)
        except FileNotFoundError:
            # A compositor may remove the socket during teardown.
            continue
    if len(sockets) > 1:
        raise AssertionError(f"Multiple Wayland sockets in test runtime {runtime}: "
                             + ", ".join(sorted(path.name for path in sockets)))
    return sockets[0] if sockets else None


def find_wayland_display_name(runtime):
    """Nonblocking discovery for an existing caller's readiness loop."""
    path = find_wayland_socket(runtime)
    return path.name if path is not None else None


def wayland_socket(runtime, timeout=15):
    """Wait for a real socket in the explicitly selected test runtime."""
    deadline = time.monotonic() + timeout
    while True:
        path = find_wayland_socket(runtime)
        if path is not None:
            return path
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise AssertionError(f"Wayland socket did not appear in {runtime}")
        time.sleep(min(0.03, remaining))


def wayland_display_name(runtime, timeout=15):
    return wayland_socket(runtime, timeout).name
