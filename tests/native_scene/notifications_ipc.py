#!/usr/bin/env python3
"""Observe only synthetic notification records on a dedicated native KMS fixture.

Requires the private Pixman KMS build with native-test-waits and
native-test-input. No installed session, host bus, or ordinary notification
source is contacted. The same real server and D-Bus Notify route are used.
"""
import os
from pathlib import Path
import re
import select
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from xwayland_support import wait_for

NAME = "org.freedesktop.Notifications"
PATH = "/org/freedesktop/Notifications"


def run():
    os.environ["REDIWM_TEST_BACKEND"] = "clint"
    os.environ["REDIWM_TEST_RENDERER"] = "pixman"
    with TemporaryDirectory(prefix="rediwm-clint-notify-") as directory:
        tmp = Path(directory)
        address = f"unix:path={tmp}/notify-test-bus"
        daemon = subprocess.Popen(
            ["dbus-daemon", "--session", "--nofork", f"--address={address}", "--print-address=1"],
            stdout=subprocess.PIPE, text=True)
        compositor = log = None
        try:
            assert daemon.stdout is not None
            assert select.select([daemon.stdout], [], [], 5)[0], "private notification bus was not ready"
            assert daemon.stdout.readline().strip().startswith(address)
            compositor, log = spawn_compositor(
                tmp, renderer="pixman", config_content="[notifications]\ndnd = false\n",
                env_extra={"REDIWM_FORCE_DBUS": "1",
                           "REDIWM_NATIVE_NOTIFICATION_TEST_PRIVATE": "1",
                           "DBUS_SESSION_BUS_ADDRESS": address})
            busctl = ["busctl", f"--address={address}"]
            wait_for(lambda: subprocess.run(busctl + ["status", NAME], capture_output=True, timeout=2).returncode == 0,
                     "private notice service did not acquire its name")
            with IPCClient(tmp) as ipc:
                def state():
                    try:
                        return ipc.get_notifications()
                    except IPCError as error:
                        if str(error) in ("Busy", "Unavailable", "NotificationsUnavailable"):
                            return None
                        raise

                empty = wait_for(state, "initial private notification snapshot")
                assert empty == {"toasts": [], "history": [], "dnd": False}, empty

                def post(replaces, summary, resident, transient, timeout):
                    reply = subprocess.check_output(busctl + [
                        "call", NAME, PATH, NAME, "Notify", "susssasa{sv}i",
                        "Native fixture", str(replaces), "", summary, "Synthetic body",
                        "2", "default", "Open", "2", "resident", "b", str(resident).lower(),
                        "transient", "b", str(transient).lower(), str(timeout)], text=True)
                    match = re.fullmatch(r"u\s+(\d+)\s*", reply)
                    assert match, reply
                    return int(match.group(1))

                def shown(id_, summary):
                    current = state()
                    if not current:
                        return None
                    record = next((r for r in current["toasts"] if r["id"] == id_ and r["summary"] == summary), None)
                    return (current, record) if record else None

                uid = post(0, "First", True, True, 20000)
                current, preview = wait_for(lambda: shown(uid, "First"), "applied preview was not observed")
                assert len(current["history"]) == 1 and len(current["toasts"]) == 1, current
                assert preview["resident"] and preview["transient"] and not preview["closing"], preview
                assert preview["expire_at_ms"] is not None and preview["body"] == "Synthetic body", preview

                assert post(uid, "Replacement", False, False, 20000) == uid
                current, preview = wait_for(lambda: shown(uid, "Replacement"), "replacement not observed")
                assert len(current["history"]) == 1 and not preview["resident"] and not preview["transient"], current
                ipc.move_cursor(32, 32)

                def folded():
                    current = state()
                    if current and not current["toasts"]:
                        assert len(current["history"]) == 1
                        assert not current["history"][0]["closed"], current
                        return current
                    return None

                wait_for(folded, "preview did not retire independently of the notification", timeout=8)
                subprocess.check_call(busctl + ["call", NAME, PATH, NAME, "CloseNotification", "u", str(uid)])

                def closed():
                    current = state()
                    if current:
                        return next((r for r in current["history"] if r["id"] == uid and r["closed"]), None)
                    return None

                record = wait_for(closed, "application close did not reach history")
                assert record["close_reason"] == 3, record
                print("PASS: real private D-Bus delivery, applied preview, replacement, fold and close history")
        finally:
            if compositor is not None:
                stop_process(compositor)
            if log is not None:
                log.close()
            stop_process(daemon)


if __name__ == "__main__":
    run()
