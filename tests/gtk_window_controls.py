#!/usr/bin/env python3
"""Test real GSettings without changing the user's layout or using their bus."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run(fixture):
    schema = "org.gnome.desktop.wm.preferences"
    with tempfile.TemporaryDirectory(prefix="rediwm-gtk-controls-") as directory:
        root = Path(directory)
        config = root / "config"
        schemas = root / "schemas"
        schemas.mkdir()
        (schemas / "test.gschema.xml").write_text(f"""<schemalist>
          <schema id="{schema}" path="/org/gnome/desktop/wm/preferences/">
            <key name="button-layout" type="s"><default>':minimize,maximize,close'</default></key>
          </schema></schemalist>
        """)
        env = dict(os.environ, XDG_CONFIG_HOME=str(config), GSETTINGS_BACKEND="keyfile",
                   GSETTINGS_SCHEMA_DIR=str(schemas), DBUS_SESSION_BUS_ADDRESS="")
        subprocess.run(["glib-compile-schemas", str(schemas)], check=True, env=env)
        backup = config / "rediwm/gtk-window-controls.backup"

        def mode(name):
            subprocess.run([fixture, str(config), name], check=True, env=env)

        def layout():
            return subprocess.check_output(["gsettings", "get", schema, "button-layout"], env=env, text=True).strip()

        def set_layout(value):
            subprocess.run(["gsettings", "set", schema, "button-layout", value], check=True, env=env)

        mode("buttons")
        assert not config.exists()
        mode("border")
        assert layout() == "':close'"
        assert backup.read_text() == "0"
        mode("border")
        assert backup.read_text() == "0"
        mode("buttons")
        assert layout() == "':minimize,maximize,close'"
        assert not backup.exists()
        assert "button-layout" not in (config / "glib-2.0/settings/keyfile").read_text()
        print("PASS: Border publishes Close only; Buttons resets an unset user override")

        set_layout("close:minimize,maximize")
        mode("border")
        assert layout() == "':close'"
        assert backup.read_text() == "1close:minimize,maximize"
        mode("buttons")
        assert layout() == "'close:minimize,maximize'"
        assert not backup.exists()
        print("PASS: Buttons restores an explicit custom layout")

        mode("border")
        set_layout("minimize:close")
        mode("buttons")
        assert layout() == "'minimize:close'"
        assert not backup.exists()
        print("PASS: Buttons leaves a newer external layout alone")

        set_layout(":close")
        mode("border")
        assert not backup.exists()
        mode("buttons")
        assert layout() == "':close'"
        print("PASS: An existing Close-only layout is not managed")


if __name__ == "__main__":
    run(sys.argv[1])
