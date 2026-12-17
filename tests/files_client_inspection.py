#!/usr/bin/env python3
"""Files client inspection qualification (Stage 1, issue #338).

Drives a private headless compositor and the real Files binary. Every
pointer interaction resolves its target through the window's client
snapshot — no fixed in-window coordinates — then verifies observable
behavior, and cross-checks the snapshot against geometry the compositor
owns (client_box anchoring, hit_test window ownership).

With the rediwm-player-test fixture path as the first argument it also
qualifies the player section and playlist rows (built by
`zig build test-files-audio`); without it those sections are skipped.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process, ROOT  # noqa: E402
from files_browser import wait_for  # noqa: E402


def run():
    fixture = next((a for a in sys.argv[1:] if not a.startswith("--") and Path(a).is_file()), None)
    tmp = Path(tempfile.mkdtemp(prefix="rediwm-files-inspection-"))
    processes = []
    home = tmp / "home"
    docs = home / "Documents"
    projects = home / "Projects"
    big = home / "Big"
    music = home / "Music"
    docs.mkdir(parents=True)
    projects.mkdir(parents=True)
    big.mkdir()
    music.mkdir()
    (docs / "notes.txt").write_text("note")
    # Deliberately different sizes: after "Largest first" the snapshot's
    # first entry must be the largest, whichever way it is drawn.
    (projects / "small.txt").write_text("s")
    (projects / "middle.txt").write_text("m" * 64)
    (projects / "big.bin").write_bytes(b"x" * 4096)
    for i in range(2000):
        (big / f"entry-{i:04}.txt").write_text("e")
    if fixture:
        # Two tones so the queue holds more than one row, written with the
        # audio suite's own generator.
        from files_audio import write_tone
        write_tone(music / "song.wav", 30)
        write_tone(music / "z-second.wav", 30)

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
    if fixture:
        env_files["PATH"] = str(tmp / "bin") + ":" + env_files["PATH"]
        (tmp / "bin").mkdir()
        # The fake sibling install: the player is resolved beside the Files
        # binary, so run the copy, with the fixture player beside it
        # (`files_audio.py`'s pattern).
        (tmp / "bin" / "rediwm-files").write_bytes((ROOT / "zig-out/bin/rediwm-files").read_bytes())
        os.chmod(tmp / "bin" / "rediwm-files", 0o755)
        (tmp / "bin" / "rediwm-player").write_bytes(Path(fixture).read_bytes())
        os.chmod(tmp / "bin" / "rediwm-player", 0o755)

    comp, _ = spawn_compositor(tmp, config_content="[compositor]\nxwayland = false\n", env_extra=env_files)
    processes.append(comp)

    try:
        with IPCClient(tmp) as ipc:
            def start_files(folder, **extra):
                env = dict(env_files, **extra)
                display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*")
                                                 if not p.name.endswith(".lock")), None),
                                   "compositor made no Wayland display")
                env["WAYLAND_DISPLAY"] = display
                binary = tmp / "bin" / "rediwm-files" if fixture else ROOT / "zig-out/bin/rediwm-files"
                log = (tmp / f"files-{Path(folder).name}.log").open("w")
                proc = subprocess.Popen([str(binary), str(folder)], env=env,
                                        stdout=log, stderr=log)
                processes.append(proc)
                return proc

            def files_windows():
                return [w for w in ipc.get_windows() if w["app_id"] == "rediwm-files"]

            def wait_window(folder):
                def match():
                    for w in files_windows():
                        if w["title"].startswith(Path(folder).name):
                            return w
                    return None
                return wait_for(match, f"no Files window on {folder}")

            def tree(win, **params):
                return ipc.get_client_tree(win["id"], **params)["snapshot"]

            def tree_soft(win):
                """A poll-safe snapshot read: transient refusals read as None."""
                try:
                    return tree(win)
                except IPCError:
                    return None

            def client_box(win):
                return ipc.get_window_debug(win["id"])["client_box"]

            def center(rect):
                return (rect["x"] + rect["w"] / 2, rect["y"] + rect["h"] / 2)

            def global_center(win, rect):
                box = client_box(win)
                x, y = center(rect)
                return (box["x"] + x, box["y"] + y)

            def only(items, what, **predicates):
                matches = [i for i in items if all(i.get(k) == v for k, v in predicates.items())]
                assert len(matches) == 1, f"{what}: expected one match for {predicates}, found {len(matches)}"
                return matches[0]

            def control(snapshot, control_id):
                return only(snapshot["toolbar"], "toolbar", id=control_id)

            def sidebar_row(snapshot, kind, row_id):
                return only(snapshot["sidebar_rows"], "sidebar row", kind=kind, id=row_id)

            def entry(snapshot, name):
                return only(snapshot["entries"], "entry", name=name)

            def dialog_button(snapshot, button_id):
                return only(snapshot["dialog"]["buttons"], "dialog button", id=button_id)

            def menu_row(snapshot, row_id):
                return only(snapshot["menu"]["rows"], "menu row", id=row_id)

            def click_point(win, x, y, times=1):
                # The transform contract: client-local to compositor global
                # through the live client_box, and the point still belongs
                # to the intended window before any button goes down.
                owner = ipc.hit_test(int(x), int(y))["window_id"]
                assert owner == win["id"], f"target at ({x:.0f},{y:.0f}) belongs to window {owner}, not {win['id']}"
                ipc.move_cursor(int(x), int(y))
                time.sleep(.15)
                for _ in range(times):
                    ipc.pointer_button(0x110, True)
                    ipc.pointer_button(0x110, False)
                    time.sleep(.08)
                time.sleep(.25)

            def click_control(win, snapshot, control_id, times=1):
                control_row = control(snapshot, control_id)
                assert control_row["enabled"], f"control {control_id} is disabled"
                x, y = global_center(win, control_row["rect"])
                click_point(win, x, y, times=times)

            # --- Toolbar geometry and identity, no clicks yet. ---
            start_files(docs)
            win = wait_window(docs)
            ipc.focus_window(win["id"])
            time.sleep(.4)
            snap = tree(win)
            assert snap["folder"] == str(docs), snap["folder"]
            assert snap["scale"] == 1
            for expected in ("back", "forward", "up", "search", "grid", "list", "sort", "new"):
                assert any(c["id"] == expected for c in snap["toolbar"]), f"no {expected} control"
            box = client_box(win)
            for c in snap["toolbar"]:
                assert 0 <= c["rect"]["x"] and c["rect"]["x"] + c["rect"]["w"] <= box["width"], c
                assert 0 <= c["rect"]["y"] and c["rect"]["y"] + c["rect"]["h"] <= box["height"], c
            # A click on the compositor's own chrome is never described:
            # every toolbar rect resolves to this window through hit_test.
            for c in snap["toolbar"]:
                x, y = global_center(win, c["rect"])
                assert ipc.hit_test(int(x), int(y))["window_id"] == win["id"], c["id"]
            print("PASS: toolbar identities resolve and own their points", flush=True)

            # --- Sidebar navigation through the described row. ---
            home_row = sidebar_row(snap, "builtin", "Home")
            assert home_row["visible"]
            x, y = global_center(win, home_row["rect"])
            click_point(win, x, y)
            wait_for(lambda: (tree_soft(win) or {}).get("folder") == str(home), "sidebar Home did not navigate")
            snap = tree(win)
            print("PASS: sidebar Home row navigates", flush=True)

            # --- Entry click through name identity. ---
            entry_row = entry(snap, "Documents")
            assert entry_row["is_dir"] and entry_row["visible"]
            x, y = global_center(win, entry_row["rect"])
            click_point(win, x, y, times=2)
            wait_for(lambda: (tree_soft(win) or {}).get("folder") == str(docs), "entry click did not navigate")
            snap = tree(win)
            notes = entry(snap, "notes.txt")
            assert notes["path"] == str(docs / "notes.txt"), notes
            print("PASS: entry identity is name and path, click navigates", flush=True)

            # --- The sort menu: open from the described control, choose by
            # action id, observe the reordering in the next snapshot. ---
            def navigate(folder):
                ipc.key(29, True)   # Ctrl
                ipc.key(38, True)   # L
                ipc.key(38, False)
                ipc.key(29, False)
                time.sleep(.2)
                ipc.action("type_text", {"text": str(folder)})
                ipc.key(28, True)   # Enter
                ipc.key(28, False)
                wait_for(lambda: (tree_soft(win) or {}).get("folder") == str(folder), f"did not navigate to {folder}")

            navigate(projects)
            snap = tree(win)
            click_control(win, snap, "sort")
            snap = wait_for(lambda: (t := tree_soft(win)) and t.get("menu") and t or None, "sort menu did not open")
            assert snap["menu"]["kind"] == "sort"
            row = menu_row(snap, "size")  # "Largest first"
            x, y = global_center(win, row["rect"])
            click_point(win, x, y)
            snap = wait_for(lambda: (t := tree_soft(win)) and t.get("menu") is None and t or None,
                            "menu did not close")
            names = [e["name"] for e in snap["entries"]]
            assert names[0] == "big.bin", names
            assert names[1] == "middle.txt", names
            print("PASS: menu row chosen by action id, order observed", flush=True)

            # --- A dialog's footer, resolved by action. ---
            ipc.key(29, True)
            ipc.key(49, True)    # N
            ipc.key(49, False)
            ipc.key(29, False)
            time.sleep(.2)
            snap = wait_for(lambda: (t := tree_soft(win)) and t.get("dialog") and t or None, "dialog did not open")
            assert snap["dialog"]["kind"] == "new_file", snap["dialog"]["kind"]
            cancel = dialog_button(snap, "cancel")
            click_point(win, *global_center(win, cancel["rect"]))
            wait_for(lambda: (t := tree_soft(win)) and t.get("dialog") is None, "dialog did not close")
            print("PASS: dialog footer button resolved and clicked", flush=True)

            # --- Two windows: each snapshot is its own window's truth. ---
            start_files(big)
            big_win = wait_window(big)
            ipc.focus_window(big_win["id"])
            time.sleep(.4)
            big_snap = tree(big_win)
            assert big_snap["folder"] == str(big)
            assert big_snap["entries_total"] == 2000
            assert len(big_snap["entries"]) <= 256, len(big_snap["entries"])
            assert big_snap["entries_offset"] == 0
            small_snap = tree(win)
            assert small_snap["folder"] == str(projects)
            assert small_snap["entries_total"] == 3
            print("PASS: two windows, window-scoped snapshots", flush=True)

            # --- A large folder stays bounded; an explicit range describes
            # rows off screen and says they are not visible. ---
            ranged = tree(big_win, entry_offset=1990, entry_count=8)
            assert len(ranged["entries"]) == 8
            assert ranged["entries_offset"] == 1990
            for e in ranged["entries"]:
                assert not e["visible"], "row 1990+ is below the viewport"
            print("PASS: bounded windows and explicit off-screen ranges", flush=True)

            # --- A window whose application publishes nothing says so. ---
            terminal_display = wait_for(lambda: next((p.name for p in tmp.glob("wayland-*")
                                                     if not p.name.endswith(".lock")), None),
                                       "compositor made no Wayland display")
            term = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-terminal")],
                                    env=dict(env_files, WAYLAND_DISPLAY=terminal_display),
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            processes.append(term)
            term_win = wait_for(lambda: next((w for w in ipc.get_windows()
                                              if w["app_id"] == "rediwm-terminal"), None),
                                "terminal did not map")
            try:
                ipc.get_client_tree(term_win["id"])
                raise AssertionError("terminal publishes no inspection")
            except IPCError as err:
                assert "ClientInspectionUnavailable" in str(err), err
            print("PASS: a non-publishing application is explicit", flush=True)

            # --- Malformed requests fail closed. ---
            for params, needle in (
                ({"id": 999999}, "UnknownWindow"),
                ({"id": big_win["id"], "entry_count": 300}, "InvalidRequest"),
                ({"id": big_win["id"], "timeout_ms": 0}, "InvalidRequest"),
                ({"id": big_win["id"], "entry_offset": -1}, "InvalidRequest"),
            ):
                try:
                    ipc.query("get_client_tree", params)
                    raise AssertionError(f"malformed request accepted: {params}")
                except IPCError as err:
                    assert needle in str(err), (params, err)
            print("PASS: malformed requests are refused", flush=True)

            # --- Close and relaunch: a fresh process answers again. ---
            ipc.close_window(win["id"])
            ipc.close_window(big_win["id"])
            wait_for(lambda: not files_windows(), "windows did not close")
            relaunch = start_files(docs)
            new_win = wait_for(lambda: next((w for w in files_windows()
                                             if w["title"].startswith("Documents")), None),
                               "relaunched Files did not map")
            assert new_win["id"] != win["id"]
            fresh = wait_for(lambda: (t := tree_soft(new_win)) and (t if t.get("folder") == str(docs) else None) or None,
                             "relaunched snapshot never described the folder")
            assert fresh["folder"] == str(docs)
            print("PASS: close and relaunch answers with a fresh snapshot", flush=True)

        # --- Authorization: without [ipc] automation the query is dead. ---
        quiet = Path(tempfile.mkdtemp(prefix="rediwm-files-inspection-quiet-"))
        comp2, _ = spawn_compositor(quiet, config_content="[compositor]\nxwayland = false\n",
                                    env_extra={"REDIWM_IPC_AUTOMATION": "0"})
        processes.append(comp2)
        with IPCClient(quiet) as ipc2:
            try:
                ipc2.get_client_tree(1)
                raise AssertionError("query answered without automation")
            except IPCError as err:
                assert "AutomationDisabled" in str(err), err
        print("PASS: the query is automation-gated", flush=True)

        # --- Audio: the player section, its controls and the queue. ---
        if fixture:
            audio_tmp = Path(tempfile.mkdtemp(prefix="rediwm-files-inspection-audio-"))
            bus = subprocess.Popen(["dbus-daemon", "--session", "--print-address"],
                                   env=env_files, stdout=subprocess.PIPE, text=True)
            processes.append(bus)
            address = bus.stdout.readline().strip()
            audio_env = dict(env_files, DBUS_SESSION_BUS_ADDRESS=address,
                             DBUS_SYSTEM_BUS_ADDRESS=address,
                             HOME=str(home), XDG_RUNTIME_DIR=str(audio_tmp),
                             XDG_STATE_HOME=str(audio_tmp / "state"))
            # The player link needs the devices thread: REDIWM_FILES_DEVICES=0
            # keeps startAudio from ever creating it (files_audio.py pops it
            # for the same reason; the dead system bus keeps it off the host).
            audio_env.pop("REDIWM_FILES_DEVICES", None)
            # A fresh compositor for a clean player lifecycle.
            comp3, _ = spawn_compositor(audio_tmp, config_content="[compositor]\nxwayland = false\n",
                                        env_extra={k: v for k, v in audio_env.items()
                                                   if k != "WAYLAND_DISPLAY"})
            processes.append(comp3)
            with IPCClient(audio_tmp) as ipc3:
                display = wait_for(lambda: next((p.name for p in audio_tmp.glob("wayland-*")
                                                 if not p.name.endswith(".lock")), None),
                                   "compositor made no Wayland display")
                files3 = subprocess.Popen([str(tmp / "bin" / "rediwm-files"), str(music)],
                                          env=dict(audio_env, WAYLAND_DISPLAY=display),
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                processes.append(files3)
                audio_win = wait_for(lambda: next((w for w in ipc3.get_windows()
                                                   if w["app_id"] == "rediwm-files"), None),
                                     "audio Files did not map")
                ipc3.focus_window(audio_win["id"])
                time.sleep(.5)

                def mpris(prop):
                    out = subprocess.run(["busctl", "--user", "get-property", "org.mpris.MediaPlayer2.rediwm",
                                          "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", prop],
                                         env=dict(audio_env), capture_output=True, text=True)
                    return out.stdout.strip()

                def audio_tree():
                    try:
                        return ipc3.get_client_tree(audio_win["id"])["snapshot"]
                    except IPCError:
                        return {}

                def audio_click(control_id, times=1):
                    snap = audio_tree()
                    rect = only(snap["player_controls"], "player control", id=control_id)
                    assert rect["enabled"], f"{control_id} disabled"
                    bx = ipc3.get_window_debug(audio_win["id"])["client_box"]
                    click_x = bx["x"] + rect["rect"]["x"] + rect["rect"]["w"] / 2
                    click_y = bx["y"] + rect["rect"]["y"] + rect["rect"]["h"] / 2
                    ipc3.move_cursor(int(click_x), int(click_y))
                    time.sleep(.15)
                    for _ in range(times):
                        ipc3.pointer_button(0x110, True)
                        ipc3.pointer_button(0x110, False)
                        time.sleep(.08)

                # Double-click the song entry to start playback.
                snap = wait_for(lambda: (t := audio_tree()).get("entries") and t or None, "no entries")
                song = only(snap["entries"], "entry", name="song.wav")
                bx = ipc3.get_window_debug(audio_win["id"])["client_box"]
                gx = int(bx["x"] + song["rect"]["x"] + song["rect"]["w"] / 2)
                gy = int(bx["y"] + song["rect"]["y"] + song["rect"]["h"] / 2)
                assert ipc3.hit_test(gx, gy)["window_id"] == audio_win["id"]
                ipc3.move_cursor(gx, gy)
                time.sleep(.15)
                for _ in range(2):
                    ipc3.pointer_button(0x110, True)
                    time.sleep(.08)
                    ipc3.pointer_button(0x110, False)
                    time.sleep(.08)
                time.sleep(.25)
                wait_for(lambda: mpris("PlaybackStatus") == 's "Playing"', "playback did not start")

                snap = wait_for(lambda: (t := audio_tree()).get("player_section") and t or None,
                                "player section never appeared")
                controls = {c["id"]: c for c in snap["player_controls"]}
                assert set(controls) >= {"play", "stop", "slider", "playlist", "previous", "next", "repeat", "expand"}
                # On the first track Previous is the player's own decision.
                assert controls["previous"]["enabled"] is False, controls["previous"]
                assert controls["next"]["enabled"] is True, controls["next"]
                audio_click("play")
                wait_for(lambda: mpris("PlaybackStatus") == 's "Paused"', "pause did not take")
                audio_click("play")
                wait_for(lambda: mpris("PlaybackStatus") == 's "Playing"', "resume did not take")
                print("PASS: player controls resolved and driven", flush=True)

                # The queue's rows carry track identity, and Stop exits.
                audio_click("playlist")
                snap = wait_for(lambda: (t := audio_tree()).get("playlist") and t or None,
                                "queue never opened")
                ids = [row["id"] for row in snap["playlist"]]
                assert len(ids) >= 2 and len(set(ids)) == len(ids), ids
                audio_click("stop")
                wait_for(lambda: audio_tree().get("player_section") is None, "section survived Stop")
                wait_for(lambda: mpris("PlaybackStatus") == "", "player did not exit")
                print("PASS: playlist rows carry unique track ids; Stop exits", flush=True)
    finally:
        for p in reversed(processes):
            p.terminate()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                p.kill()
        if os.environ.get("REDIWM_INSPECTION_KEEP") is None:
            import shutil
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print(f"fixture kept at {tmp}", flush=True)
    print("ok")


if __name__ == "__main__":
    run()
