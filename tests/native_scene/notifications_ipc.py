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
import time
from tempfile import TemporaryDirectory
from xml.sax.saxutils import escape

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from ipc_client import IPCClient, IPCError, spawn_compositor, stop_process
from xwayland_support import wait_for

NAME = "org.freedesktop.Notifications"
PATH = "/org/freedesktop/Notifications"


def check_live_default(ipc, state, address):
    from gi.repository import Gio, GLib

    flags = (Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
             Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION)
    client = Gio.DBusConnection.new_for_address_sync(address, flags, None, None)
    try:
        def post(summary, actions, transient=False):
            hints = {"transient": GLib.Variant("b", True)} if transient else {}
            args = GLib.Variant("(susssasa{sv}i)", (
                "Browser fixture", 0, "", summary, "Synthetic body", actions, hints, 650))
            return client.call_sync(NAME, PATH, NAME, "Notify", args,
                                    GLib.VariantType.new("(u)"),
                                    Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]

        def record(uid):
            snapshot = state()
            return next((r for r in snapshot["history"] if r["id"] == uid), None) if snapshot else None

        def folded(uid):
            snapshot = state()
            if snapshot and not snapshot["toasts"]:
                entry = next(r for r in snapshot["history"] if r["id"] == uid)
                assert not entry["closed"], "live default retired with the preview"
                return entry

        def closed(uid):
            entry = record(uid)
            return entry if entry and entry["closed"] else None

        ipc.move_cursor(32, 32)
        uid = post("Short default", ["default", "Open"])
        def preview():
            snapshot = state()
            return next((r for r in snapshot["toasts"] if r["id"] == uid), None) if snapshot else None
        live = wait_for(preview, "default preview did not appear")
        assert live["expire_at_ms"] is None, live
        time.sleep(0.85)
        entry = wait_for(lambda: record(uid), "default record missing")
        assert not entry["closed"], entry
        wait_for(lambda: folded(uid), "default preview did not fold", timeout=8)
        print("PASS: timed default remains live after preview folding")
        named = post("Named only", ["review", "Review"])
        assert wait_for(lambda: closed(named), "named action did not expire")["close_reason"] == 1
        transient = post("Transient default", ["default", "Open"], True)
        assert wait_for(lambda: closed(transient), "transient action did not expire")["close_reason"] == 1
        entry = wait_for(lambda: record(uid), "retained default missing")
        assert not entry["closed"], entry
        client.close_sync(None)
        assert wait_for(lambda: closed(uid), "sender disconnect did not retire default")["close_reason"] == 4
        print("PASS: named-only and transient expiry, sender disconnect retirement")
    finally:
        if not client.is_closed():
            client.close_sync(None)


def run():
    os.environ["REDIWM_TEST_BACKEND"] = "clint"
    renderer = os.environ.get("REDIWM_TEST_RENDERER", "pixman")
    os.environ["REDIWM_TEST_RENDERER"] = renderer
    with TemporaryDirectory(prefix="rediwm-clint-notify-") as directory:
        tmp = Path(directory)
        address = f"unix:path={tmp}/notify-test-bus"
        # The Nix sandbox has no host /etc/dbus-1/session.conf. Keep this bus
        # entirely private, with no host service-activation directories.
        config = tmp / "notify-bus.conf"
        config.write_text(f"""<busconfig><type>session</type>
<listen>{escape(address)}</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*"/><allow receive_sender="*"/>
<allow own="*"/></policy></busconfig>""")
        daemon = subprocess.Popen(
            ["dbus-daemon", "--nofork", f"--config-file={config}", "--print-address=1"],
            stdout=subprocess.PIPE, text=True)
        compositor = log = None
        try:
            assert daemon.stdout is not None
            assert select.select([daemon.stdout], [], [], 5)[0], "private notification bus was not ready"
            assert daemon.stdout.readline().strip().startswith(address)
            compositor, log = spawn_compositor(
                tmp, renderer=renderer, config_content="[notifications]\ndnd = false\n",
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

                if "--retention-only" in sys.argv:
                    check_live_default(ipc, state, address)
                    return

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
