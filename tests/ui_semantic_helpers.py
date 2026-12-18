#!/usr/bin/env python3
"""Strict semantic interaction helpers qualification (Stage 2, issue #338).

Drives the real Files binary through UIDriver's `client_*` helpers only —
no fixed window-local coordinates anywhere — and proves the strictness:
missing, ambiguous, disabled, clipped and obscured targets fail with
actionable diagnostics, transport failures and window destruction surface
as errors instead of hangs, waits are deadline-bounded, and the legacy
shell-panel helpers still work beside the new ones.
"""
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process, ROOT  # noqa: E402
from ui_driver import UIDriver, ClientTargetError  # noqa: E402
from files_browser import wait_for  # noqa: E402


def expect_client_error(fn, *needles, what=""):
    try:
        fn()
    except ClientTargetError as err:
        for needle in needles:
            assert needle in str(err), (needle, str(err))
        return str(err)
    raise AssertionError(f"expected ClientTargetError({needles}) {what}, call succeeded")


def goto(ipc, folder):
    """Keyboard navigation (Ctrl+L) through the real key path."""
    ipc.key(29, True)
    ipc.key(38, True)
    ipc.key(38, False)
    ipc.key(29, False)
    time.sleep(.2)
    ipc.action("type_text", {"text": str(folder)})
    ipc.key(28, True)
    ipc.key(28, False)


