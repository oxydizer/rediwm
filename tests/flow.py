#!/usr/bin/env python3
"""Exercise the RediFlow editor and listener through their real client trees."""
import json
import os
import socket
import subprocess
import sys
import tempfile
from contextlib import contextmanager
from pathlib import Path

from PIL import Image, ImageChops

from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process
from ui_driver import UIDriver
from xwayland_support import wait_for

BIN = Path(os.environ.get("REDIWM_TEST_BIN_DIR", ROOT / "zig-out/bin")).resolve()


def private_env(root):
    return dict(HOME=str(root), XDG_CONFIG_HOME=str(root / "config"),
                XDG_STATE_HOME=str(root / "state"), XDG_DATA_HOME=str(root / "data"),
                XDG_CACHE_HOME=str(root / "cache"), XDG_RUNTIME_DIR=str(root),
                TZ="UTC", REDIWM_APP_SCOPES="0",
                DBUS_SESSION_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"],
                PATH=f"{BIN}:{os.environ['PATH']}",
                DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-system",
                PULSE_SERVER="unix:/nonexistent-rediwm-pulse", REDIWM_FILES_DEVICES="0",
                REDIWM_FILES_THUMBNAILS="0", WLR_RENDERER_ALLOW_SOFTWARE="1", GIO_USE_VFS="local", REDIWM_FORCE_DBUS="1",
                LANG="C.UTF-8", LC_ALL="C.UTF-8")


class Session:
    def __init__(self, root, ipc, env):
        self.root = root
        self.ipc = ipc
        self.ui = UIDriver(ipc)
        self.env = dict(os.environ, **env, REDIWM_CONFIG=str(root / "rediwm-config.toml"),
                        REDIWM_SOCKET=str(ipc.socket_path),
                        WAYLAND_DISPLAY=next(p.name for p in root.glob("wayland-*")
                                             if not p.name.endswith(".lock")))
        self.env.pop("REDIWM_THEME", None)

    @contextmanager
    def app(self, name, *args, extra=None):
        binary = f"rediwm-{name}"
        path = self.root / f"{name}.log"
        before = {w["id"] for w in self.ipc.get_windows()}
        with path.open("a") as log:
            proc = subprocess.Popen([BIN / binary, *args], env=dict(self.env, **(extra or {})),
                                    stdout=log, stderr=log)
        try:
            def opened():
                assert proc.poll() is None, path.read_text()
                return next((w for w in self.ipc.get_windows() if w["app_id"] == binary
                             and w["id"] not in before), None)
            window = wait_for(opened, lambda: f"{binary} did not map\n{path.read_text()}")
            self.ui.client_focus(window)
            self.ipc.wait_for("window_geometry_settled", window_id=window["id"])
            yield window
            if any(w["id"] == window["id"] for w in self.ipc.get_windows()):
                self.ipc.close_window(window["id"])
            assert proc.wait(timeout=10) == 0, path.read_text()
        finally:
            if proc.poll() is None:
                stop_process(proc)
            errors = path.read_text()
            assert "panic" not in errors and "error(gpa)" not in errors, errors[-6000:]

    def capture(self, window):
        self.ipc.wait_for("window_geometry_settled", window_id=window["id"])
        box = self.ipc.get_window_debug(window["id"])["client_box"]
        self.ipc.wait_for_frame()
        path = self.root / "screen.png"
        path.unlink(missing_ok=True)
        self.ipc.screenshot(path=str(path))
        with Image.open(path) as image:
            scale = image.width / self.ipc.get_outputs()[0]["logical_width"]
            crop = (box["x"], box["y"], box["x"] + box["width"], box["y"] + box["height"])
            result = image.convert("RGB").crop(tuple(round(v * scale) for v in crop))
            if out := os.environ.get("REDIWM_TEST_CAPTURE_DIR"):
                result.save(Path(out) / f"{window['app_id']}.png")
            return result

    def cli(self, name, *args, ok=True):
        result = subprocess.run([BIN / f"rediwm-{name}", *args], env=self.env,
                                capture_output=True, text=True, timeout=12)
        assert (result.returncode == 0) == ok, (args, result)
        assert "panic" not in result.stderr, result.stderr
        return result.stdout


