"""Only run against the noninstalled executable with link-time fake PAM."""
import select
import socket
import subprocess

from desktop_zoom import wait_for
from fixture_placement import place
from seat import Observer
from supervised import acknowledge
from wlr_protocols import compile_fixture


def exercise(root, launch, executable, parent, ipc, app, out):
    assert executable.name == "native-lock-fixture", executable
    defined = subprocess.check_output(["nm", "--defined-only", executable], text=True)
    symbols = {line.split()[-1] for line in defined.splitlines() if line.strip()}
    assert {"pam_start", "pam_authenticate", "pam_acct_mgmt", "pam_end",
            "rediwm_test_auth_scenario"} <= symbols, "requires link-time fake PAM"

    directory = root / "lock-clients"
    directory.mkdir()
    compile_fixture(directory)
    config = root / "native-lock.toml"

    def submit():
        for letter in "fixture-password":
            ipc.key_press("minus" if letter == "-" else letter)
        ipc.key_down_up(28)

    for scenario in (1, 2, 0):
        background = "f0e0cc" if scenario == 2 else "193857"
        config.write_text(f'[theme]\nlock_bg = "#{background}"\n[keybinds]\n"ctrl+alt+l" = "lock_screen"\n')
        with config.open("a") as settings:
            place(settings, "sample", 40, 40)
        reports, endpoint = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        with reports, endpoint:
            reports.settimeout(6)
            reports.sendall(b"lock")
            server = Observer(launch([executable], REDIWM_NATIVE_PARENT=parent, REDIWM_NESTED="1",
                                     REDIWM_SESSION_FD=str(endpoint.fileno()),
                                     REDIWM_CONFIG=str(config), REDIWM_TEST_AUTH_SCENARIO=str(scenario),
                                     pass_fds=(endpoint.fileno(),)))
            endpoint.close()
            assert reports.recv(32) == b"locked"
            child = acknowledge(server.process, reports)
            ipc.wait_for("window_mapped", app_id=app)
            window, = [item for item in ipc.get_windows() if item["app_id"] == app]
            identity = window["id"]
            ipc.wait_for("window_geometry_settled", window_id=identity)
            area = ipc.get_window_debug(identity)["client_box"]
            peer = Observer(launch([out / "client", "inset"], WAYLAND_DISPLAY=child))
            peer.expect("mapped")

            def visible():
                # The private client attaches a 4x3 red surface at (40,40).
                ipc.wait_for_frame()
                return ipc.sample_pixels(area["x"] + 40, area["y"] + 40)["pixels"] == [0xffff0000]

            def prompt_visible():
                ipc.wait_for_frame()
                return ipc.sample_pixels(area["x"] + 40, area["y"] + 40)["pixels"] == [int("ff" + background, 16)]

            wait_for(prompt_visible, "themed local lock background missing", timeout=4)
            assert not visible()
            ipc.key_down_up(28)  # empty submission
            ipc.key_down_up(30)
            ipc.key_down_up(1)  # Escape clears the pending field
            ipc.key_down_up(48)
            ipc.key_down_up(14)
            assert not select.select([reports, server.process.stdout], [], [], .1)[0]
            submit()
            if scenario:
                server.expect("rejected")
                assert not select.select([reports], [], [], .2)[0] and not visible()
            else:
                server.expect("accepted")
                assert reports.recv(32) == b"unlocked"
                wait_for(visible, "desktop did not return after PAM success")
                peer.expect("focus 0")
                ipc.key_down_up(32)
                peer.expect("key 32 0")
                assert [event.rsplit(" ", 1)[0] for event in peer.events if event.startswith("key ")] == ["key 32 1", "key 32 0"]
                # A configured shortcut must guard the same desktop again.
                ipc.key(29, True)
                ipc.key(56, True)
                ipc.key_down_up(38)
                ipc.key(56, False)
                ipc.key(29, False)
                assert reports.recv(32) == b"locked"
                peer.expect("blur")
                wait_for(prompt_visible, "application still shown after local lock")
                submit()
                server.expect("accepted")
                assert reports.recv(32) == b"unlocked"
                peer.expect("focus 0")
                wait_for(visible, "application missing after second unlock")

                def lock():
                    return Observer(launch([directory / "fixture", "lock"], WAYLAND_DISPLAY=child))

                locker = lock()
                assert reports.recv(32) == b"locked"
                locker.expect("locked")
                peer.expect("blur")
                locker.process.stdin.write("exit\n")
                locker.process.stdin.flush()
                assert locker.process.wait(timeout=5) == 0
                wait_for(lambda: ipc.sample_pixels(area["x"] + 40, area["y"] + 40)["pixels"] == [0xff000000],
                         "client death did not leave an opaque guard")
                ipc.key_down_up(1)  # First key hands recovery to the local prompt.
                wait_for(prompt_visible, "abandoned client did not switch to local recovery")
                refused = lock()
                refused.expect("finished")
                assert refused.process.wait(timeout=5) == 0
                assert not select.select([reports], [], [], .1)[0] and not visible()
                submit()
                server.expect("accepted")
                assert reports.recv(32) == b"unlocked"
                peer.expect("focus 0")
                wait_for(visible, "missing application after lock client recovery")
            peer.process.terminate()
            peer.process.wait(timeout=5)
            ipc.close_window(identity)
            assert server.process.wait(timeout=5) == 0
            assert reports.recv(32) == b""
    print("Native PAM fixture passed: startup lock, editing, rejection, account expiry, release, shortcut and client death")
