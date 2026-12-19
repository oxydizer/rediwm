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


def exercise(ipc, identity, root, launch, child):
    from desktop import control, window_ids
    from desktop_zoom import wait_for
    from seat import Observer
    from ui_driver import UIDriver
    ui = UIDriver(ipc)
    env = dict(WAYLAND_DISPLAY=child, XDG_DATA_DIRS="/usr/share",
               DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-session-bus",
               GDK_BACKEND="wayland", GTK_A11Y="none", NO_AT_BRIDGE="1",
               GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo", QT_QPA_PLATFORM="wayland")

    def start(args, **extra):
        before = window_ids(ui, identity)
        app = Observer(launch(args, **env, **extra))
        added = wait_for(lambda: window_ids(ui, identity) - before, f"{args} did not map on the nested socket", timeout=8)
        chip, = added
        return app, chip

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


if __name__ == "__main__":
    qt_entry()