def flow(session):
    ipc, ui = session.ipc, session.ui
    state = session.root / "state/rediwm/flows.json"
    config = Path(session.env["REDIWM_CONFIG"])

    def workflows():
        return json.loads(state.read_text())["workflows"] if state.exists() else []

    with session.app("flow") as window:
        def click(control):
            ui.client_click(window, control)

        def fill(control, text):
            click(control)
            ipc.key(29, True)
            ipc.key_down_up(30)
            ipc.key(29, False)
            ipc.type_text(text)

        def controls(prefix):
            return {item["id"] for item in ui.client_snapshot(window)["toolbar"]
                    if item["id"].startswith(prefix)}

        fill("name", "Switch mode")
        click("actions")
        ui.client_drag(window, "add-dnd", "append")
        before = controls("step-")
        assert len(before) == 1, before
        click("add-night_light")
        added = controls("step-") - before
        assert len(added) == 1, added
        ui.client_drag(window, added.pop(), before.pop())
        click("save")
        wait_for(lambda: len(workflows()) == 1, "builder did not save")
        assert [x["kind"] for x in workflows()[0]["actions"]] == ["night_light", "dnd"], workflows()
        assert workflows()[0]["name"] == "Switch mode"
        assert state.stat().st_mode & 0o777 == 0o600
        session.capture(window)
        ipc.set_dnd(False)
        click("run")
        wait_for(lambda: ipc.get_notifications()["dnd"], "Run did not enable DND")
        ipc.set_dnd(False)
        session.cli("flow", "--run", "Switch mode")
        assert ipc.get_notifications()["dnd"]
        ipc.set_dnd(False)
        click("new")
        fill("name", "Focus")
        click("triggers")
        ui.client_drag(window, "when-shortcut", "trigger")
        fill("match", "Super+q")
        click("add-dnd")
        click("enabled")
        before_conflict = config.read_bytes(), state.read_bytes()
        click("save")
        assert before_conflict == (config.read_bytes(), state.read_bytes()), "shortcut collision overwrote settings"
        fill("match", "Super+Alt+F9")
        click("save")
        wait_for(lambda: len(workflows()) == 2, lambda: f"shortcut not saved: {config.read_text()}")
        assert "rediwm-flow --shortcut" in config.read_text()
        ipc.reload_config()
        ipc.key(125, True)
        ipc.key(56, True)
        ipc.key_down_up(67)
        ipc.key(56, False)
        ipc.key(125, False)
        wait_for(lambda: ipc.get_notifications()["dnd"], "global shortcut did not run workflow")
        click("delete")
        click("delete")
        wait_for(lambda: len(workflows()) == 1, "workflow not deleted")
        assert "rediwm-flow --shortcut" not in config.read_text()
        click("new")
        fill("name", "Catalog")
        click("actions")
        click("add-launch")
        choices = controls("choose-")
        assert len(choices) == 1, choices
        click(next(iter(choices)))
        fill("filter", "Fixture Picker")
        click("pick-flow-choice.desktop")
        click("add-theme")
        theme = controls("choose-") - choices
        assert len(theme) == 1
        click(theme.pop())
        fill("filter", "rediwm-light")
        click("pick-rediwm-light")
        click("save")
        wait_for(lambda: len(workflows()) == 2, "picker selections not saved")
        assert [x["value"] for x in workflows()[1]["actions"]] == ["flow-choice.desktop", "rediwm-light"]
        session.cli("flow", "--run", "Catalog")
        ipc.wait_for("window_mapped", app_id="rediwm-calculator")
        calculator = ui.client_window("rediwm-calculator")
        ipc.close_window(calculator["id"])
        ipc.wait_for("window_closed", window_id=calculator["id"])
        assert ipc.query("theme.list")["active"] == "rediwm-light"
        ui.client_focus(window)
        click("delete")
        click("delete")
        click("new")
        click("examples")
        click("example-screenshot")
        click("enabled")
        click("save")
        screen = session.root / "Pictures/Screenshots"
        wait_for(lambda: session.cli("flow", "--status").strip() == "listening",
                 "background runner did not arm the screenshot folder")
        assert screen.is_dir()
    flow_background(session, screen, state, workflows)
    flow_history(session, state, workflows)


