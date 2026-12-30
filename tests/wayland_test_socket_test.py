"""Exercise shared test socket discovery with real Unix sockets, no compositor."""
import os
from pathlib import Path
import socket
import stat
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from wayland_test_socket import (
    find_wayland_socket, find_wayland_display_name,
    wayland_socket, wayland_display_name,
)


class DiscoveryTest(unittest.TestCase):
    def setUp(self):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM):
                pass
        except PermissionError as error:
            self.skipTest(f"Unix socket creation unavailable: {error}")
        self.directory = tempfile.TemporaryDirectory(prefix="rw-socket-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)

    def bind(self, path):
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(server.close)
        server.bind(str(path))
        server.listen(1)
        return server

    def test_classic_and_native_independent_of_global_backend(self):
        classic = self.root / "classic"
        native = self.root / "native"
        classic.mkdir()
        native.mkdir()
        self.bind(classic / "wayland-1")
        self.bind(native / "native-ipc-suite")
        for backend in ("classic", "clint"):
            with patch.dict(os.environ, {"REDIWM_TEST_BACKEND": backend}):
                self.assertEqual(wayland_display_name(classic), "wayland-1")
                self.assertEqual(wayland_display_name(native), "native-ipc-suite")
                self.assertEqual(wayland_socket(classic), classic / "wayland-1")

    def test_regular_lock_and_symlink_are_not_socket(self):
        elsewhere = self.root / "other"
        elsewhere.mkdir()
        self.bind(elsewhere / "wayland-2")
        (self.root / "wayland-1.lock").touch()
        (self.root / "wayland-2").symlink_to(elsewhere / "wayland-2")
        (self.root / "native-ipc-suite").touch()
        self.bind(self.root / "some-other-service")
        self.assertIsNone(find_wayland_socket(self.root))
        self.assertIsNone(find_wayland_display_name(self.root))
        with patch.dict(os.environ, {"WAYLAND_DISPLAY": "wayland-2",
                                     "XDG_RUNTIME_DIR": str(elsewhere)}):
            with self.assertRaisesRegex(AssertionError, "Wayland socket did not appear"):
                wayland_display_name(self.root, timeout=0)

    def test_ambiguous_runtime_is_rejected(self):
        self.bind(self.root / "wayland-1")
        self.bind(self.root / "native-ipc-suite")
        with self.assertRaisesRegex(AssertionError, "Multiple Wayland sockets"):
            find_wayland_socket(self.root)

    def test_wait_finds_late_socket_without_lock_file(self):
        (self.root / "wayland-1.lock").touch()
        ready = threading.Event()
        def publish():
            time.sleep(0.04)
            self.bind(self.root / "wayland-1")
            ready.set()
        thread = threading.Thread(target=publish)
        thread.start()
        try:
            self.assertEqual(wayland_display_name(self.root, timeout=2), "wayland-1")
            self.assertTrue(ready.wait(2))
        finally:
            thread.join()


class DiscoveryLogicTest(unittest.TestCase):
    """Exercise selection and rejection even in a socket-restricted sandbox."""
    def test_mocked_socket_metadata(self):
        with tempfile.TemporaryDirectory(prefix="rw-socket-meta-") as directory:
            root = Path(directory)
            classic = root / "wayland-1"
            native = root / "native-ipc-suite"
            classic.touch()
            native.touch()
            (root / "wayland-2.lock").touch()
            present = {classic}
            original = Path.lstat
            class SocketStat:
                st_mode = stat.S_IFSOCK
            def metadata(path):
                return SocketStat() if path in present else original(path)
            with patch.object(Path, "lstat", metadata):
                self.assertEqual(find_wayland_socket(root), classic)
                present.clear()
                self.assertIsNone(find_wayland_socket(root))
                present.add(native)
                self.assertEqual(wayland_display_name(root), "native-ipc-suite")
                present.add(classic)
                with self.assertRaisesRegex(AssertionError, "Multiple Wayland sockets"):
                    find_wayland_socket(root)


if __name__ == "__main__":
    unittest.main()
