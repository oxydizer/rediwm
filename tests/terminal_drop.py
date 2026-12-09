"""Drop files using a real wl_data_device source, then inspect the shell's arguments."""
from contextlib import contextmanager
import os
import re
import shlex
import signal
import subprocess

from ipc_client import stop_process
from video_controls import make_drop_sender
from xwayland_support import wait_for


def check_file_drop(ipc, tmp, work, launch, windows, title, chord, run, env):
    sender = make_drop_sender(tmp)
    directory = work / "folder with ' quotes"
    directory.mkdir()
    file = work / 'file 雪 \"$()\x60;\\#%.txt'
    file.write_text("drag payload")
    paths = [directory, file]
    offer = "# files\r\nfile://remote/ignored\r\n" + "".join(path.as_uri() + "\r\n" for path in paths)

    app = launch(extra_env={"WAYLAND_DEBUG": "client"})
    app_log = max(tmp.glob("terminal-*.log"), key=lambda path: int(path.stem.split("-")[-1]))
    ipc.wait_for("window_mapped", app_id="rediwm-terminal")
    wid = windows()[0]["id"]
    ipc.focus_window(wid)
    run("printf '\\033]2;drop target ready\\007'")
    title("drop target ready")

    def place(window_id, x, width):
        ipc.action("set_window_size", {"id": window_id, "width": width, "height": 220})
        ipc.action("move_window_to", {"id": window_id, "x": x, "y": 40})
        ipc.wait_for("window_geometry_settled", window_id=window_id)

    place(wid, 350, 500)

    @contextmanager
    def drag():
        log = tmp / "terminal-drop-sender.log"
        with log.open("w") as output:
            source = subprocess.Popen([sender], env=dict(env, REDIWM_TEST_TRANSFER=offer, WAYLAND_DEBUG="client"),
                                      stdout=output, stderr=output)
        try:
            def source_id():
                return next((w["id"] for w in ipc.get_windows() if w["app_id"] == "rediwm.desktop-transfer"), None)

            sid = wait_for(source_id, "drop source did not map")
            place(sid, 10, 260)
            start = ipc.get_window_debug(sid)["client_box"]
            dest = ipc.get_window_debug(wid)["client_box"]
            ipc.move_cursor(start["x"] + 90, start["y"] + 80)
            ipc.pointer_button(272, True)
            released = False

            def release():
                nonlocal released
                if not released:
                    released = True
                    ipc.pointer_button(272, False)

            try:
                wait_for(lambda: re.search(r"\.start_drag\([^\n]+\n.*?wl_pointer#\d+\.leave\(", log.read_text(), re.S),
                         "compositor did not start a file drag")
                ipc.move_cursor(dest["x"] + 80, dest["y"] + 80)
                wait_for(lambda: '.target("text/uri-list")' in log.read_text() and ".action(1)" in log.read_text(),
                         "RediTerm did not accept a copy of the URI list")
                yield source, log, release
            finally:
                release()
        finally:
            if source.poll() is None:
                source.send_signal(signal.SIGCONT)
                stop_process(source)

    def prepare(path):
        ipc.focus_window(wid)
        ipc.type_text("printf '%s\\0' > " + shlex.quote(str(path)) + " ")

    output = work / "dropped-args.bin"
    prepare(output)
    with drag() as (_, log, release):
        release()
        wait_for(lambda: "transfer-finished" in log.read_text(), "RediTerm did not finish the file drop")
    assert not output.exists(), "the drop executed the shell command"
    ipc.focus_window(wid)
    ipc.key_down_up(28)
    expected = b"".join(os.fsencode(path) + b"\0" for path in paths)
    wait_for(lambda: output.exists() and output.read_bytes() == expected, "dropped paths did not arrive as shell arguments")
    assert directory.is_dir() and file.read_text() == "drag payload"

    stale = work / "stale-drop-args.bin"
    prepare(stale)
    before = app_log.read_text().count('.receive("text/uri-list"')
    with drag() as (source, log, release):
        source.send_signal(signal.SIGSTOP)
        release()
        wait_for(lambda: app_log.read_text().count('.receive("text/uri-list"') > before, "drop did not request the URI list")
        ipc.focus_window(wid)
        chord(29, 42, 20)  # Ctrl+Shift+T
        title("RediTerm")
        chord(29, 104)  # Ctrl+Page Up, back to the original tab.
        title("drop target ready")
        source.send_signal(signal.SIGCONT)
        wait_for(lambda: ".cancelled()" in log.read_text(), "RediTerm did not discard the stale drop")
        assert "transfer-finished" not in log.read_text()

    ipc.focus_window(wid)
    ipc.key_down_up(28)
    wait_for(stale.exists, "the original tab did not execute its command")
    assert stale.read_bytes() == b"\0", "a delayed drop pasted after the tab changed"
    run("exit")
    title("RediTerm")
    run("exit")
    ipc.wait_for("window_closed", window_id=wid)
    assert app.wait(timeout=5) == 0
