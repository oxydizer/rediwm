"""Exercise native service IPC on a private KMS seat, Pulse server and session bus.

No host sound server, session bus, configuration or physical input may be used.
"""
import json
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import subprocess
import tempfile
import time

from desktop_zoom import wait_for
from hardware_keys import private_audio
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process


def fails(call, reason):
    try:
        call()
    except IPCError as exc:
        assert reason in str(exc), (reason, exc)
    else:
        raise AssertionError(f"expected {reason}")


def test_services(root, env, pactl, bus):
    proc, log = spawn_compositor(root, renderer="pixman", audio=True, env_extra=env,
                                  config_content='[compositor]\nxwayland = false\n')
    try:
        with IPCClient(root, timeout=15) as ipc:
            caps = ipc.query("capabilities")
            for name in ("get_theme", "theme.list", "get_touchscreens", "get_notifications",
                         "get_audio_state", "set_master_volume", "toggle_mute", "set_app_volume",
                         "set_app_mute", "dismiss_notification", "invoke_notification_action",
                         "set_dnd", "clear_notifications"):
                assert name in caps, (name, caps)
            theme = ipc.query("get_theme")
            assert "accent" in theme["tokens"]
            assert isinstance(ipc.query("theme.list")["packs"], list)
            assert isinstance(ipc.query("get_touchscreens"), list)

            def state():
                try:
                    result = ipc.action("get_audio_state")
                    return result if result["default_sink"] else None
                except IPCError as exc:
                    assert "AudioUnavailable" in str(exc), exc
                    return None

            wait_for(state, "private default audio not received", timeout=10)
            ipc.action("set_master_volume", {"volume": 0.36})
            wait_for(lambda: state() and abs(state()["master_volume"] - .36) < .02,
                     "native master volume readback did not change")
            assert "36%" in pactl("get-sink-volume", "osd_test")
            ipc.action("toggle_mute")
            wait_for(lambda: state() and state()["master_muted"], "native mute readback did not change")
            assert "yes" in pactl("get-sink-mute", "osd_test")
            fails(lambda: ipc.action("set_master_volume", {"volume": -1}), "InvalidRequest")
            fails(lambda: ipc.action("set_app_mute", {"index": 4294967295, "muted": True}), "UnknownAudioStream")
            player = subprocess.Popen(["paplay", "--raw", "--format=s16le", "--rate=48000",
                                       "--channels=2", "/dev/zero"], env=env)
            try:
                def stream():
                    value = state()
                    return value["streams"][0] if value and len(value["streams"]) == 1 else None
                index = wait_for(stream, "private audio stream not seen", timeout=10)["index"]
                ipc.action("set_app_volume", {"index": index, "volume": .42})
                wait_for(lambda: stream() and abs(stream()["volume"] - .42) < .02,
                         "native stream volume readback not changed")
                assert "42%" in pactl("list", "sink-inputs")
                ipc.action("set_app_mute", {"index": index, "muted": True})
                wait_for(lambda: stream() and stream()["muted"], "native stream mute readback not changed")
                assert json.loads(pactl("-f", "json", "list", "sink-inputs"))[0]["mute"]
            finally:
                stop_process(player)

            name = "org.freedesktop.Notifications"
            path = "/org/freedesktop/Notifications"
            def call(*args, check=True):
                return subprocess.run(["busctl", "--user", "--no-pager", *args],
                                      env=env, capture_output=True, text=True, timeout=3, check=check)
            wait_for(lambda: call("status", name, check=False).returncode == 0,
                     "native owner did not acquire private bus name", timeout=10)
            def notify(summary):
                return int(call("call", name, path, name, "Notify", "susssasa{sv}i",
                                "IPC service test", "0", "", summary, "Body", "2",
                                "open", "Open", "0", "20000").stdout.split()[1])
            # The count wait matches native live records, not the one toast
            # preview. Check exact app/summary filters, delayed wake and timeout.
            condition = {"notification_count": {"count": 1, "app_name": "IPC service test", "summary": "Opened by IPC"}}
            with ThreadPoolExecutor(max_workers=1) as executor:
                def register():
                    with IPCClient(root, timeout=5) as waiting:
                        return waiting.wait_for(condition, timeout_ms=3000)
                future = executor.submit(register)
                time.sleep(.15)
                assert not future.done(), "notification count wait resolved without a notification"
                first = notify("Opened by IPC")
                assert future.result(timeout=5)["condition"] == "notification_count"
            assert ipc.wait_for(condition)["elapsed_ms"] == 0
            fails(lambda: ipc.wait_for({"notification_count": {"app_name": "ipc service test"}},
                                       timeout_ms=60), "Timeout: notification count condition not met")
            assert any(r["id"] == first for r in ipc.get_notifications()["history"])
            fails(lambda: ipc.invoke_notification_action(first, "unknown"), "UnknownNotificationAction")
            with tempfile.TemporaryFile(mode="w+b") as output:
                monitor = subprocess.Popen(["dbus-monitor", "--session",
                                            f"type='signal',interface='{name}',member='ActionInvoked'"],
                                           env=env, stdout=output, stderr=subprocess.DEVNULL)
                try:
                    time.sleep(.2)
                    assert monitor.poll() is None
                    ipc.invoke_notification_action(first, "open")
                    def emitted():
                        output.seek(0)
                        s = output.read().decode(errors="replace")
                        return "member=ActionInvoked" in s and f"uint32 {first}" in s and 'string "open"' in s
                    wait_for(emitted, "native ActionInvoked signal not seen")
                finally:
                    stop_process(monitor)
            second = notify("Dismiss via IPC")
            ipc.dismiss_notification(second)
            assert any(r["id"] == second and r["closed"] and r["close_reason"] == 2
                       for r in ipc.get_notifications()["history"])
            assert ipc.wait_for({"notification_count": {"count": 0, "summary": "Dismiss via IPC"}})["elapsed_ms"] == 0
            ipc.set_dnd(True)
            quiet = notify("Quiet notification")
            notice = ipc.get_notifications()
            assert notice["dnd"] and not notice["toasts"]
            # A quiet notification has no preview but remains a native live
            # retained record; exact count and app/summary matching still work.
            notify("Quiet notification")
            assert ipc.wait_for({"notification_count": {"count": 2, "summary": "Quiet notification"}})["elapsed_ms"] == 0
            assert any(r["id"] == quiet and not r["closed"] for r in notice["history"])
            ipc.action("clear_notifications")
            assert not ipc.get_notifications()["history"]
            assert ipc.wait_for({"notification_count": {"count": 0, "app_name": "IPC service test"}})["elapsed_ms"] == 0
            ipc.set_dnd(False)
            assert not ipc.get_notifications()["dnd"]
            print("PASS: theme/list/touchscreen queries; private Pulse default/stream volume and mute; notification query/action/dismiss/DND/clear and filtered native count waits")
    finally:
        stop_process(proc)
        log.close()
        if proc.returncode not in (0, -15):
            print((root / "compositor.log").read_text()[-5000:])


