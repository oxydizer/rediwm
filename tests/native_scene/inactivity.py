"""Exercise seat idle deadlines with and without a mapped inhibitor."""
import select

from desktop import window_ids
from desktop_zoom import wait_for
from idle import build_client
from seat import Observer
from ui_driver import UIDriver


def exercise(root, launch, child, ipc, identity):
    directory = root / "idle"
    directory.mkdir()
    build_client(directory)
    ui = UIDriver(ipc)
    peer = Observer(launch([directory / "client"], WAYLAND_DISPLAY=child))
    peer.expect("ready")

    def command(action, reply):
        peer.process.stdin.write(action + "\n")
        peer.process.stdin.flush()
        peer.expect(reply)

    def quiet():
        assert not peer.pending and not select.select([peer.process.stdout], [], [], .35)[0], peer.events

    def toggle():
        active = wait_for(lambda: window_ids(ui, identity), "idle fixture missing from taskbar")
        chip, = active
        ui.client_click(identity, chip)

    command("watch 100", "watching")
    peer.expect("idled")
    quiet()
    ipc.key_down_up(30)
    peer.expect("resumed")
    command("inhibit", "inhibited")
    quiet()
    command("watch-input 100", "watching")
    peer.expect("idled")
    ipc.key_down_up(48)
    peer.expect("resumed")
    command("watch 100", "watching")
    quiet()
    # A second client adds a fully opaque cover. The inhibited surface
    # remains mapped, so visibility must follow what can actually be seen.
    from fifo import build_client as build_fifo
    folder = root / "idle-cover"
    folder.mkdir()
    build_fifo(folder)
    cover = Observer(launch([folder / "client"], WAYLAND_DISPLAY=child))
    cover.expect("done")
    quiet()
    for action, expected in (("cover", "idled"), ("uncover", "resumed")):
        cover.process.stdin.write(action + "\n")
        cover.process.stdin.flush()
        cover.expect("done")
        peer.expect(expected)
    cover.process.stdin.close()
    assert cover.process.wait(timeout=5) == 0
    wait_for(lambda: len(window_ids(ui, identity)) == 1, "cover stayed in the taskbar")
    quiet()
    toggle()  # Minimize the only inhibiting window.
    peer.expect("idled")
    toggle()
    peer.expect("resumed")
    quiet()
    command("uninhibit", "uninhibited")
    peer.expect("idled")
    command("unwatch", "unwatched")
    ipc.key_down_up(46)
    quiet()
    command("watch 0", "watching")
    peer.expect("idled")
    command("inhibit", "inhibited")
    peer.expect("resumed")
    quiet()
    peer.process.stdin.write("quit\n")
    peer.process.stdin.flush()
    assert peer.process.wait(timeout=5) == 0
    print("Native idle passed: deadlines, resume, input-only watch, inhibition and window visibility")