def flow_history(session, state, workflows):
    ipc, ui = session.ipc, session.ui
    # The intentionally failed download can leave a toast over the footer.
    ipc.clear_notifications()
    history = state.with_name(".flow-history.json")

    def records():
        return json.loads(history.read_text())

    assert history.stat().st_mode & 0o777 == 0o600
    assert any(entry["name"] == "Downloads" and entry["status"] == "succeeded"
               for entry in records()), "listener runs are missing"
    assert any(entry["name"] == "Focus" for entry in records()), "shortcut run is missing"
    # Only an open editor satisfies this condition.
    gated = dict(name="Only in editor", conditions=[dict(kind="application", value="rediwm-flow")],
                 actions=[dict(kind="dnd", value="on")])
    organize = dict(name="Sort downloads", trigger="download",
                    actions=[dict(kind="organize"), dict(kind="dnd", value="off")])
    state.write_text(json.dumps(dict(workflows=[gated, organize])))
    session.cli("flow", "--run", gated["name"])
    assert records()[0]["status"] == "skipped" and not ipc.get_notifications()["dnd"]
    with session.app("flow") as window:
        def click(name):
            ui.client_click(window, name)

        def controls(prefix):
            return {item["id"] for item in ui.client_snapshot(window)["toolbar"]
                    if item["id"].startswith(prefix)}

        def one(prefix):
            matches = controls(prefix)
            assert len(matches) == 1, (prefix, matches)
            return matches.pop()

        click("run")
        wait_for(lambda: records()[0]["status"] == "succeeded", "app condition never matched")
        assert ipc.get_notifications()["dnd"]
        click("history")
        invoice = session.root / "invoice.pdf"
        session.cli("flow", "--run", organize["name"], invoice, ok=False)
        failed = records()[0]
        assert failed["status"] == "failed" and failed["failed_step"] == 0 and failed["completed"] == 0
        record_id = f"record-{failed['id']}"
        wait_for(lambda: record_id in controls("record-"), "history did not refresh")
        click("query")
        ipc.type_text("invoice.pdf")
        assert one("record-") == record_id
        click("status-filter")
        ipc.key_down_up(107)  # End selects Skipped.
        ipc.key_down_up(28)
        assert not controls("record-"), "status filter included a failed run"
        click("status-filter")
        ipc.key_down_up(102)  # Home restores all statuses.
        ipc.key_down_up(28)
        click(record_id)
        session.capture(window)
        invoice.write_text("fixture")
        click("retry")
        wait_for(lambda: (session.root / "Documents/invoice.pdf").exists(), "retry lost file context")
        wait_for(lambda: records()[0]["completed"] == 2, "retry did not complete")
        assert not ipc.get_notifications()["dnd"]
        click("edit-flow")
        click("new")
        click("name")
        ipc.type_text("Weekend")
        click("add-condition")
        ipc.key_down_up(28)  # Commit the initial day-of-week choice.
        saturday = one("day-")
        click("if-weekday")
        second = controls("day-") - {saturday}
        assert len(second) == 1, second
        click(second.pop())
        ipc.key_down_up(102)  # Home selects Sunday.
        ipc.key_down_up(28)
        click(one("join-"))
        ipc.key_down_up(108)  # Down, then Enter commits OR.
        ipc.key_down_up(28)
        click("actions")
        click("add-volume")
        click(one("value-"))
        ipc.key_down_up(107)  # End takes the focused slider to 100.
        click("save")
        wait_for(lambda: len(workflows()) == 3, "conditions were not saved")
        saved = workflows()[-1]
        assert [item["value"] for item in saved["conditions"]] == ["Saturday", "Sunday"], saved
        assert saved["conditions"][1]["join"] == "any", saved
        assert saved["actions"][0]["value"] == "100", saved
        click("flows")
        click("settings")
        click("clear-history")
        click("clear-history")
        wait_for(lambda: not records(), "history did not clear")
    print("RediFlow conditions, history, live updates, retry and slider passed")


