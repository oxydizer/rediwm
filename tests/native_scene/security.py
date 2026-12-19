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

    lock = "ext_session_lock_manager_v1"
    assert {manager, windows, lock} <= registry(child)
    private, untrusted = context("private.sock", "org.example.Client")
    allowed, trusted = context("allowed.sock", "org.example.List")
    restricted = registry(private)
    assert {"wl_compositor", "wl_shm", "xdg_wm_base", "wl_seat"} <= restricted
    assert not {manager, windows, lock} & restricted, restricted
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
    target.expect("configure")  # Finish the activation configure before unmapping.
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
    target.expect("configure")
    assert mapping() != original
    for peer in [target, *observers]:
        peer.process.terminate()
        peer.process.wait(timeout=5)
    print("Native security contexts passed: scoped registry visibility, peer lifetime and remap identity")


def exercise_lock(root, launch, child, out, ipc, identity, reports):
    from desktop_zoom import wait_for
    import select
    fixture = root / "registry/fixture"
    ipc.wait_for("window_geometry_settled", window_id=identity)
    box = ipc.get_window_debug(identity)["client_box"]
    client = Observer(launch([out / "client", "inset"], WAYLAND_DISPLAY=child))
    client.expect("mapped")
    ipc.key_down_up(48)
    client.expect("key 48 0")

    def lock():
        return Observer(launch([fixture, "lock"], WAYLAND_DISPLAY=child))

    def covered(color):
        # Include the underlying SHM client's first pixel, the center and
        # the far corner of the live parent content area.
        ipc.wait_for_frame()
        return all(ipc.sample_pixels(box["x"] + x, box["y"] + y)["pixels"] == [color]
                   for x, y in ((40, 40), (box["width"] // 2, box["height"] // 2),
                                (box["width"] - 1, box["height"] - 1)))

    first = lock()
    assert reports.recv(32) == b"locked"
    first.expect("locked")
    client.expect("blur")
    wait_for(lambda: covered(0xff203040), "lock surface did not cover the client and desktop")
    refused = lock()
    refused.expect("finished")
    assert refused.process.wait(timeout=5) == 0
    ipc.key_down_up(30)
    first.process.stdin.write("exit\n")
    first.process.stdin.flush()
    assert first.process.wait(timeout=5) == 0
    wait_for(lambda: covered(0xff000000), "abandoned lock exposed application pixels")
    assert not select.select([reports], [], [], .1)[0], "client death changed supervisor lock state"
    ipc.key_down_up(46)
    replacement = lock()
    replacement.expect("locked")
    wait_for(lambda: covered(0xff203040), "replacement did not cover the abandoned lock")
    replacement.process.stdin.write("unlock\n")
    replacement.process.stdin.flush()
    replacement.expect("unlocked")
    assert reports.recv(32) == b"unlocked"
    assert replacement.process.wait(timeout=5) == 0
    client.expect("focus 0")
    ipc.key_down_up(32)
    client.expect("key 32 0")
    assert not any(line.startswith(("key 30 ", "key 46 ")) for line in client.events), client.events
    client.process.terminate()
    client.process.wait(timeout=5)
    print("Native client lock passed: coverage, input isolation, competing client, death and recovery")
