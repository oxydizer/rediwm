#!/usr/bin/env python3
"""The IME re-activates for a focused text input that stayed enabled (#339).

wlroots only emits enable on a false->true transition, and leave does not
reset a text input's enabled state, so a client may re-enter with its input
already enabled and never produce a fresh transition. The relay must
re-derive activation for such an endpoint on focus changes instead of
waiting for an enable that never comes; without it every switch back to
such a window leaves the input method deactivated and typing stays dead
until the method's own trigger key restores its input context.

A second, related gap: an enable committed while the client is unfocused is
consumed without activation, so the relay must also recover it once that
client is focused again. When a client owns several enabled text-input
objects, recovery follows the most recently enabled one, like the
enable-signal path.
"""
import tempfile
from functools import partial
from pathlib import Path

from input_protocols import Peer, compile_client
from wlr_protocols import Session
from xwayland import wait_for

ALT, TAB = 56, 15
A_ID, B_ID = "rediwm.ime-a", "rediwm.ime-b"


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-ime-refocus-") as directory:
        tmp = Path(directory)
        compile_client(tmp)
        session = Session(tmp, config='[compositor]\nxwayland = false\n[keybinds]\n'
                                      '"alt+tab" = "focus_next"\n',
                          scale=__import__("os").environ.get("REDIWM_TEST_SCALE", "1"))
        peer = partial(Peer, tmp, session.env, session.children)
        ipc = session.ipc

        def ime_events(name):
            return sum(1 for line in ime.text().splitlines()
                       if line == name or line.startswith(name + " "))

        def focused_a():
            return (ipc.get_focused_window() or {}).get("app_id") == A_ID

        def commit_text(method, text):
            # Entering a field makes the client enable it and send its state,
            # each a new `done`. A commit for an older one is refused, as the
            # protocol requires, so wait until a full round adds none.
            def dones():
                return method.text().count("im-done ")

            def settled():
                before = dones()
                a.send("sync")  # the client reads the enter and answers it
                a.send("sync")  # the compositor has processed the answer
                method.send("sync")
                return dones() == before

            wait_for(settled, "the input method's state never settled")
            method.send(f"commit-text {text}")

        try:
            a = peer("a", A_ID)
            ime = peer("ime", "ime")
            ime.send("method")
            a.expect("text-enter\n")
            wait_for(lambda: ime_events("activate") == 1, "the IME did not activate for the enabled input")
            commit_text(ime, "first")
            a.expect("commit first\n")

            # A stays enabled across leaves from here on.
            a.send("sticky")
            b = peer("b", B_ID, "plain")  # an ordinary window: never enables
            a.expect("text-leave\n")
            wait_for(lambda: ime_events("deactivate") == 1, "focus loss did not deactivate the IME")

            # Focus returns through a real mouse click on the window: pointer
            # input takes the hit-test and focusSurface path a user's click
            # does. Move the other window aside so both stay exposed.
            ipc.action("move_window_to", {"id": session.window(B_ID)["id"], "x": 560, "y": 80})
            ipc.wait_for("window_geometry_settled", window_id=session.window(B_ID)["id"])
            box_a = session.window(A_ID)
            ipc.move_cursor(box_a["x"] + box_a["width"] // 2, box_a["y"] + box_a["height"] // 2)
            ipc.click()
            wait_for(focused_a, "the click did not focus the enabled input")
            wait_for(lambda: ime_events("activate") == 2,
                     lambda: "the IME was not re-activated for the focused enabled input: "
                             f"{ime.text()[-1200:]}")
            commit_text(ime, "refocused")
            a.expect("commit refocused\n")
            state = ipc.query("get_text_input")
            assert state["input_method"]["active"], state
            assert state["focused"]["window_id"] == session.window(A_ID)["id"], state
            print("PASS: a still-enabled text input regains the IME on refocus")

            # Alt+Tab to the ordinary window and back. The trigger release
            # accepts, the IME deactivates for b, and the tab back must
            # re-activate it without a fresh client transition.
            ipc.key(ALT, True)
            ipc.key_down_up(TAB)
            ipc.key(ALT, False)
            wait_for(lambda: (ipc.get_focused_window() or {}).get("app_id") == B_ID,
                     "Alt+Tab did not select the other window")
            wait_for(lambda: ime_events("deactivate") == 2, "the IME stayed active over the ordinary window")
            activations = ime_events("activate")
            ipc.key(ALT, True)
            ipc.key_down_up(TAB)
            ipc.key(ALT, False)
            wait_for(focused_a, "Alt+Tab did not return to the enabled input")
            wait_for(lambda: ime_events("activate") > activations,
                     lambda: "Alt+Tab back did not re-activate the IME: " f"{ime.text()[-1200:]}")
            commit_text(ime, "after-tab")
            a.expect("commit after-tab\n")
            print("PASS: Alt+Tab back re-activates the IME")

            # An enable committed while unfocused is consumed without
            # activation; focusing that window must still activate the IME,
            # and a rapid switch away must leave the edit with the window
            # that is focused when it arrives. The fixture prints its ack
            # after a roundtrip, so the compositor has already processed the
            # enable+commit when send() returns — no sleep needed.
            b.send("enable")
            activations = ime_events("activate")
            ipc.action("focus_window", {"id": session.window(B_ID)["id"]})
            ipc.action("focus_window", {"id": session.window(A_ID)["id"]})
            wait_for(focused_a, "the rapid switch did not settle on the enabled input")
            wait_for(lambda: ime_events("activate") > activations,
                     lambda: "a rapid switch through an enabled input did not re-activate: "
                             f"{ime.text()[-1200:]}")
            commit_text(ime, "rapid")
            a.expect("commit rapid\n")
            assert "commit rapid\n" not in b.text(), "the commit reached the window that lost the race"
            print("PASS: a rapid switch settles the IME on the focused window")

            # A method replacement re-derives activation for the focused,
            # still-enabled input without waiting for a client round-trip.
            ime.process.terminate()
            ime.process.wait(timeout=5)
            a.expect("text-leave\n")
            replacement = peer("ime2", "ime")
            replacement.send("method")
            wait_for(lambda: "activate" in replacement.text(),
                     lambda: "a reconnect did not re-activate the focused enabled input: "
                             f"{replacement.text()[-1200:]}")
            commit_text(replacement, "reconnected")
            a.expect("commit reconnected\n")
            print("PASS: a reconnecting input method re-activates the focused input")

            # A method may tear its own virtual keyboard down at any time
            # (Fcitx5 does on deactivate, after its echoed keys made that
            # keyboard the seat's). wlroots clears the seat keyboard then, so
            # focus changes must not be dropped until another key event
            # re-establishes one (#339). The destroy is processed before the
            # fixture prints its ack (roundtrip), so the focus change below
            # races nothing.
            replacement.send("layout-keyboard")
            replacement.send("layout-key")
            a.expect("app-key 20 1\n")
            replacement.send("layout-destroy")
            ipc.action("focus_window", {"id": session.window(B_ID)["id"]})
            wait_for(lambda: (ipc.get_focused_window() or {}).get("app_id") == B_ID,
                     "a focus change after the method's keyboard teardown was dropped")
            ipc.action("focus_window", {"id": session.window(A_ID)["id"]})
            wait_for(focused_a, "focus did not return after the method's keyboard teardown")
            commit_text(replacement, "after-teardown")
            a.expect("commit after-teardown\n")
            assert "commit after-teardown\n" not in b.text()
            print("PASS: focus changes survive an input method keyboard teardown")

            # A client with several enabled text-input objects: recovery
            # follows the most recently enabled one, like the enable-signal
            # path. Registration order is not activation order.
            a.send("create-second")
            a.expect("text2-enter\n")
            a.send("enable-second")
            wait_for(lambda: "surround second" in replacement.text(),
                     "the second enabled input did not take over the IME")
            acts = sum(1 for line in replacement.text().splitlines() if line == "activate")
            deacts = sum(1 for line in replacement.text().splitlines() if line == "deactivate")
            ipc.action("focus_window", {"id": session.window(B_ID)["id"]})
            wait_for(lambda: sum(1 for line in replacement.text().splitlines() if line == "deactivate") > deacts,
                     "focus away did not deactivate the second input")
            ipc.action("focus_window", {"id": session.window(A_ID)["id"]})
            wait_for(lambda: sum(1 for line in replacement.text().splitlines() if line == "activate") > acts,
                     lambda: "recovery did not re-activate the most recently enabled input: "
                             f"{replacement.text()[-1200:]}")
            state = ipc.query("get_text_input")
            assert state["focused"]["surrounding_bytes"] == len("second"), state
            commit_text(replacement, "second-field")
            a.expect("commit2 second-field\n")
            assert "commit second-field\n" not in a.text(), \
                "the commit reached the earlier-registered input instead"
            a.send("destroy-second")
            print("PASS: recovery follows the most recently enabled input of a client")
        except BaseException:
            for path in sorted(tmp.glob("*.log")):
                print(path.name, path.read_text(errors="replace")[-2500:])
            raise
        finally:
            session.close()
    print("PASS: IME focus re-derivation for enabled text inputs")


if __name__ == "__main__":
    run()
