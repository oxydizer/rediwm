#!/usr/bin/env python3
"""Input methods in the fields the compositor draws itself.

The start menu's search and Settings have no wl_surface, so the relay derives
their endpoint from the panel that has the keyboard. The window behind the
start menu keeps its text input entered and enabled the whole time: it must
not hear from the method while the menu is up, and must get it back after.
"""
import os
import tempfile
from functools import partial
from pathlib import Path

from input_protocols import Peer, compile_client
from wlr_protocols import Session
from xwayland import wait_for

APP_ID = "rediwm.shell-ime"
KEY_A, KEY_BACKSPACE, KEY_LEFTMETA = 30, 14, 125


def run(scale):
    with tempfile.TemporaryDirectory(prefix="rediwm-shell-ime-") as directory:
        tmp = Path(directory)
        compile_client(tmp)
        session = Session(tmp, config='[compositor]\nxwayland = false\n', scale=scale)
        ipc = session.ipc
        peer = partial(Peer, tmp, session.env, session.children)

        def text_input():
            return ipc.query("get_text_input")

        def search_text():
            menu = ipc.get_shell_state()["start_menu"]
            return (menu or {}).get("search_text") or ""

        def wait_field(name):
            wait_for(lambda: text_input()["shell_field"] == name,
                     lambda: f"expected shell field {name}: {text_input()}")

        def focused_field():
            fields = [w for w in ipc.get_widget_tree("control_center")["widgets"]
                      if w.get("semantic_id") == "text_input" and w.get("is_focused")]
            return fields[0] if fields else None

        def click_search():
            # The menu has its own dispatcher, so `is_focused` is Settings only.
            box = next(w["global_box"] for w in ipc.get_widget_tree("start_menu")["widgets"]
                       if w.get("semantic_id") == "text_input")
            ipc.click_at(box["x"] + box["width"] // 2, box["y"] + box["height"] // 2)

        try:
            app = peer("app", APP_ID)
            ime = peer("ime", "ime")
            ime.send("method")
            app.expect("text-enter\n")
            ime.send("grab")
            ime.expect("grab-keymap\n")
            ime.send("commit-text before")
            app.expect("commit before\n")
            leaves = app.text().count("text-leave\n")

            # A half-typed composition in the window ends as the menu opens.
            ime.send("preedit-text zhong")
            app.expect("preedit zhong")
            ipc.open_start_menu()
            wait_field("start_menu")
            wait_for(lambda: app.text().rstrip().split("preedit ")[-1].startswith(" 0 0"),
                     lambda: f"the window kept its composition: {app.text()[-600:]}")

            # The method takes the key; nothing is typed until it commits.
            ipc.key_down_up(KEY_A)
            ime.expect(f"grab-key {KEY_A} 1\n")
            ime.expect(f"grab-key {KEY_A} 0\n")
            ime.send("preedit-text weixin")
            assert search_text() == "", f"composing changed the query: {search_text()!r}"
            ime.send("commit-text 微信")
            wait_for(lambda: search_text() == "微信", lambda: f"commit missed the search: {search_text()!r}")
            ime.send("stale")
            ime.send("sync")
            assert search_text() == "微信", f"a stale reply was applied: {search_text()!r}"
            assert "commit 微信\n" not in app.text(), "the window behind received the menu's text"

            # Keys the method passes back edit the field once.
            ime.send("forward")
            ipc.key_down_up(KEY_BACKSPACE)
            wait_for(lambda: search_text() == "微", lambda: f"Backspace: {search_text()!r}")
            ipc.key_down_up(KEY_A)
            wait_for(lambda: search_text() == "微a", lambda: f"passed-back key: {search_text()!r}")

            # Composing over a selection edits nothing until it commits.
            click_search()
            click_search()  # a double click selects the word
            ime.send("preedit-text huan")
            ime.send("sync")
            assert search_text() == "微a", f"composing deleted the selection: {search_text()!r}"
            ime.send("preedit-text ")
            ime.send("sync")
            assert search_text() == "微a", f"canceling lost the selection: {search_text()!r}"
            ime.send("preedit-text huan")
            ime.send("commit-text 换")
            wait_for(lambda: search_text() == "换", lambda: f"commit kept the selection: {search_text()!r}")

            # A press in the field ends the composition and resets the method.
            resets = ime.text().count("deactivate\n")
            ime.send("preedit-text zhong")
            ime.send("sync")
            click_search()
            wait_for(lambda: ime.text().count("deactivate\n") > resets, "the press did not reset the method")
            wait_field("start_menu")
            assert search_text() == "换", f"the press typed the composition: {search_text()!r}"
            ime.send("commit-text 国")
            wait_for(lambda: search_text() == "换国",
                     lambda: f"the method is dead after a press: {search_text()!r}")

            # The candidate window shows beside the search box.
            ime.send("popup")
            wait_for(lambda: any(p["visible"] for p in text_input()["popups"]),
                     lambda: f"no candidate window over the menu: {text_input()}")

            # Super stays the compositor's, and closing gives the method back.
            ipc.key_down_up(KEY_LEFTMETA)
            wait_field(None)
            assert f"grab-key {KEY_LEFTMETA} 1\n" not in ime.text(), "Super went to the method"
            wait_for(lambda: text_input()["input_method"]["active"], "the window did not get the method back")
            ime.send("commit-text after")
            app.expect("commit after\n")
            assert app.text().count("text-leave\n") == leaves, "the menu made the window's text input leave"
            print(f"PASS start menu composition at {scale}x")

            ipc.open_control_center()
            wait_for(lambda: ipc.get_shell_state().get("control_center"), "Settings did not open")
            ipc.key(29, True)  # Ctrl+F focuses the search
            ipc.key_down_up(33)
            ipc.key(29, False)
            # Settings is a client: its field has the method the ordinary way.
            wait_for(lambda: focused_field(), "Ctrl+F did not focus the search")
            settings = next(w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm-settings")
            wait_for(lambda: (text_input()["focused"] or {}).get("window_id") == settings and
                     text_input()["input_method"]["active"], lambda: f"the search has no method: {text_input()}")
            before = focused_field()["text_length"]
            ime.send("commit-text 显示")
            wait_for(lambda: (focused_field() or {}).get("text_length") == before + len("显示".encode()),
                     lambda: f"commit missed the settings search: {focused_field()}")
            print(f"PASS Settings composition at {scale}x")
        finally:
            session.close()


if __name__ == "__main__":
    run(os.environ.get("REDIWM_TEST_SCALE", "1"))
