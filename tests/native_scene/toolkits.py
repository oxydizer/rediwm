"""Native Wayland toolkit smoke tests in the disposable nested session."""
from pathlib import Path
import sys


def qt_entry():
    from PySide6.QtGui import QClipboard, QKeySequence, QShortcut
    from PySide6.QtWidgets import QApplication, QLineEdit
    app = QApplication([])
    entry = QLineEdit()
    entry.textChanged.connect(lambda value: print("text", value, flush=True))
    entry.returnPressed.connect(app.quit)
    selection = QClipboard.Mode.Selection

    def read_selection():
        print("primary", app.clipboard().text(selection), flush=True)

    def write_selection():
        app.clipboard().setText("Qt primary", selection)
        app.sync()
        print("published", flush=True)

    QShortcut(QKeySequence("F6"), entry, read_selection)
    QShortcut(QKeySequence("F7"), entry, write_selection)
    entry.show()
    entry.setFocus()
    sys.exit(app.exec())


def start_window(ui, identity, launch, args, **env):
    from desktop import window_ids
    from desktop_zoom import wait_for
    from seat import Observer
    before = window_ids(ui, identity)
    app = Observer(launch(args, **env))
    added = wait_for(lambda: window_ids(ui, identity) - before, f"{args} did not map on the nested socket", timeout=8)
    chip, = added
    return app, chip


