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
client is focused again.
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

        try:
            a = peer("a", A_ID)
            ime = peer("ime", "ime")
            ime.send("method")
            a.expect("text-enter\n")
            wait_for(lambda: ime_events("activate") == 1, "the IME did not activate for the enabled input")
            ime.send("commit-text first")
            a.expect("commit first\n")

            # A stays enabled across leaves from here on.
            a.send("sticky")
            b = peer("b", B_ID, "plain")  # an ordinary window: never enables
            a.expect("text-leave\n")
            wait_for(lambda: ime_events("deactivate") == 1, "focus loss did not deactivate the IME")

            # Focus returns by mouse. The still-enabled input must activate again.
            ipc.action("focus_window", {"id": session.window(A_ID)["id"]})
            wait_for(lambda: ime_events("activate") == 2,
                     lambda: "the IME was not re-activated for the focused enabled input: "
                             f"{ime.text()[-1200:]}")
            ime.send("commit-text refocused")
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
            ime.send("commit-text after-tab")
            a.expect("commit after-tab\n")
            print("PASS: Alt+Tab back re-activates the IME")

            # An enable committed while unfocused is consumed without
            # activation; focusing that window must still activate the IME,
            # and a rapid switch away must leave the edit with the window
            # that is focused when it arrives.
            b.send("enable")
            activations = ime_events("activate")
            ipc.action("focus_window", {"id": session.window(B_ID)["id"]})
            ipc.action("focus_window", {"id": session.window(A_ID)["id"]})
            wait_for(focused_a, "the rapid switch did not settle on the enabled input")
            wait_for(lambda: ime_events("activate") > activations,
                     lambda: "a rapid switch through an enabled input did not re-activate: "
                             f"{ime.text()[-1200:]}")
            ime.send("commit-text rapid")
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
            replacement.send("commit-text reconnected")
            a.expect("commit reconnected\n")
            print("PASS: a reconnecting input method re-activates the focused input")

            # A method may tear its own virtual keyboard down at any time
            # (Fcitx5 does on deactivate, after its echoed keys made that
            # keyboard the seat's). wlroots clears the seat keyboard then, so
            # focus changes must not be dropped until another key event
            # re-establishes one (#339).
            replacement.send("layout-keyboard")
            replacement.send("layout-key")
            a.expect("app-key 20 1\n")
            replacement.send("layout-destroy")
            ipc.action("focus_window", {"id": session.window(B_ID)["id"]})
            wait_for(lambda: (ipc.get_focused_window() or {}).get("app_id") == B_ID,
                     "a focus change after the method's keyboard teardown was dropped")
            ipc.action("focus_window", {"id": session.window(A_ID)["id"]})
            wait_for(focused_a, "focus did not return after the method's keyboard teardown")
            replacement.send("commit-text after-teardown")
            a.expect("commit after-teardown\n")
            assert "commit after-teardown\n" not in b.text()
            print("PASS: focus changes survive an input method keyboard teardown")
        except BaseException:
            for path in sorted(tmp.glob("*.log")):
                print(path.name, path.read_text(errors="replace")[-2500:])
            raise
        finally:
            session.close()
    print("PASS: IME focus re-derivation for enabled text inputs")


if __name__ == "__main__":
    run()