def flow_background(session, screen, state, workflows):
    ipc = session.ipc
    # The window is now gone. A screenshot is written to a hidden file and
    # published by rename, just as RediWM does at the end of a capture.
    sample = Image.new("RGBA", (27, 31), (45, 128, 91, 164))
    staging = screen / ".screenshot"
    sample.save(staging, format="PNG")
    original = screen / "Screenshot-1.png"
    staging.rename(original)
    converted = original.with_suffix(".webp")
    wait_for(converted.is_file, "screenshot watcher did not convert a renamed PNG")
    with Image.open(converted) as result:
        assert result.size == sample.size and result.getpixel((1, 1)) == sample.getpixel((1, 1))
    live_png = screen / "Captured by RediWM.png"
    ipc.screenshot(path=str(live_png))
    live_webp = live_png.with_suffix(".webp")
    wait_for(live_webp.is_file, "native compositor screenshot did not convert")
    with Image.open(live_png) as png, Image.open(live_webp) as webp:
        assert png.size == webp.size and not ImageChops.difference(png.convert("RGB"), webp.convert("RGB")).getbbox()
    saved = converted.read_bytes()
    session.cli("flow", "--run", "WebP screenshots", original, ok=False)
    assert saved == converted.read_bytes() and original.exists()
    assert "WebP screenshots" in session.cli("flow", "--list")

    def publish(items):
        temp = state.with_suffix(".new")
        temp.write_text(json.dumps({"version": 1, "workflows": items}))
        temp.replace(state)

    items = workflows()
    items[1]["enabled"] = False
    items.append(dict(name="Downloads", trigger="download", enabled=True,
                      actions=[dict(kind="organize")]))
    items.append(dict(name="Calculator", trigger="application", match="rediwm-calculator",
                      enabled=True, actions=[dict(kind="dnd", value="on")]))
    publish(items)
    downloads = session.root / "Downloads"
    wait_for(lambda: session.cli("flow", "--status").strip() == "listening",
             "listener did not reload the new workflow list")
    assert downloads.is_dir()
    sample.save(original.with_name("disabled.png"))
    partial = downloads / "notes.txt.part"
    partial.write_text("first")
    downloaded = downloads / "notes.txt"
    partial.rename(downloaded)
    organized = downloads / "Documents/notes.txt"
    wait_for(organized.is_file, "completed download not organized")
    assert organized.read_text() == "first"
    downloaded.write_text("second")
    ipc.set_dnd(False)
    with session.app("calculator"):
        wait_for(lambda: ipc.get_notifications()["dnd"], "window-open event was missed")
    assert not original.with_name("disabled.webp").exists()
    assert downloaded.read_text() == "second" and organized.read_text() == "first"
    publish([])
    invalid = [dict(name="invalid", actions=[dict(kind="dnd", value="off"),
                                             dict(kind="volume", value="110")])]
    publish(invalid)
    session.cli("flow", "--check", ok=False)
    session.cli("flow", "--run", "invalid", ok=False)
    assert ipc.get_notifications()["dnd"], "partial execution before validation"
    publish([dict(name="Loop", trigger="application", match="rediwm-calculator", enabled=True,
                  actions=[dict(kind="launch", value="flow-choice.desktop")])])
    session.cli("flow", "--check", ok=False)
    publish(items[:1])
    ipc.set_dnd(False)
    print("RediFlow visual editing, shortcuts, background triggers and file actions passed")