def main():
    assert os.environ.get("REDIWM_TEST_BACKEND") == "clint", "requires explicit Clint fixture"
    with tempfile.TemporaryDirectory(prefix="clint-service-ipc-") as directory:
        root = Path(directory)
        saved = os.environ.copy()
        try:
            for key, name in (("HOME", "home"), ("XDG_CONFIG_HOME", "config"),
                              ("XDG_DATA_HOME", "data"), ("XDG_CACHE_HOME", "cache"),
                              ("XDG_STATE_HOME", "state")):
                path = root / name
                path.mkdir()
                os.environ[key] = str(path)
            os.environ["DBUS_SYSTEM_BUS_ADDRESS"] = f"unix:path={root}/no-system-bus"
            os.environ.pop("DBUS_SESSION_BUS_ADDRESS", None)
            os.environ.pop("REDIWM_THEME", None)
            address = f"unix:path={root}/private-notification-bus"
            bus = subprocess.Popen(["dbus-daemon", "--session", "--nofork", "--address=" + address],
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                wait_for(lambda: (root / "private-notification-bus").exists(), "private bus did not start")
                with private_audio(root) as (audio_env, pactl):
                    env = dict(audio_env, DBUS_SESSION_BUS_ADDRESS=address,
                               REDIWM_NATIVE_AUDIO_TEST_PRIVATE="1", REDIWM_FORCE_DBUS="1",
                               REDIWM_IPC_AUTOMATION="0")
                    test_services(root, env, pactl, bus)
            finally:
                stop_process(bus)
        finally:
            os.environ.clear()
            os.environ.update(saved)


if __name__ == "__main__":
    main()
