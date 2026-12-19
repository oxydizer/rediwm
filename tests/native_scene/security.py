"""Connect real clients through private wp_security_context listeners."""
import os
from pathlib import Path
import subprocess

from seat import Observer
from security_context import dump_registry
from wlr_protocols import compile_fixture


def exercise(root, launch, child, out):
    directory = root / "registry"
    directory.mkdir()
    compile_fixture(directory)
    fixture = directory / "fixture"
    listener = directory / "list"
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter", f"-I{out}",
                    Path(__file__).with_name("foreign.c"), out / "ext-foreign-list.c",
                    "-lwayland-client", "-o", listener], check=True)
    manager = "wp_security_context_manager_v1"
    windows = "ext_foreign_toplevel_list_v1"

    def registry(display):
        return dump_registry(fixture, dict(PATH=os.environ["PATH"], XDG_RUNTIME_DIR=str(root),
                                           HOME=str(root), WAYLAND_DISPLAY=display))

    def context(name, app):
        path = str(root / name)
        creator = Observer(launch([fixture, "security-context", path, "org.rediwm.test", app],
                                  WAYLAND_DISPLAY=child))
        creator.expect("listening")
        return path, creator.process

    assert {manager, windows} <= registry(child)
    private, untrusted = context("private.sock", "org.example.Client")
    allowed, trusted = context("allowed.sock", "org.example.List")
    restricted = registry(private)
    assert {"wl_compositor", "wl_shm", "xdg_wm_base", "wl_seat"} <= restricted
    assert not {manager, windows} & restricted, restricted
    assert registry(allowed) - restricted == {windows}
    observers = [Observer(launch([listener], WAYLAND_DISPLAY=name)) for name in (child, allowed)]
    for observer in observers:
        observer.expect("watching")

    target = Observer(launch([directory / "client", "--app-id", "native.test", "--title", "Test window"],
                             REDIWM_TEST_COMMANDS="1", WAYLAND_DISPLAY=private))
    target.expect("configure")

    def mapping():
        messages = [watcher.expect("mapped native.test") for watcher in observers]
        assert messages[0] == messages[1], messages
        return messages[0].split()[2]

    original = mapping()
    # Destroy both listening contexts. Existing client identities and
    # handles must survive closing the applications' connection brokers.
    for broker in (untrusted, trusted):
        broker.stdin.write("exit\n")
        broker.stdin.flush()
        assert broker.wait(timeout=5) == 0
    target.process.stdin.write("unmap\n")
    target.process.stdin.flush()
    for observer in observers:
        observer.expect("closed " + original)
    target.process.stdin.write("remap\n")
    target.process.stdin.flush()
    assert mapping() != original
    for peer in [target, *observers]:
        peer.process.terminate()
        peer.process.wait(timeout=5)
    print("Native security contexts passed: scoped registry visibility, peer lifetime and remap identity")