def exercise(ipc, identity, root, launch, child):
    from desktop import control, window_ids
    from desktop_zoom import wait_for
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    env = dict(WAYLAND_DISPLAY=child, XDG_DATA_DIRS="/usr/share",
               DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-session-bus",
               GDK_BACKEND="wayland", GTK_A11Y="none", NO_AT_BRIDGE="1",
               GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo", QT_QPA_PLATFORM="wayland")

    def start(args, **extra):
        return start_window(ui, identity, launch, args, **env, **extra)

    wait_for(lambda: not window_ids(ui, identity), "unexpected client before toolkit tests")
    gtk_command = [sys.executable, Path(__file__).resolve().parents[1] / "clipboard_gtk_client.py"]
    gtk, gtk_chip = start(gtk_command)
    gtk.expect("created")
    control(ipc, 47)
    gtk.expect("pasted-none")
    value = "café 雪"
    gtk.process.stdin.write("copy " + value + "\n")
    gtk.process.stdin.flush()
    gtk.expect("copied")
    qt, qt_chip = start([sys.executable, Path(__file__).resolve()])
    ui.client_click(identity, qt_chip)
    control(ipc, 47)
    qt.expect("text " + value)
    control(ipc, 30)
    ipc.key_down_up(48)
    qt.expect("text b")
    control(ipc, 30)
    control(ipc, 46)
    # Explicitly publish both values before handing focus back. Whether
    # QLineEdit keeps its implicit selection on blur is toolkit policy.
    ipc.key_down_up(65)
    qt.expect("published")
    ui.client_click(identity, gtk_chip)
    control(ipc, 47)
    gtk.expect("pasted 1 bytes: 'b'")
    primary, primary_chip = start(gtk_command, CLIPBOARD_SELECTION="primary")
    primary.expect("created")
    ui.client_click(identity, primary_chip)
    # Wait for GTK to process a real key event before asking it to
    # publish. Its stdin and Wayland event sources run independently.
    control(ipc, 47)
    primary.expect("pasted 10 bytes: 'Qt primary'")
    primary.process.stdin.write("copy GTK primary\n")
    primary.process.stdin.flush()
    primary.expect("copied")
    ui.client_click(identity, qt_chip)
    ipc.key_down_up(64)  # F6 reads the primary selection through Qt.
    qt.expect("primary GTK primary")
    ipc.key_down_up(65)  # F7 replaces only the primary selection.
    qt.expect("published")
    ui.client_click(identity, primary_chip)
    control(ipc, 47)
    primary.expect("pasted 10 bytes: 'Qt primary'")
    ui.client_click(identity, gtk_chip)
    control(ipc, 47)
    gtk.expect("pasted 1 bytes: 'b'")
    primary.process.stdin.write("quit\n")
    primary.process.stdin.flush()
    assert primary.process.wait(timeout=5) == 0
    print("Native primary passed: independent GTK and Qt transfers with clipboard preserved")
    gtk.process.stdin.write("quit\n")
    gtk.process.stdin.flush()
    assert gtk.process.wait(timeout=5) == 0
    wait_for(lambda: window_ids(ui, identity) == {qt_chip}, "GTK client did not close")
    ipc.key_down_up(28)
    assert qt.process.wait(timeout=5) == 0
    wait_for(lambda: not window_ids(ui, identity), "Qt client did not close")
    dialog, _ = start(["zenity", "--entry"])
    ipc.key_down_up(30)
    ipc.key_down_up(28)
    dialog.expect("a")
    assert dialog.process.wait(timeout=5) == 0
    wait_for(lambda: not window_ids(ui, identity), "GTK 4 dialog did not close")
    print("Native toolkits passed: GTK 3 and Qt 6 clipboard round trip, GTK 4 entry and exit")


def x11_command(sockets, fixture):
    # Give the X11 process only our listener. Its abstract socket namespace
    # and /tmp are private, so :1 cannot resolve to a host X server.
    return ["bwrap", "--unshare-net", "--die-with-parent", "--ro-bind", "/usr", "/usr",
           "--ro-bind", "/etc", "/etc", "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib", "/lib64",
           "--symlink", "usr/bin", "/bin", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp",
           "--ro-bind", sockets, "/tmp/.X11-unix", "--ro-bind", fixture, "/tmp/client.py", "--chdir", "/tmp",
           "--setenv", "DISPLAY", ":1", "--setenv", "HOME", "/tmp", "--setenv", "TMPDIR", "/tmp",
           "--setenv", "XDG_RUNTIME_DIR", "/tmp", sys.executable, "/tmp/client.py"]


def start_gtk_x11(ui, identity, root, launch, sockets, name):
    from desktop import window_ids
    from desktop_zoom import wait_for
    wait_for(lambda: not window_ids(ui, identity), "previous X window remained on taskbar")
    fixture = Path(__file__).resolve().parents[1] / name
    gtk, owner = start_window(ui, identity, launch, x11_command(sockets, fixture),
                              GDK_BACKEND="x11", XDG_DATA_DIRS="/usr/share", GSETTINGS_BACKEND="memory",
                              DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-session-bus",
                              GTK_A11Y="none", NO_AT_BRIDGE="1")
    gtk.expect("created")
    return gtk, owner


def x11_menu(ipc, identity, root, launch, sockets, listener):
    from desktop import window_ids
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    gtk, owner = start_gtk_x11(ui, identity, root, launch, sockets, "xwayland_gtk_client.py")
    owner_id = listener.expect("mapped GtkXwaylandFixture").split()[2]
    first = len(listener.events)
    for cycle in range(2):
        ipc.key_down_up(68)  # F10 opens the GTK menu from its owner.
        gtk.expect("menu-mapped")
        ipc.wait_for_frame()
        assert window_ids(ui, identity) == {owner}, "GTK popup received its own taskbar entry"
        ipc.key_down_up(1)
        gtk.expect("menu-hidden")
        # The GTK hide callback can precede the X ungrab and unmap.
        # Wait for a subsequent property change on the same connection.
        marker = f"menu-dismissed-{cycle}"
        gtk.process.stdin.write(f"xwm-barrier {marker}\n")
        gtk.process.stdin.flush()
        listener.expect(f"mapped GtkXwaylandFixture {owner_id} {marker}")
    gtk.process.stdin.write("quit\n")
    gtk.process.stdin.flush()
    assert gtk.process.wait(timeout=5) == 0
    listener.expect(f"closed {owner_id}")
    assert all(line.split()[2] == owner_id for line in listener.events[first:] if line.startswith("mapped ")), listener.events
    print("Native GTK menu passed: keyboard opening, Escape, reopening and window list isolation")


def x11_dialogs(ipc, identity, root, launch, sockets, listener):
    from desktop import window_ids
    from desktop_zoom import wait_for
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    gtk, owner = start_gtk_x11(ui, identity, root, launch, sockets, "xwayland_gtk_dialog_client.py")
    owner_id = listener.expect("mapped GtkXwaylandDialogFixture").split()[2]

    def command(value, expected):
        gtk.process.stdin.write(value + "\n")
        gtk.process.stdin.flush()
        gtk.expect(expected)

    def key(target):
        ipc.key_down_up(64)
        gtk.expect(target + "-key F6")

    def open_dialog():
        command("dialog", "dialog-mapped")
        dialog_id = listener.expect("mapped").split()[2]
        assert dialog_id != owner_id
        key("dialog")
        assert window_ids(ui, identity) == {owner}, "transient received its own taskbar entry"
        return dialog_id

    key("owner")
    dialog_id = open_dialog()
    # Cycling back to the owner of a modal dialog must leave keyboard
    # input with the dialog. GTK reports delivery on the receiving widget.
    def cycle():
        ipc.key(56, True)
        ipc.key_down_up(15)
        ipc.key(56, False)

    before = len(gtk.events)
    cycle()
    key("dialog")
    assert "dialog-blurred" not in gtk.events[before:], gtk.events
    command("modeless", "dialog-modeless")
    cycle()
    gtk.expect("dialog-blurred")
    key("owner")
    command("modal", "dialog-modal")
    gtk.expect("dialog-focused")
    key("dialog")
    command("detach_dialog", "dialog-detached")
    wait_for(lambda: len(window_ids(ui, identity)) == 2, "detached dialog did not gain a taskbar entry")
    command("attach_dialog", "dialog-attached")
    wait_for(lambda: window_ids(ui, identity) == {owner}, "dialog did not rejoin its owner")
    ui.client_click(identity, owner)
    gtk.expect("dialog-blurred")
    ui.client_click(identity, owner)
    gtk.expect("dialog-focused")
    key("dialog")
    ipc.key(56, True)
    ipc.key_down_up(62)
    ipc.key(56, False)
    gtk.expect("dialog-destroyed")
    listener.expect(f"closed {dialog_id}")
    key("owner")
    dialog_id = open_dialog()
    command("destroy_owner", "owner-destroyed")
    listener.expect(f"closed {owner_id}")
    def independent():
        entries = window_ids(ui, identity)
        return len(entries) == 1 and owner not in entries

    wait_for(independent, "surviving dialog did not become independent")
    key("dialog")
    command("close_dialog", "dialog-destroyed")
    listener.expect(f"closed {dialog_id}")
    assert gtk.process.wait(timeout=5) == 0
    print("Native X11 dialogs passed: GTK ownership, grouped restore, focus return and owner destruction")


def x11_selections(ipc, identity, root, launch, child, sockets):
    from desktop import control, window_ids
    from desktop_zoom import wait_for
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    fixture = Path(__file__).resolve().parents[1] / "clipboard_gtk_client.py"
    x11 = x11_command(sockets, fixture)

    def copy(app, text):
        app.process.stdin.write(f"copy {text}\n")
        app.process.stdin.flush()
        app.expect("copied")

    def finish(app):
        app.process.stdin.write("quit\n")
        app.process.stdin.flush()
        assert app.process.wait(timeout=5) == 0

    for selection in ("clipboard", "primary"):
        env = dict(CLIPBOARD_SELECTION=selection, XDG_DATA_DIRS="/usr/share", GSETTINGS_BACKEND="memory",
                   DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-session-bus", GTK_A11Y="none", NO_AT_BRIDGE="1")
        wait_for(lambda: not window_ids(ui, identity), "stale taskbar entry before clipboard test")
        native, native_chip = start_window(ui, identity, launch, [sys.executable, fixture],
                                           WAYLAND_DISPLAY=child, GDK_BACKEND="wayland", **env)
        native.expect("created")
        control(ipc, 47)
        native.expect("pasted-none")
        copy(native, "from Wayland")
        legacy, legacy_chip = start_window(ui, identity, launch, x11, GDK_BACKEND="x11", **env)
        legacy.expect("created")
        ui.client_click(identity, legacy_chip)
        control(ipc, 47)
        legacy.expect("pasted 12 bytes: 'from Wayland'")
        copy(legacy, "from X11")
        ui.client_click(identity, native_chip)
        control(ipc, 47)
        native.expect("pasted 8 bytes: 'from X11'")
        if selection == "clipboard":
            # These payloads exceed a pipe buffer. The receiver checks
            # the full length and reports the first 80 characters.
            payload = "Wayland!" * 25000
            copy(native, payload)
            legacy.process.stdin.write("paste\n")
            legacy.process.stdin.flush()
            legacy.expect("pasted-none")  # No data while Wayland has focus.
            ui.client_click(identity, legacy_chip)
            control(ipc, 47)
            legacy.expect(f"pasted {len(payload)} bytes: {payload[:80]!r}")
            payload = "X11!" * 50000
            copy(legacy, payload)
            ui.client_click(identity, native_chip)
            control(ipc, 47)
            native.expect(f"pasted {len(payload)} bytes: {payload[:80]!r}")
        finish(legacy)
        finish(native)
        print(f"Native Xwayland {selection} passed: GTK text in both directions across focus changes")


if __name__ == "__main__":
    qt_entry()
