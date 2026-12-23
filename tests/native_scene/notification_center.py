"""Drive the real nested notification service and shared deck through inspection.

Run only under dbus-run-session; outer.py explicitly isolates the outer server.
The private bus receives real Notify, CloseNotification and ActionInvoked.
"""
import subprocess
import tempfile
import time
from desktop_zoom import wait_for
from ui_driver import UIDriver

NAME = "org.freedesktop.Notifications"
PATH = "/org/freedesktop/Notifications"


def exercise_notifications(ipc, identity, env):
    ui = UIDriver(ipc)

    def bus(*args, check=True):
        return subprocess.run(["busctl", "--user", "--no-pager", *args],
                              env=env, text=True, capture_output=True,
                              check=check, timeout=3)

    def call(member, signature="", *args):
        return bus("call", NAME, PATH, NAME, member, *([signature, *map(str, args)] if signature else [])).stdout

    wait_for(lambda: bus("status", NAME, check=False).returncode == 0,
             "native notification service did not acquire its private bus name", timeout=5)
    assert "actions" in call("GetCapabilities"), "native service lacks actions"

    def notify(title, replace=0):
        reply = call("Notify", "susssasa{sv}i", "Native test", replace, "",
                     title, "Body", 2, "open", "Open", 0, 20000)
        kind, value = reply.split()
        assert kind == "u"
        return int(value)

    def menu(kind):
        m = ui.client_snapshot(identity).get("menu")
        return m if m and m["kind"] == kind else None

    def row(role, notification_id=None, kind="notifications"):
        prefix = f"notifications/{role}/"
        def find():
            current = menu(kind)
            if not current:
                return None
            for item in reversed(current["rows"]):
                if item["id"].startswith(prefix):
                    value = int(item["id"].split("/")[2])
                    if notification_id is None or value == notification_id:
                        return item["id"]
            return None
        return wait_for(find, f"notification control missing: {role} {notification_id}", timeout=4)

    def click(role, notification_id=None):
        ui.client_click(identity, {"menu": row(role, notification_id)})

    earlier = notify("Earlier")
    newest = notify("Newest")
    assert earlier != newest
    wait_for(lambda: menu("notification-preview"), "nonmodal preview not presented")
    ui.client_click(identity, "taskbar/notifications")
    wait_for(lambda: menu("notifications"), "notification center did not open")
    click("deck_toggle", newest)
    row("notification_read", earlier)

    # Replacement retains the D-Bus ID and moves the record to the front.
    assert notify("Replaced", newest) == newest
    action = row("notification_action", newest << 32)
    with tempfile.TemporaryFile(mode="w+b") as output:
        monitor = subprocess.Popen(["dbus-monitor", "--session",
                                    f"type='signal',interface='{NAME}',member='ActionInvoked'"],
                                   env=env, stdout=output, stderr=subprocess.DEVNULL)
        try:
            time.sleep(.2)
            assert monitor.poll() is None, "D-Bus monitor failed to start"
            ui.client_click(identity, {"menu": action})

            def invoked():
                output.seek(0)
                contents = output.read().decode(errors="replace")
                return ("member=ActionInvoked" in contents and
                        f"uint32 {newest}" in contents and 'string "open"' in contents)

            wait_for(invoked, "native ActionInvoked signal not received", timeout=4)
        finally:
            monitor.terminate()
            monitor.wait(timeout=3)
    wait_for(lambda: menu("notifications") and all(not entry["id"].startswith(
        f"notifications/notification_action/{newest << 32}/")
        for entry in menu("notifications")["rows"]),
        "invoked action remained active")
    call("CloseNotification", "u", earlier)
    click("notifications_mark_all")
    click("notifications_clear")
    wait_for(lambda: menu("notifications") and not any(entry["id"].startswith(
        ("notifications/notification_read/", "notifications/deck_toggle/"))
        for entry in menu("notifications")["rows"]),
        "clear did not empty the deck")
    click("notifications_dnd")
    ipc.key_down_up(1)
    wait_for(lambda: ui.client_snapshot(identity).get("menu") is None,
             "Escape did not dismiss notification center")
    notify("Quiet")
    time.sleep(.3)
    assert ui.client_snapshot(identity).get("menu") is None, "DND showed a preview"
    ui.client_click(identity, "taskbar/notifications")
    wait_for(lambda: menu("notifications"), "quiet history is inaccessible")
    row("notification_read")
    print("PASS: private native notification bus, previews, deck, replacement, actions, DND and history")