def boundaries(session):
    """Hold the first action at the IPC reply, before the next step starts."""
    state = session.root / "state/rediwm/flows.json"
    state.parent.mkdir(exist_ok=True, parents=True)
    history = state.with_name(".flow-history.json")
    path = session.root / "steps.sock"
    ok = b'{"Ok":"Handled"}\n'
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(path))
        server.listen()
        server.settimeout(6)

        def request():
            conn, _ = server.accept()
            conn.settimeout(4)
            with conn.makefile("rb") as data:
                return conn, json.loads(data.readline())["command"]

        def first_action():
            while True:
                conn, cmd = request()
                if cmd == "set_dnd":
                    return conn
                with conn:
                    assert cmd == "version", cmd
                    conn.sendall(ok)

        def partial(reason):
            entry = json.loads(history.read_text())[0]
            assert entry["reason"] == reason and entry["completed"] == 1, entry
            assert entry["status"] == "failed" and entry["failed_step"] is None, entry

        rule = dict(name="Steps", trigger="download",
                    actions=[dict(kind="dnd", value="on"), dict(kind="organize")])
        state.write_text(json.dumps(dict(workflows=[rule])))
        source = session.root / "keep.txt"
        source.write_text("unchanged")
        proc = subprocess.Popen([BIN / "rediwm-flow", "--run", "Steps", source],
                                env=dict(session.env, REDIWM_SOCKET=str(path)), stderr=subprocess.PIPE)
        try:
            with first_action() as first:
                first.sendall(ok)
            conn, cmd = request()
            with conn:
                assert cmd == "version", cmd
                conn.sendall(b'{"Err":"SessionLocked"}\n')
            assert proc.wait(timeout=5) != 0 and source.read_text() == "unchanged"
            partial("SessionLocked")
        finally:
            if proc.poll() is None:
                stop_process(proc)

        rule.update(trigger="manual", actions=[dict(kind="dnd", value=value) for value in ("on", "off")])
        state.write_text(json.dumps(dict(workflows=[rule])))
        with session.app("flow", extra={"REDIWM_SOCKET": str(path)}) as window:
            session.ui.client_click(window, "run")
            with first_action() as first:
                session.ipc.close_window(window["id"])
                session.ipc.wait_for("window_closed", window_id=window["id"])
                first.sendall(ok)
        partial("Canceled")
    print("RediFlow lock between steps and closing a blocked run preserved partial history")


def schedule(session):
    """A real calendar deadline and session lock on this private compositor."""
    import time
    from lock_screen import denied
    ipc = session.ipc
    path = session.root / "state/rediwm/flows.json"
    path.parent.mkdir(exist_ok=True, parents=True)
    deadline = (int(time.time()) + 68) // 60 * 60
    daily = dict(name="Daily", trigger="daily", enabled=True,
                 match=time.strftime("%H:%M", time.gmtime(deadline)), actions=[
                     dict(kind="theme", value="rediwm-dark"),
                     dict(kind="night_light", value="on"),
                     dict(kind="notify", value="Ready")])
    files = dict(name="Lock check", trigger="download", enabled=True, actions=[dict(kind="organize")])
    path.write_text(json.dumps(dict(workflows=[daily, files])))
    proc = subprocess.Popen([BIN / "rediwm-flow", "--watch"], env=session.env)
    try:
        wait_for(lambda: session.cli("flow", "--status").strip() == "listening", "listener never became ready")
        ipc.set_dnd(False)
        ipc.action("set_night_light", {"enabled": False, "persist": False})
        assert not ipc.get_night_light()["enabled"]
        time.sleep(max(0, deadline - time.time()))
        wait_for(lambda: ipc.get_night_light()["enabled"], "scheduled night light did not activate", timeout=6)
        assert ipc.query("theme.list")["active"] == "rediwm-dark"
        wait_for(lambda: any(item["summary"] == "Daily" for item in ipc.get_notifications()["history"]),
                 "scheduled notification did not arrive", timeout=6)

        # Prove that this particular listener handles completed downloads
        # before checking the same write in a locked session.
        downloads = session.root / "Downloads"
        (downloads / "online.txt").write_text("ready")
        wait_for((downloads / "Documents/online.txt").is_file, "download trigger never armed")
        for key in (29, 56, 38):
            ipc.key(key, True)  # Ctrl+Alt+L in this private compositor only.
        denied(ipc.get_shell_state)
        original = downloads / "locked.txt"
        original.write_text("do not move")
        session.cli("flow", "--run", "Lock check", original, ok=False)
        time.sleep(.5)
        assert proc.poll() is None and original.read_text() == "do not move"
        assert not (downloads / "Documents/locked.txt").exists()
        print("RediFlow real daily timer, theme, night light, notification and lock guard passed")
    finally:
        if proc.poll() is None:
            stop_process(proc)


