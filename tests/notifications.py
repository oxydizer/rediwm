#!/usr/bin/env python3
"""Integration tests for notifications daemon, D-Bus service, and IPC."""
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import tempfile
import time

from PIL import Image

# The native fixture imports its seat helper as a sibling module.
if os.environ.get("REDIWM_TEST_BACKEND") == "clint":
    sys.path.insert(0, str(Path(__file__).resolve().parent / "native_scene"))

from ipc_client import IPCClient, spawn_compositor, stop_process
from desktop_zoom import build_client
from ui_driver import UIDriver
from xwayland_support import wayland_display_name

NAME = "org.freedesktop.Notifications"
PATH = "/org/freedesktop/Notifications"
IFACE = "org.freedesktop.Notifications"


def bus_call(member: str, signature: str = "", *args, check: bool = True):
    cmd = ["busctl", "--user", "--timeout=5", "call", NAME, PATH, IFACE, member]
    if signature:
        cmd.append(signature)
        cmd.extend(str(a) for a in args)
    return subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=check)


def wait_for(predicate, description: str, timeout: float = 5.0, interval: float = 0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        res = predicate()
        if res:
            return res
        time.sleep(interval)
    raise TimeoutError(f"Timed out waiting for: {description}")


def check_live_icon_reload(ipc, tmp_dir):
    icon = tmp_dir / "notification-icon.png"
    shot = tmp_dir / "notification-icon-shot.png"
    original = (219, 37, 151)
    Image.new("RGB", (40, 40), original).save(icon)
    bus_call("Notify", "susssasa{sv}i", "Downloads", 0,
             icon, "Download Complete",
             "ubuntu-24.04.iso has finished downloading.", 0, 0, 0)

    def has_icon(color):
        shot.unlink(missing_ok=True)
        ipc.screenshot(str(shot))
        with Image.open(shot) as image:
            colors = image.convert("RGB").getcolors(image.width * image.height)
            return any(count > 100 and all(abs(a - b) <= 2 for a, b in zip(rgb, color))
                       for count, rgb in colors)

    wait_for(lambda: has_icon(original), "original notification icon")
    live_id = ipc.get_notifications()["toasts"][0]["id"]
    for theme_id, color in (("gold", (41, 205, 119)), ("rediwm-dark", (34, 183, 227))):
        Image.new("RGB", (40, 40), color).save(icon)
        ipc.action("theme.apply", {"id": theme_id})
        wait_for(lambda: has_icon(color), f"notification icon refreshed for {theme_id}")
        assert ipc.get_notifications()["toasts"][0]["id"] == live_id
    return live_id


def check_follows_taskbar(ipc, config_path):
    """A preview follows its bell to each taskbar edge."""
    def notify():
        return int(bus_call("Notify", "susssasa{sv}i", "Mail", 0, "", "Stays",
                            "until closed", 0, 0, 0).stdout.split()[1])

    def placed(edge):
        out = ipc.get_outputs()[0]
        bar = next(p for p in ipc.list_panels()["panels"] if p["name"] == "taskbar")["box"]
        beside = bar["height"] > bar["width"]
        actual = (("left" if bar["x"] == out["x"] else "right") if beside
                  else "top" if bar["y"] == out["y"] else "bottom")
        if actual != edge:
            return False
        bell = UIDriver(ipc).panel_target("taskbar", "tray_notifications")["global_box"]
        x = bell["x"] + bell["width"] // 2
        y = bell["y"] + bell["height"] // 2
        if edge == "top":
            y = bar["y"] + bar["height"] + 20
        elif edge == "bottom":
            y = bar["y"] - 20
        elif edge == "left":
            x = bar["x"] + bar["width"] + 20
        else:
            x = bar["x"] - 20
        return ipc.hit_test(x, y)["target_type"] == "toast"

    config = config_path.read_text()
    assert config.count("[compositor]\n") == 1 and "taskbar_position" not in config, config
    for edge in ("bottom", "top", "right", "left", "bottom"):
        uid = notify()
        config_path.write_text(config.replace("[compositor]\n", f'[compositor]\ntaskbar_position = "{edge}"\n'))
        ipc.reload_config()
        wait_for(lambda: placed(edge), f"preview follows bell to {edge}")
        bus_call("CloseNotification", "u", uid)
        wait_for(lambda: not ipc.get_notifications()["toasts"], "notification closed")
    config_path.write_text(config)
    ipc.reload_config()
    for theme_id, edge in (("gold", "top"), ("rediwm-dark", "bottom")):
        uid = notify()
        ipc.action("theme.apply", {"id": theme_id})
        wait_for(lambda: placed(edge), f"preview follows bell with {theme_id} theme")
        bus_call("CloseNotification", "u", uid)
        wait_for(lambda: not ipc.get_notifications()["toasts"], "notification closed")
    ipc.clear_notifications("all")


def check_preview_retirement(ipc):
    """A resident notification remains active after its presentation folds."""
    ipc.clear_notifications("all")
    ipc.move_cursor(32, 32)
    first = int(bus_call("Notify", "susssasa{sv}i", "Preview", 0, "", "First", "Retained",
                         0, 0, 0).stdout.split()[1])
    second = int(bus_call("Notify", "susssasa{sv}i", "Preview", 0, "", "Second", "Retained",
                          0, 0, 0).stdout.split()[1])
    assert first != second
    assert len(ipc.get_notifications()["toasts"]) == 2
    wait_for(lambda: any(w.get("label") == "Second" for w in UIDriver(ipc).widgets("toast")), "latest preview")
    wait_for(lambda: not UIDriver(ipc).widgets("toast"), "preview folded", timeout=7)
    state = ipc.get_notifications()
    assert {t["id"] for t in state["toasts"]} == {first, second}, state
    assert {h["id"] for h in state["history"]} == {first, second}, state
    bell = UIDriver(ipc).panel_target("taskbar", "tray_notifications")["global_box"]
    ipc.click_at(bell["x"] + bell["width"] // 2, bell["y"] + bell["height"] // 2)
    time.sleep(0.3)
    third = int(bus_call("Notify", "susssasa{sv}i", "Preview", 0, "", "Third", "In center",
                         0, 0, 0).stdout.split()[1])
    assert third in {h["id"] for h in ipc.get_notifications()["history"]}
    assert not UIDriver(ipc).widgets("toast")
    ipc.click_at(bell["x"] + bell["width"] // 2, bell["y"] + bell["height"] // 2)
    ipc.clear_notifications("all")
    wait_for(lambda: not ipc.get_notifications()["toasts"], "active records cleared")
    

def check_center_actions(ipc, tmp_dir, quiet=False):
    """Invoke a current application action from the history deck, not from a toast."""
    ipc.clear_notifications("all")
    ipc.set_dnd(quiet)
    bus = bus_call("Notify", "susssasa{sv}i", "Action app", 0, "", "Ready", "Open the job",
                   2, "old", "Old action", 0, 0)
    uid = int(bus.stdout.split()[1])
    if quiet:
        assert not ipc.get_notifications()["toasts"]
        assert not UIDriver(ipc).widgets("toast")
    bell = UIDriver(ipc).panel_target("taskbar", "tray_notifications")["global_box"]
    x = bell["x"] + bell["width"] // 2
    by = bell["y"]
    ipc.click_at(x, by + bell["height"] // 2)

    def find_action():
        h = ipc.hit_test(x, by - 40)
        if h["target_type"] != "notification_center":
            return None
        left = int(x - h["local_x"])
        top = int(by - 40 - h["local_y"])
        for yy in range(max(0, top + 4), by - 12, 8):
            for xx in range(max(0, left + 10), left + 390, 18):
                target = ipc.hit_test(xx, yy)
                if target["target_type"] == "notification_center" and target.get("widget") == "notification_action":
                    return xx, yy
        return None

    wait_for(find_action, "live application action in the center")
    assert not UIDriver(ipc).widgets("toast"), "opening center left a preview"
    # Replace the card while the center is open. The same UI slot must use
    # the current action, not the key from the retired version.
    replacement = bus_call("Notify", "susssasa{sv}i", "Action app", uid, "", "Updated", "Review the job",
                           2, "review", "Review", 0, 0)
    assert int(replacement.stdout.split()[1]) == uid
    log = tmp_dir / "center-action-signal.log"
    with log.open("w") as output:
        monitor = subprocess.Popen(["dbus-monitor", "--session",
                                    f"type='signal',interface='{IFACE}',member='ActionInvoked'"],
                                   stdout=output, stderr=subprocess.DEVNULL)
        try:
            time.sleep(0.2)
            target = wait_for(find_action, "replacement action")
            ipc.click_at(*target)
            wait_for(lambda: f"uint32 {uid}" in log.read_text() and 'string "review"' in log.read_text(),
                     "correct current D-Bus action", timeout=3)
        finally:
            monitor.terminate()
            monitor.wait(timeout=2)
    wait_for(lambda: not ipc.get_notifications()["toasts"], "nonresident action retired")
    assert any(h["id"] == uid and h["closed"] for h in ipc.get_notifications()["history"])
    assert find_action() is None, "retired action was still present"
    if quiet:
        timed = bus_call("Notify", "susssasa{sv}i", "Action app", 0, "", "Quiet timeout", "Expires silently",
                         2, "review", "Review", 0, 2000)
        timed_id = int(timed.stdout.split()[1])
        # Establish that the action really was present while its explicit
        # timeout was live. The longer interval only gives the IPC hit scan
        # time to find it on slow hardware; expiry still occurs unaided.
        wait_for(find_action, "live timed quiet action")
        assert any(h["id"] == timed_id and not h["closed"]
                   for h in ipc.get_notifications()["history"]), "timed quiet action was never live"
        wait_for(lambda: any(h["id"] == timed_id and h["closed"] and h["close_reason"] == 1
                             for h in ipc.get_notifications()["history"]), "quiet notification expiry")
        # This remains an immediate assertion after model closure, not a
        # wait for a later scene frame to hide a stale action.
        assert find_action() is None, "expired quiet action was still present"
    ipc.click_at(x, by + bell["height"] // 2)
    ipc.clear_notifications("all")
    ipc.set_dnd(False)



def check_default_body_after_fold(ipc):
    """A live sender's default action survives folding and fires only on body click."""
    from gi.repository import Gio, GLib

    def connection():
        flags = (Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
                 Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION)
        return Gio.DBusConnection.new_for_address_sync(
            os.environ["DBUS_SESSION_BUS_ADDRESS"], flags, None, None)

    def post(conn, summary, timeout=-1, replaces=0, actions=None, transient=False):
        if actions is None:
            actions = ["default", ""]
        hints = {"transient": GLib.Variant("b", True)} if transient else {}
        args = GLib.Variant("(susssasa{sv}i)", (
            "Browser fixture", replaces, "", summary, "Synthetic body", actions, hints, timeout))
        result = conn.call_sync(NAME, PATH, IFACE, "Notify", args, GLib.VariantType.new("(u)"),
                                Gio.DBusCallFlags.NONE, 5000, None)
        return result.unpack()[0]

    def close(conn, uid):
        conn.call_sync(NAME, PATH, IFACE, "CloseNotification", GLib.Variant("(u)", (uid,)),
                       GLib.VariantType.new("()"), Gio.DBusCallFlags.NONE, 5000, None)

    def record(uid):
        return next((h for h in ipc.get_notifications()["history"] if h["id"] == uid), None)

    ipc.clear_notifications("all")
    ipc.set_dnd(False)
    ipc.move_cursor(32, 32)
    client, stranger = connection(), connection()
    actions, closes = [], []
    subscription = client.signal_subscribe(
        None, IFACE, "ActionInvoked", PATH, None, Gio.DBusSignalFlags.NONE,
        lambda _conn, _sender, _path, _iface, _name, args, _data: actions.append(args.unpack()), None)
    close_subscription = client.signal_subscribe(
        None, IFACE, "NotificationClosed", PATH, None, Gio.DBusSignalFlags.NONE,
        lambda _conn, _sender, _path, _iface, _name, args, _data: closes.append(args.unpack()), None)
    context = GLib.MainContext.default()

    def drain():
        while context.pending():
            context.iteration(False)
        return actions

    bell = UIDriver(ipc).panel_target("taskbar", "tray_notifications")["global_box"]
    x = bell["x"] + bell["width"] // 2
    by = bell["y"]
    center_open = False

    def matches(hit, widget, notification_id):
        return (hit["target_type"] == "notification_center" and
                hit.get("widget") == widget and hit.get("notification_id") == notification_id)

    def find(widget, notification_id):
        h = ipc.hit_test(x, by - 40)
        if h["target_type"] != "notification_center":
            return None
        left = int(x - h["local_x"])
        top = int(by - 40 - h["local_y"])
        for yy in range(max(0, top + 4), by - 12, 8):
            for xx in range(max(0, left + 10), left + 400, 12):
                # The expanded deck may grow upward while this scan runs.
                # Never infer the row identity from a previous panel origin.
                if matches(ipc.hit_test(xx, yy), widget, notification_id):
                    return xx, yy
        return None

    def select(widget, notification_id):
        point = find(widget, notification_id)
        if point is None:
            return None
        ipc.move_cursor(*point)
        # Pointer movement and another frame can also alter the panel geometry.
        # Recheck the exact current target before the single real click.
        hit = ipc.hit_test(*point)
        return (point, hit) if matches(hit, widget, notification_id) else None

    try:
        old = post(client, "Earlier", actions=[])
        uid = post(client, "Current default")
        assert uid != old
        wait_for(lambda: UIDriver(ipc).widgets("toast"), "actionable preview appears")
        wait_for(lambda: not UIDriver(ipc).widgets("toast"), "actionable preview folds", timeout=8)
        assert not record(uid)["closed"], "fold retired live default action"
        # Retained action is bound to the real persistent sender, not another
        # connection which happens to know the notification id.
        close(stranger, uid)
        assert not record(uid)["closed"]
        ipc.click_at(x, by + bell["height"] // 2)
        center_open = True
        wait_for(lambda: select("deck_toggle", uid), "grouped count-and-chevron hit for folded sender")
        ipc.click()
        wait_for(lambda: find("notification_dismiss", uid), "dismiss hit for folded sender")
        assert not drain(), "fold control invoked default"
        # The topmost body is reached through the actual pointer hit route.
        wait_for(lambda: select("notification_read", uid), "live folded card body hit")
        ipc.click()
        wait_for(lambda: (uid, "default") in drain(), "default action signal from body")
        assert actions.count((uid, "default")) == 1
        wait_for(lambda: record(uid)["closed"], "nonresident action closes")
        wait_for(lambda: (drain() is not None) and (uid, 2) in closes, "action emits close")
        assert closes.count((uid, 2)) == 1
        # The X is a separate control, even on a live grouped front card.
        dismissed = post(client, "Dismiss via X")
        before = ipc.get_notifications()["history"]
        assert before[-1]["id"] == dismissed and not before[-1]["closed"], before
        expected = {entry["id"] for entry in before} - {dismissed}
        # The deck can extend upward between scans. Select the actual
        # newest record's semantic X, not the first X from an earlier origin.
        dismiss, selected = wait_for(lambda: select("notification_dismiss", dismissed), "newest record X")
        assert matches(selected, "notification_dismiss", dismissed), selected
        ipc.click()
        try:
            wait_for(lambda: record(dismissed) is None, "X dismisses selected record")
        except TimeoutError as error:
            raise AssertionError(
                f"X at {dismiss} (hit {selected}) did not remove newest id {dismissed}; "
                f"expected remaining {sorted(expected)}, "
                f"actual {ipc.get_notifications()['history']}") from error
        remaining = {entry["id"] for entry in ipc.get_notifications()["history"]}
        assert remaining == expected, (dismissed, expected, remaining)
        wait_for(lambda: (drain() is not None) and (dismissed, 2) in closes, "X emits close")
        assert closes.count((dismissed, 2)) == 1, closes
        assert actions == [(uid, "default")], drain()
        print(f"PASS: X selected notification {selected['notification_id']} at {dismiss}; retained {sorted(remaining)}")
        # Explicit close and timed expiry must not leave stale action hits.
        ipc.clear_notifications("all")
        explicit = post(client, "Explicit close")
        foreign = post(stranger, "Foreign replacement", replaces=explicit)
        assert foreign != explicit and not record(explicit)["closed"]
        close(stranger, foreign)
        assert post(client, "Owner replacement", replaces=explicit) == explicit
        close(client, explicit)
        assert record(explicit)["closed"]
        timed = post(client, "Short named-only expiry", timeout=650, actions=["review", "Review"])
        wait_for(lambda: record(timed)["closed"], "explicit named-only expiry closes")
        timed_default = post(client, "Short default expiry", timeout=650)
        # The original sender remains connected. The preview deadline may
        # expire, but the real card action must still invoke that notification.
        time.sleep(0.85)
        assert not record(timed_default)["closed"], "default action expired with its toast"
        wait_for(lambda: select("notification_read", timed_default), "timed default card body")
        ipc.click()
        wait_for(lambda: (timed_default, "default") in drain(), "timed default remains actionable")
        wait_for(lambda: record(timed_default)["closed"], "timed default closes when invoked")
        transient = post(client, "Transient", transient=True)
        wait_for(lambda: record(transient)["closed"], "transient default expires", timeout=7)
        wait_for(lambda: select("notification_read", transient), "closed card body by ID")
        ipc.click()
        assert drain() == [(uid, "default"), (timed_default, "default")], actions
        ipc.clear_notifications("all")
        # More live default actions than max_visible remain bounded by
        # history, not by preview stacking.
        ids = [post(client, f"Message {i}") for i in range(8)]
        assert all(not record(i)["closed"] for i in ids)
        disconnected = post(stranger, "Owner disconnect")
        stranger.close_sync(None)
        wait_for(lambda: record(disconnected)["closed"], "owner disconnect retires action")
        assert record(disconnected)["close_reason"] == 4
        assert all(not record(i)["closed"] for i in ids)
        # Capacity is 50, so 51 further records retire the oldest retained id.
        for i in range(51):
            post(client, f"Bounded message {i}")
        wait_for(lambda: record(ids[0]) is None, "bounded history eviction")
        wait_for(lambda: (drain() is not None) and (ids[0], 1) in closes, "eviction emits close")
        assert closes.count((ids[0], 1)) == 1
        assert len(ipc.get_notifications()["history"]) == 50
        assert actions == [(uid, "default"), (timed_default, "default")], actions
        print("PASS: folded default action, isolated group control, expiry, transient, ownership, disconnect and eviction")
    finally:
        client.signal_unsubscribe(subscription)
        client.signal_unsubscribe(close_subscription)
        client.close_sync(None)
        if not stranger.is_closed():
            stranger.close_sync(None)
        if center_open:
            ipc.click_at(x, by + bell["height"] // 2)
        ipc.clear_notifications("all")

def check_quiet_promotion(ipc):
    ipc.set_dnd(True)
    quiet = bus_call("Notify", "susssasa{sv}i", "Quiet", 0, "", "Quiet first", "No preview",
                     2, "default", "Open", 0, 0)
    uid = int(quiet.stdout.split()[1])
    assert not ipc.get_notifications()["toasts"]
    ipc.set_dnd(False)
    promoted = bus_call("Notify", "susssasa{sv}i", "Quiet", uid, "", "Promoted", "Preview allowed",
                        2, "default", "Open", 0, 0)
    assert int(promoted.stdout.split()[1]) == uid
    assert [h["id"] for h in ipc.get_notifications()["history"]] == [uid]
    assert [t["id"] for t in ipc.get_notifications()["toasts"]] == [uid]
    bus_call("CloseNotification", "u", uid)
    wait_for(lambda: not ipc.get_notifications()["toasts"], "promoted notification closed")
    ipc.clear_notifications("all")


def check_notification_center(ipc):
    """The tray panel retains quiet notifications and unfolds older cards."""
    ipc.clear_notifications("all")
    ipc.set_dnd(True)
    try:
        for summary in ("Old", "Middle", "Newest"):
            bus_call("Notify", "susssasa{sv}i", "chat_app", 0, "", summary, "Retained in center", 0, 0, 5000)
        assert len(ipc.get_notifications()["history"]) == 3
        assert not ipc.get_notifications()["toasts"]
        bell = UIDriver(ipc).panel_target("taskbar", "tray_notifications")["global_box"]
        x = bell["x"] + bell["width"] // 2
        by = bell["y"]
        ipc.click_at(x, by + bell["height"] // 2)
        def pane():
            h = ipc.hit_test(x, by - 40)
            return h if h["target_type"] == "notification_center" else None
        hit = wait_for(pane, "notification center opens above bell")
        time.sleep(0.3)
        def find(widget):
            h = pane()
            if not h:
                return None
            left = int(x - h["local_x"])
            top = int(by - 40 - h["local_y"])
            for yy in range(max(0, top + 4), by - 12, 8):
                for xx in range(max(0, left + 10), left + 390, 18):
                    target = ipc.hit_test(xx, yy)
                    if target["target_type"] == "notification_center" and target.get("widget") == widget:
                        return xx, yy
            return None
        fold = wait_for(lambda: find("deck_toggle"), "collapsed deck")
        ipc.click_at(*fold)
        older = wait_for(lambda: find("notification_read"), "unfolded older card")
        ipc.click_at(*older)
        dismiss = wait_for(lambda: find("notification_dismiss"), "dismiss control")
        ipc.click_at(*dismiss)
        wait_for(lambda: len(ipc.get_notifications()["history"]) == 2, "individual dismissal")
        clear = wait_for(lambda: find("notifications_clear"), "clear all")
        ipc.click_at(*clear)
        wait_for(lambda: not ipc.get_notifications()["history"], "notification center cleared")
        ipc.click_at(x, by + bell["height"] // 2)
        wait_for(lambda: pane() is None, "center closed by tray bell")
    finally:
        ipc.set_dnd(False)
        ipc.clear_notifications("all")


def test_notifications(tmp_dir: Path):
    config = """
[notifications]
dnd = false
default_timeout_ms = 5000

[[notification_rules]]
app_name = "quiet_app"
mute = true

[[notification_rules]]
app_name = "vip_app"
urgency = 2
dnd_bypass = true
"""
    home = tmp_dir / "home"
    home.mkdir()
    compositor, log = spawn_compositor(
        tmp_dir,
        outputs="1",
        scale=os.environ.get("REDIWM_TEST_SCALE", "1"),
        config_content=config,
        env_extra={
            "REDIWM_FORCE_DBUS": "1", "HOME": str(home),
            "DBUS_SESSION_BUS_ADDRESS": os.environ["DBUS_SESSION_BUS_ADDRESS"],
            "XDG_CONFIG_HOME": str(tmp_dir / "config"),
            "XDG_DATA_HOME": str(tmp_dir / "data"),
            "XDG_CACHE_HOME": str(tmp_dir / "cache"),
        },
    )
    monitor_proc = None
    try:
        with IPCClient(tmp_dir) as ipc:
            # 1. Wait for compositor to claim org.freedesktop.Notifications
            print("1. Waiting for D-Bus name acquisition...")
            wait_for(
                lambda: subprocess.run(
                    ["busctl", "--user", "status", NAME],
                    capture_output=True
                ).returncode == 0,
                f"D-Bus service {NAME} registered",
                timeout=5.0,
            )

            if "--retention-only" in sys.argv:
                check_default_body_after_fold(ipc)
                return

            # 2. Test GetCapabilities
            print("2. Testing GetCapabilities...")
            res = bus_call("GetCapabilities")
            assert res.returncode == 0, res.stderr
            out = res.stdout.strip()
            for cap in ("actions", "body", "icon-static", "persistence"):
                assert cap in out, f"Capability '{cap}' not found in: {out}"

            # 3. Test GetServerInformation
            print("3. Testing GetServerInformation...")
            res = bus_call("GetServerInformation")
            assert res.returncode == 0, res.stderr
            out = res.stdout.strip()
            assert "rediwm" in out
            assert "rediwm" in out
            assert "0.1.0" in out
            assert "1.2" in out

            # Start background signal monitor
            monitor_proc = subprocess.Popen(
                ["dbus-monitor", "--session", f"type='signal',interface='{IFACE}'"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            time.sleep(0.1)

            # 4. Post first notification via D-Bus Notify
            # signature: susssasa{sv}i
            print("4. Testing Notify method...")
            # Named action keeps explicit timeout in this one-shot busctl fixture.
            # "test_app", replaces_id=0, icon="", summary="First Title", body="First Body", 2 actions ("review", "Review"), 0 hints, timeout=5000
            res = bus_call(
                "Notify",
                "susssasa{sv}i",
                "test_app",
                0,
                "",
                "First Title",
                "First Body",
                2,
                "review",
                "Review",
                0,
                5000,
            )
            assert res.returncode == 0, res.stderr
            m = re.search(r"u\s+(\d+)", res.stdout)
            assert m is not None, f"Could not parse notification id from: {res.stdout}"
            id1 = int(m.group(1))
            assert id1 == 1, f"Expected id 1, got {id1}"

            # Verify via IPC get_notifications
            notifs = ipc.get_notifications()
            assert len(notifs["toasts"]) == 1, notifs
            toast1 = notifs["toasts"][0]
            assert toast1["id"] == 1
            assert toast1["app_name"] == "test_app"
            assert toast1["summary"] == "First Title"
            assert toast1["body"] == "First Body"
            assert toast1["urgency"] == 1
            assert toast1["expire_at_ms"] is not None
            assert len(notifs["history"]) == 1
            assert notifs["history"][0]["id"] == 1

            # Test IPC wait condition notification_count
            ipc.wait_for(condition={"notification_count": {"count": 1}})

            # 5. Test in-place update via replaces_id
            print("5. Testing replaces_id...")
            res = bus_call(
                "Notify",
                "susssasa{sv}i",
                "test_app",
                id1,
                "",
                "Updated Title",
                "Updated Body",
                2,
                "review",
                "Review",
                0,
                5000,
            )
            assert res.returncode == 0, res.stderr
            m = re.search(r"u\s+(\d+)", res.stdout)
            assert m is not None and int(m.group(1)) == id1

            notifs = ipc.get_notifications()
            assert len(notifs["toasts"]) == 1
            assert notifs["toasts"][0]["summary"] == "Updated Title"
            assert notifs["toasts"][0]["body"] == "Updated Body"

            # 6. Test invoke_notification_action and ActionInvoked signal
            print("6. Testing invoke_notification_action and ActionInvoked signal...")
            ipc.invoke_notification_action(id1, "review")

            # Verify signal received by dbus-monitor
            def check_action_signal():
                poll = select.poll()
                poll.register(monitor_proc.stdout, select.POLLIN)
                while poll.poll(100):
                    line = monitor_proc.stdout.readline()
                    if "member=ActionInvoked" in line or "ActionInvoked" in line:
                        return True
                return False

            wait_for(check_action_signal, "ActionInvoked signal", timeout=3.0)

            # 7. Test dismiss_notification and NotificationClosed signal
            print("7. Testing dismiss_notification and NotificationClosed signal...")
            ipc.dismiss_notification(id1)

            def check_closed_signal():
                poll = select.poll()
                poll.register(monitor_proc.stdout, select.POLLIN)
                while poll.poll(100):
                    line = monitor_proc.stdout.readline()
                    if "member=NotificationClosed" in line or "NotificationClosed" in line:
                        return True
                return False

            wait_for(check_closed_signal, "NotificationClosed signal", timeout=3.0)

            # Wait for stack to be empty
            wait_for(
                lambda: len(ipc.get_notifications()["toasts"]) == 0,
                "Toasts stack empty after dismiss",
                timeout=3.0,
            )

            # 8. Test CloseNotification D-Bus method
            print("8. Testing CloseNotification method...")
            res = bus_call(
                "Notify",
                "susssasa{sv}i",
                "test_app",
                0,
                "",
                "Close Me",
                "Body",
                0,
                0,
                5000,
            )
            assert res.returncode == 0
            m = re.search(r"u\s+(\d+)", res.stdout)
            id2 = int(m.group(1))
            assert id2 == 2

            res = bus_call("CloseNotification", "u", id2)
            assert res.returncode == 0
            wait_for(
                lambda: len(ipc.get_notifications()["toasts"]) == 0,
                "Toasts stack empty after CloseNotification",
                timeout=3.0,
            )

            # 9. Test notification rules (mute=true for quiet_app)
            print("9. Testing notification rules: mute...")
            res = bus_call(
                "Notify",
                "susssasa{sv}i",
                "quiet_app",
                0,
                "",
                "Muted Notification",
                "Should not show toast",
                0,
                0,
                5000,
            )
            assert res.returncode == 0
            # Muted notification does not appear in active toasts stack, but is in history
            notifs = ipc.get_notifications()
            assert len(notifs["toasts"]) == 0
            in_hist = any(h["app_name"] == "quiet_app" for h in notifs["history"])
            assert in_hist, "quiet_app record not found in history"

            # 10. Test notification rules (urgency=2, dnd_bypass for vip_app)
            print("10. Testing notification rules: critical / dnd_bypass...")
            res = bus_call(
                "Notify",
                "susssasa{sv}i",
                "vip_app",
                0,
                "",
                "VIP Urgent Notice",
                "Critical urgency",
                0,
                0,
                1000,  # even with 1000ms timeout, urgency 2 must not expire
            )
            assert res.returncode == 0
            m = re.search(r"u\s+(\d+)", res.stdout)
            id_vip = int(m.group(1))

            notifs = ipc.get_notifications()
            assert len(notifs["toasts"]) == 1
            vip_toast = notifs["toasts"][0]
            assert vip_toast["id"] == id_vip
            assert vip_toast["urgency"] == 2
            assert vip_toast["expire_at_ms"] is None, "Critical notification must not have expire_at_ms"

            # 11. Test DND Mode toggle
            print("11. Testing DND mode...")
            ipc.set_dnd(True)
            notifs = ipc.get_notifications()
            assert notifs["dnd"] is True
            # vip_app toast survived DND because it is critical (urgency=2) and dnd_bypass
            assert len(notifs["toasts"]) == 1

            # Normal notification during DND is suppressed
            res = bus_call(
                "Notify",
                "susssasa{sv}i",
                "chat_app",
                0,
                "",
                "DND Chat",
                "Should be suppressed",
                0,
                0,
                5000,
            )
            assert res.returncode == 0
            notifs = ipc.get_notifications()
            assert len(notifs["toasts"]) == 1  # only vip_app still visible
            in_hist = any(h["summary"] == "DND Chat" for h in notifs["history"])
            assert in_hist, "DND Chat record not in history"

            ipc.set_dnd(False)
            assert ipc.get_notifications()["dnd"] is False

            # 12. Test clear_notifications
            print("12. Testing clear_notifications...")
            ipc.clear_notifications("all")
            notifs = ipc.get_notifications()
            assert len(notifs["history"]) == 0
            wait_for(
                lambda: len(ipc.get_notifications()["toasts"]) == 0,
                "Toasts stack empty after clear_notifications",
                timeout=3.0,
            )

            print("12a. Testing that a visible toast follows the taskbar...")
            check_follows_taskbar(ipc, tmp_dir / "rediwm-config.toml")

            # A focused fullscreen window (a game) holds normal toasts like
            # DND; critical ones still show, and leaving fullscreen ends it.
            print("12b. Testing game_dnd with a fullscreen window...")
            build_client(tmp_dir)
            client_env = dict(os.environ, XDG_RUNTIME_DIR=str(tmp_dir),
                              WAYLAND_DISPLAY=wayland_display_name(tmp_dir))
            client_env.pop("DISPLAY", None)
            # The client commits a new state only when told to, so each check
            # between a request and its commit is certain to run there.
            client_env["REDIWM_TEST_COMMANDS"] = "1"
            game_log = tmp_dir / "game.log"
            with game_log.open("w") as out:
                game = subprocess.Popen([str(tmp_dir / "client")], env=client_env, stdin=subprocess.PIPE,
                                        stdout=out, stderr=subprocess.DEVNULL, text=True)

            def command(line):
                game.stdin.write(line + "\n")
                game.stdin.flush()

            def hold_commits():
                holding = game_log.read_text().count("holding")
                command("hold")
                wait_for(lambda: game_log.read_text().count("holding") > holding, "client holding commits")
                return game_log.read_text().count("configure held")

            def wait_held(before):
                wait_for(lambda: game_log.read_text().count("configure held") > before, "configure held by the client")

            def adaptive_sync():
                """Follows the committed state, by the same rule as tearing (game.window)."""
                return ipc.get_outputs()[0]["adaptive_sync_wanted"]

            try:
                window = wait_for(lambda: next(iter(ipc.get_windows()), None), "game window mapped")
                ipc.focus_window(window["id"])
                assert not adaptive_sync(), "adaptive sync wanted for a windowed client"

                # Entering: asked for, not committed. Toasts are held already.
                held = hold_commits()
                ipc.fullscreen(window["id"])
                wait_for(lambda: ipc.get_windows()[0]["placement"] == "fullscreen", "window fullscreen")
                wait_held(held)
                bus_call("Notify", "susssasa{sv}i", "chat_app", 0, "", "Entering Game", "held", 0, 0, 5000)
                notifs = ipc.get_notifications()
                assert not notifs["toasts"], notifs["toasts"]
                assert any(h["summary"] == "Entering Game" for h in notifs["history"]), "held toast not in history"
                assert not adaptive_sync(), "adaptive sync did not wait for the fullscreen commit"
                command("release")
                wait_for(adaptive_sync, "adaptive sync after the fullscreen commit")

                bus_call("Notify", "susssasa{sv}i", "chat_app", 0, "", "Game Chat", "held", 0, 0, 5000)
                notifs = ipc.get_notifications()
                assert not notifs["toasts"], notifs["toasts"]
                assert any(h["summary"] == "Game Chat" for h in notifs["history"]), "held toast not in history"
                bus_call("Notify", "susssasa{sv}i", "vip_app", 0, "", "Game VIP", "shown", 0, 0, 5000)
                assert [t["summary"] for t in ipc.get_notifications()["toasts"]] == ["Game VIP"]

                # Leaving: asked for, not committed. Toasts show again already.
                held = hold_commits()
                ipc.fullscreen(window["id"])
                wait_for(lambda: ipc.get_windows()[0]["placement"] != "fullscreen", "window left fullscreen")
                wait_held(held)
                bus_call("Notify", "susssasa{sv}i", "chat_app", 0, "", "Leaving Game", "shown", 0, 0, 5000)
                assert "Leaving Game" in [t["summary"] for t in ipc.get_notifications()["toasts"]]
                assert adaptive_sync(), "adaptive sync did not wait for the windowed commit"
                command("release")
                wait_for(lambda: not adaptive_sync(), "adaptive sync after the windowed commit")
                bus_call("Notify", "susssasa{sv}i", "chat_app", 0, "", "After Game", "shown", 0, 0, 5000)
                assert "After Game" in [t["summary"] for t in ipc.get_notifications()["toasts"]]
            finally:
                game.terminate()
                game.wait(timeout=5)
            ipc.clear_notifications("all")
            wait_for(lambda: not ipc.get_notifications()["toasts"], "toasts cleared after game_dnd", timeout=3.0)
            wait_for(lambda: not ipc.get_windows(), "game window closed")

            # Exercise the actual card and close hit target, plus expiry on an idle output.
            print("13. Testing card rendering, pointer dismissal and idle expiry...")
            live_id = check_live_icon_reload(ipc, tmp_dir)
            # Theme and icon qualification may consume the temporary preview's
            # five-second hold, especially at fractional scale. Re-present the
            # same live record before testing its pointer close target.
            replacement = bus_call("Notify", "susssasa{sv}i", "Downloads", live_id,
                                   tmp_dir / "notification-icon.png", "Download Complete",
                                   "ubuntu-24.04.iso has finished downloading.", 0, 0, 0)
            assert int(replacement.stdout.split()[1]) == live_id
            wait_for(lambda: UIDriver(ipc).widgets("toast"), "re-presented live card")
            preview = os.environ.get("REDIWM_NOTIFICATION_PREVIEW")
            if preview:
                ipc.screenshot(path=str(Path(preview).resolve()))
            assert len(ipc.get_notifications()["toasts"]) == 1
            UIDriver(ipc).panel_click("toast", "toast/close")
            wait_for(lambda: not ipc.get_notifications()["toasts"], "pointer close")
            bus_call("Notify", "susssasa{sv}i", "Timer", 0, "", "Expires",
                     "No input or continuous repaint needed", 0, 0, 650)
            time.sleep(1.1)
            assert not ipc.get_notifications()["toasts"], "idle notification did not expire"

            print("14. Testing notification center decks and dismissal...")
            check_notification_center(ipc)
            print("15. Testing preview retirement independent of notification lifetime...")
            check_preview_retirement(ipc)
            print("16. Testing application actions inside the notification center...")
            check_center_actions(ipc, tmp_dir)
            print("17. Testing quiet application actions and silent expiry...")
            check_center_actions(ipc, tmp_dir, quiet=True)
            check_quiet_promotion(ipc)
            print("18. Testing default actions after preview folding...")
            check_default_body_after_fold(ipc)
            print("All notifications integration tests passed successfully!")

    finally:
        if monitor_proc is not None:
            monitor_proc.terminate()
            monitor_proc.communicate(timeout=2)
        stop_process(compositor)
        log.close()



def check_bus_eof(tmp_dir):
    """Retire a folded default action on EOF with no pending preview timer."""
    from gi.repository import Gio, GLib
    from xml.sax.saxutils import escape

    # Do not stop dbus-run-session's daemon or a session bus from the
    # environment. Start a second, owned daemon with no service directories.
    socket_path = tmp_dir / "notifier-bus"
    config_path = tmp_dir / "bus.conf"
    config_path.write_text(
        '<busconfig><type>session</type>'
        f'<listen>{escape("unix:path=" + str(socket_path))}</listen>'
        '<auth>EXTERNAL</auth><policy context="default">'
        '<allow send_destination="*"/><allow receive_sender="*"/>'
        '<allow own="*"/></policy></busconfig>')
    with (tmp_dir / "bus.log").open("w") as bus_log:
        daemon = subprocess.Popen(
            ["dbus-daemon", "--nofork", f"--config-file={config_path}", "--print-address=1"],
            stdout=subprocess.PIPE, stderr=bus_log, text=True)
        compositor = log = client = None
        try:
            assert daemon.stdout is not None
            if not select.select([daemon.stdout], [], [], 5)[0]:
                raise RuntimeError("private EOF fixture bus failed to start")
            address = daemon.stdout.readline().strip()
            assert address.startswith(f"unix:path={socket_path}"), address
            home = tmp_dir / "home"
            home.mkdir()
            compositor, log = spawn_compositor(
                tmp_dir, config_content="[notifications]\ndnd = false\n",
                env_extra={"REDIWM_FORCE_DBUS": "1", "DBUS_SESSION_BUS_ADDRESS": address,
                           "HOME": str(home), "XDG_CONFIG_HOME": str(tmp_dir / "config"),
                           "XDG_DATA_HOME": str(tmp_dir / "data"), "XDG_CACHE_HOME": str(tmp_dir / "cache")})
            with IPCClient(tmp_dir) as ipc:
                wait_for(lambda: subprocess.run(
                    ["busctl", f"--address={address}", "status", NAME],
                    capture_output=True, timeout=2).returncode == 0, "private EOF fixture service")
                flags = (Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
                         Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION)
                client = Gio.DBusConnection.new_for_address_sync(address, flags, None, None)
                client.set_exit_on_close(False)
                args = GLib.Variant("(susssasa{sv}i)", (
                    "Browser fixture", 0, "", "Idle default", "Disposable", ["default", ""], {}, -1))
                uid = client.call_sync(NAME, PATH, IFACE, "Notify", args, GLib.VariantType.new("(u)"),
                                       Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
                ipc.move_cursor(32, 32)
                wait_for(lambda: UIDriver(ipc).widgets("toast"), "EOF fixture preview")
                def folded_idle():
                    # Widget inspection retreats at the start of folding.
                    # The manager still owns the fading toast until folding
                    # completes; require its actual retirement as well.
                    state = ipc.get_notifications()
                    if state["toasts"] or UIDriver(ipc).widgets("toast"):
                        return None
                    return state

                idle_state = wait_for(folded_idle, "EOF fixture folded and scene retired", timeout=8)
                retained = next((h for h in idle_state["history"] if h["id"] == uid), None)
                assert retained is not None and not retained["closed"], idle_state
                assert not idle_state["toasts"], "hidden default kept a scene"

                def record():
                    return next(h for h in ipc.get_notifications()["history"] if h["id"] == uid)
                # Keep the sender connected until the daemon itself closes.
                # No mouse input or expiry is needed to retire the quiet action.
                stop_process(daemon)
                wait_for(lambda: record()["closed"], "idle bus EOF closes retained action")
                assert record()["close_reason"] == 4
                assert compositor.poll() is None, "bus EOF terminated compositor"
                print("PASS: private bus EOF retires an idle folded action without a preview timer")
        finally:
            if client is not None and not client.is_closed():
                client.close_sync(None)
            if compositor is not None:
                stop_process(compositor)
            if log is not None:
                log.close()
            if daemon.poll() is None:
                stop_process(daemon)


def main():
    if "--private" not in sys.argv:
        cmd = ["dbus-run-session", "--", sys.executable, __file__, "--private", *sys.argv[1:]]
        sys.exit(subprocess.call(cmd))

    with tempfile.TemporaryDirectory(prefix="rediwm-notif-test-") as td:
        test_notifications(Path(td))
    if "--retention-only" not in sys.argv:
        with tempfile.TemporaryDirectory(prefix="rediwm-notif-eof-") as td:
            check_bus_eof(Path(td))


if __name__ == "__main__":
    main()