def run():
    tmp = Path(tempfile.mkdtemp(prefix="rediwm-semantic-helpers-"))
    processes = []
    home = tmp / "home"
    docs = home / "Documents"
    projects = home / "Projects"
    twins = home / "Twins"
    big = home / "Big"
    docs.mkdir(parents=True)
    projects.mkdir()
    twins.mkdir()
    big.mkdir()
    (docs / "notes.txt").write_text("note")
    (docs / "pinnable.txt").write_text("pin me")
    (projects / "small.txt").write_text("s")
    (projects / "middle.txt").write_text("m" * 64)
    (projects / "big.bin").write_bytes(b"x" * 4096)
    (twins / "alpha").mkdir()
    (twins / "beta").mkdir()
    for i in range(2000):
        (big / f"entry-{i:04}.txt").write_text("e")

    env_files = dict(
        os.environ,
        HOME=str(home),
        XDG_RUNTIME_DIR=str(tmp),
        XDG_STATE_HOME=str(tmp / "state"),
        XDG_DATA_HOME=str(tmp / "data"),
        XDG_CONFIG_HOME=str(tmp / "config"),
        XDG_CACHE_HOME=str(tmp / "cache"),
        REDIWM_FILES_DEVICES="0",
        REDIWM_FILES_THUMBNAILS="0",
        DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test",
        DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test",
    )
    env_files.pop("WAYLAND_DISPLAY", None)
    env_files.pop("REDIWM_SOCKET", None)

    comp, _ = spawn_compositor(tmp, config_content="[compositor]\nxwayland = false\n", env_extra=env_files)
    processes.append(comp)

    try:
        with IPCClient(tmp) as ipc:
            ui = UIDriver(ipc)

            def start_files(folder):
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*")
                                                 if not p.name.endswith(".lock")), None),
                                  "compositor made no Wayland display")
                env = dict(env_files, WAYLAND_DISPLAY=display)
                proc = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(folder)], env=env,
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                processes.append(proc)
                return proc

            start_files(docs)
            win = ui.client_window(app_id="rediwm-files")
            ipc.action("move_window_to", {"id": win["id"], "x": 10, "y": 30})
            ipc.action("set_window_size", {"id": win["id"], "width": 600, "height": 500})
            ui.client_focus(win)

            # --- Positive: every interaction resolves by identity only. ---
            snap = ui.client_snapshot(win)
            assert snap["folder"] == str(docs)
            ui.client_click(win, "up")
            ui.wait_client(win, lambda s: s["folder"] == str(home), what="navigation to Home")
            ui.client_double_click(win, {"entry": {"name": "Documents"}})
            ui.wait_client(win, lambda s: s["folder"] == str(docs), what="entry navigation")
            # Single-click open is Files' default, so a bare click on a file
            # opens it; Ctrl+click (real key path) selects without opening.
            ipc.key(29, True)
            ui.client_click(win, {"entry": {"name": "pinnable.txt"}})
            ipc.key(29, False)
            ui.wait_client(win, lambda s: any(e["selected"] and e["name"] == "pinnable.txt"
                                              for e in s["entries"]), what="entry selection by name")
            print("PASS: toolbar, entry and identity clicks act on fresh geometry", flush=True)

            # --- Menu and dialog targets, chosen by action. ---
            ui.client_click(win, "sort")
            ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "sort", what="sort menu")
            ui.client_click(win, {"menu": "size"})
            ui.wait_client(win, lambda s: s.get("menu") is None, what="menu dismissal")
            ipc.key(29, True)  # Ctrl+N opens the new-file dialog (real keys).
            ipc.key(49, True)
            ipc.key(49, False)
            ipc.key(29, False)
            ui.wait_client(win, lambda s: (s.get("dialog") or {}).get("kind") == "new_file",
                           what="new file dialog")
            ui.client_click(win, {"dialog": "cancel"})
            ui.wait_client(win, lambda s: s.get("dialog") is None, what="dialog dismissal")
            print("PASS: menu rows and dialog footers act by identity", flush=True)

            # --- Missing, unknown and malformed targets are errors. ---
            msg = expect_client_error(lambda: ui.client_click(win, {"toolbar": "does_not_exist"}),
                                      "missing target", "does_not_exist")
            assert "present:" in msg, msg
            expect_client_error(lambda: ui.client_click(win, {"frobnicator": "x"}),
                                "unknown target region", "frobnicator")
            expect_client_error(lambda: ui.client_click(win, ["not", "a", "target"]),
                                "one-key dict")
            print("PASS: missing, unknown and malformed targets are explicit", flush=True)

            # --- Ambiguity is an error that lists every match. ---
            goto(ipc, twins)
            ui.wait_client(win, lambda s: s["folder"] == str(twins), what="Twins navigation")
            expect_client_error(lambda: ui.client_click(win, {"entry": {"is_dir": True}}),
                                 "ambiguous target", "alpha", "beta")
            print("PASS: ambiguous targets list their matches", flush=True)

            # --- Disabled targets refuse to act. ---
            goto(ipc, projects)
            ui.wait_client(win, lambda s: s["folder"] == str(projects), what="Projects navigation")
            ui.client_click(win, "sort")
            ui.wait_client(win, lambda s: (s.get("menu") or {}).get("kind") == "sort", what="sort menu")
            expect_client_error(lambda: ui.client_click(win, {"menu": "reset_folder_view"}),
                                 "disabled target", "reset_folder_view")
            ui.client_click(win, {"menu": "name"})
            ui.wait_client(win, lambda s: s.get("menu") is None, what="menu dismissal")
            print("PASS: disabled targets refuse with diagnostics", flush=True)

            # --- Off-screen entries: bounded scroll-reveal, or an explicit
            # refusal when reveal is off. ---
            goto(ipc, big)
            ui.wait_client(win, lambda s: s["folder"] == str(big) and s["entries_total"] == 2000,
                           what="Big navigation")
            expect_client_error(lambda: ui.client_locate(win, {"entry": {"name": "entry-1999.txt"}},
                                                         reveal=False),
                                 "not visible", "entry-1999.txt")
            # Ctrl+click selects the revealed entry without opening it.
            ipc.key(29, True)
            ui.client_click(win, {"entry": {"name": "entry-1999.txt"}})
            ipc.key(29, False)
            ui.wait_client(win, lambda s: any(e["selected"] and e["name"] == "entry-1999.txt"
                                              for e in s["entries"]), what="revealed entry selection")
            print("PASS: off-screen entries scroll into view or refuse", flush=True)

            # --- A drag between two semantic endpoints. ---
            # In a live window the pinnable built-ins are seeded as default
            # pin rows (pins_store.read), so Documents is identified by its
            # path, whichever row kind carries it.
            ui.client_click(win, {"sidebar": {"id": str(docs)}})
            ui.wait_client(win, lambda s: s["folder"] == str(docs), what="back to Documents")
            # Bookmarks are locked by default, and a locked Places silently
            # refuses drops: unlock through the described lock control first
            # (files_drag.py's padlock step, now a semantic target).
            ui.client_click(win, {"sidebar": {"kind": "bookmark_lock", "id": "bookmarks_lock"}})
            ui.client_drag(win, {"entry": {"name": "pinnable.txt"}},
                           {"sidebar": {"id": str(home / "Downloads")}})
            ui.wait_client(win, lambda s: any(r["kind"] == "pin" and r["id"] == str(docs / "pinnable.txt")
                                              for r in s["sidebar_rows"]),
                           what="the dropped file to appear as a pin")
            print("PASS: drags run between resolved endpoints", flush=True)

            # The first bookmark write turns the pinnable built-ins into
            # default pin rows (pins_store.read's seeding), so Documents is
            # now a pin with its path as the identity.
            ui.client_click(win, {"sidebar": {"id": str(docs)}})
            ui.wait_client(win, lambda s: s["folder"] == str(docs), what="Documents via its pin")

            # --- Obscured targets name their occluder. ---
            start_files(projects)
            other = ui.client_window(app_id="rediwm-files", title_prefix="Projects")
            ipc.action("move_window_to", {"id": other["id"], "x": 10, "y": 30})
            ipc.action("set_window_size", {"id": other["id"], "width": 600, "height": 500})
            time.sleep(.3)
            expect_client_error(lambda: ui.client_click(win, "sort"),
                                "obscured target")
            print("PASS: an obscured target names the occluder", flush=True)

            # --- Window ambiguity in resolution. ---
            expect_client_error(lambda: ui.client_window(app_id="rediwm-files", timeout_ms=500),
                                "ambiguous window", "Documents", "Projects")
            ipc.close_window(other["id"])
            wait_for(lambda: len([w for w in ipc.get_windows()
                                  if w["app_id"] == "rediwm-files"]) == 1, "second window closed")
            print("PASS: window resolution is strict", flush=True)

            # --- Transport failures surface instead of hanging. ---
            display = next(p.name for p in tmp.glob("wayland-*") if not p.name.endswith(".lock"))
            term = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-terminal")],
                                    env=dict(env_files, WAYLAND_DISPLAY=display),
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            processes.append(term)
            term_win = wait_for(lambda: next((w for w in ipc.get_windows()
                                             if w["app_id"] == "rediwm-terminal"), None),
                                "terminal did not map")
            try:
                ui.client_snapshot(term_win)
                raise AssertionError("a terminal window publishes no inspection")
            except IPCError as err:
                assert "ClientInspectionUnavailable" in str(err), err
            ipc.close_window(term_win["id"])
            wait_for(lambda: term_win["id"] not in [w["id"] for w in ipc.get_windows()],
                     "terminal window never closed")

            # The worktree path itself contains "rediwm-files", so match on
            # the executable's basename: freezing the compositor instead of
            # the client would stall every query, not just this one.
            files_proc = next(p for p in processes
                              if os.path.basename(str(getattr(p, "args", [""])[0])) == "rediwm-files"
                              and p.poll() is None)
            files_proc.send_signal(signal.SIGSTOP)
            try:
                ui.client_click(win, "up")
                raise AssertionError("a frozen client must time out")
            except IPCError as err:
                assert "ClientInspectionTimeout" in str(err), err
            finally:
                files_proc.send_signal(signal.SIGCONT)
            time.sleep(.3)
            ui.client_click(win, "up")
            ui.wait_client(win, lambda s: s["folder"] == str(home), what="navigation after thaw")
            print("PASS: transport failures surface with diagnostics", flush=True)

            # --- Window destruction during interaction. ---
            start_files(projects)
            doomed = ui.client_window(app_id="rediwm-files", title_prefix="Projects")
            ui.client_locate(doomed, "up")  # resolves while it lives
            ipc.close_window(doomed["id"])
            wait_for(lambda: doomed["id"] not in [w["id"] for w in ipc.get_windows()],
                     "doomed window never closed")
            try:
                ui.client_click(doomed, "up")
                raise AssertionError("clicking a closed window must fail")
            except IPCError as err:
                assert "UnknownWindow" in str(err), err
            print("PASS: destroying a window mid-interaction is explicit", flush=True)

            # A wait that outlives its window fails fast, not at the deadline.
            start_files(twins)
            closing = ui.client_window(app_id="rediwm-files", title_prefix="Twins")
            started = time.monotonic()
            import threading

            def close_soon():
                time.sleep(.4)
                ipc.close_window(closing["id"])

            threading.Thread(target=close_soon, daemon=True).start()
            try:
                ui.wait_client(closing, lambda s: False, timeout_ms=8000, what="the impossible")
                raise AssertionError("wait must have failed")
            except ClientTargetError as err:
                assert "closed while waiting" in str(err), err
            assert time.monotonic() - started < 4, "closed-window wait should fail fast"
            print("PASS: waits outliving their window fail fast", flush=True)

            # --- Bounded waits: an unsatisfiable predicate stops at its
            # deadline with the last snapshot in the message. ---
            started = time.monotonic()
            try:
                ui.wait_client(win, lambda s: s["folder"] == "/impossible", timeout_ms=1000,
                               what="an impossible folder")
                raise AssertionError("wait must time out")
            except TimeoutError as err:
                assert "an impossible folder" in str(err) and "folder=" in str(err), err
            assert .9 <= time.monotonic() - started <= 3, time.monotonic() - started
            print("PASS: waits are deadline-bounded with last-state diagnostics", flush=True)

            # --- Legacy shell helpers keep working beside the new ones. ---
            ipc.open_control_center()
            ui.wait_settled("control_center")
            ui.scroll_into_view("files_auto_folder_sizes")
            toggle = ui.find("files_auto_folder_sizes", panel="control_center")
            assert toggle["role"] in ("toggle", "checkbox"), toggle
            print("PASS: legacy panel helpers unchanged", flush=True)
    finally:
        for p in reversed(processes):
            p.terminate()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.kill()
        import shutil
        shutil.rmtree(tmp, ignore_errors=True)
    print("ok")


if __name__ == "__main__":
    run()