def ordinary_ipc():
    """Automatic desktop actions work without input injection or pixel access."""
    from ipc_client import IPCError
    with tempfile.TemporaryDirectory(prefix="rediwm-flow-normal-") as directory:
        root = Path(directory)
        env = private_env(root)
        env["REDIWM_IPC_AUTOMATION"] = "0"
        compositor, log = spawn_compositor(
            root, env_extra=env, binary=BIN / "rediwm",
            config_content='[compositor]\nxwayland = false\n[ipc]\nautomation = false\n')
        listener = None
        try:
            with IPCClient(root, timeout=15) as ipc:
                session = Session(root, ipc, env)
                try:
                    ipc.screenshot(path=str(root / "denied.png"))
                except IPCError as error:
                    assert "AutomationDisabled" in str(error), error
                else:
                    raise AssertionError("the test session unexpectedly allowed screen capture")
                state = root / "state/rediwm/flows.json"
                state.parent.mkdir(exist_ok=True, parents=True)
                state.write_text(json.dumps(dict(workflows=[
                    dict(name="Absent audio", trigger="headphones", enabled=True,
                         actions=[dict(kind="dnd", value="off")]),
                    dict(name="Manual", actions=[dict(kind="launch", value="rediwm-calculator")]),
                    dict(name="Focus", trigger="application", enabled=True, match="rediwm-calculator",
                         actions=[dict(kind="dnd", value="on")])])))
                # A rejected PulseAudio server address must not disable window triggers.
                listener = subprocess.Popen([BIN / "rediwm-flow", "--watch"],
                                            env=dict(session.env, PULSE_SERVER="{"), stderr=subprocess.PIPE)
                wait_for(lambda: session.cli("flow", "--status").strip() == "listening",
                         "ordinary session did not activate RediFlow")
                assert not ipc.get_notifications()["dnd"]
                session.cli("flow", "--run", "Manual")
                wait_for(lambda: ipc.get_notifications()["dnd"], "automatic action required synthetic input permission")
                app = session.ui.client_window("rediwm-calculator")
                ipc.close_window(app["id"])
                assert not (root / "denied.png").exists()
                print("RediFlow launches and runs triggers with privileged IPC automation disabled")
        finally:
            stop_process(compositor)
            log.close()
            if listener is not None:
                try:
                    assert listener.wait(timeout=5) == 0
                    assert b"AudioUnavailable" in listener.stderr.read()
                finally:
                    if listener.poll() is None:
                        stop_process(listener)


def run():
    with tempfile.TemporaryDirectory(prefix="rediwm-apps-") as directory:
        root = Path(directory)
        env = private_env(root)
        apps = root / "data/applications"
        apps.mkdir(parents=True)
        (apps / "flow-choice.desktop").write_text(
            "[Desktop Entry]\nType=Application\nName=Fixture Picker\n"
            f"Exec={BIN / 'rediwm-calculator'}\nStartupWMClass=rediwm-calculator\n")
        theme = ('base = "rediwm-light"\napp_bg = "#fcf4e9"\nwindow_fg = "#141a26"\n'
                 if os.environ.get("REDIWM_TEST_LIGHT") == "1"
                 else 'app_bg = "#193151"\nwindow_fg = "#f0d86a"\n')
        compositor, log = spawn_compositor(
            root, env_extra=env, binary=BIN / "rediwm",
            scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
            config_content='[compositor]\nxwayland = false\ndesktop_mode = "classic"\n'
                           'focus_zoom = "keep"\n[animations]\nenabled = false\n'
                           '[theme]\n' + theme)
        try:
            with IPCClient(root, timeout=20) as ipc:
                session = Session(root, ipc, env)
                for test in (flow, boundaries, schedule):
                    if len(sys.argv) == 2 or test.__name__ in sys.argv:
                        test(session)
        finally:
            stop_process(compositor)
            log.close()


if __name__ == "__main__":
    os.umask(0o077)
    if "--session" not in sys.argv:
        for key in ("DISPLAY", "WAYLAND_DISPLAY", "REDIWM_SOCKET", "REDIWM_THEME", "REDIWM_CONFIG"):
            os.environ.pop(key, None)
        os.environ["GIO_USE_VFS"] = "local"
        os.execvp("dbus-run-session", ["dbus-run-session", "--", sys.executable, __file__, "--session", *sys.argv[1:]])
    if len(sys.argv) == 2 or "ordinary" in sys.argv:
        ordinary_ipc()
    if sys.argv[2:] != ["ordinary"]:
        run()
