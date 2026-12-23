"""Headless production native Open With/default launch with isolated XDG data."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def run(probe):
    with tempfile.TemporaryDirectory(prefix="rediwm-native-open-") as directory:
        root = Path(directory)
        for sub in ("home", "config", "system/applications", "system/mime", "user/applications", "configdirs", "cwd"):
            (root / sub).mkdir(parents=True)
        marker = root / "opened.jsonl"
        terminal_marker = root / "terminal"
        script = root / "opener.py"
        script.write_text(
            "import sys,json,pathlib,os\n"
            f"with pathlib.Path({str(marker)!r}).open('a') as f:\n"
            "    f.write(json.dumps([sys.argv[1:], os.getcwd()])+'\\n')\n"
        )
        wrapper = root / "terminal-wrapper"
        wrapper.write_text(
            f"#!{sys.executable}\n"
            "import os,pathlib,sys\n"
            f"pathlib.Path({str(terminal_marker)!r}).touch()\n"
            "os.execv(sys.argv[1], sys.argv[1:])\n"
        )
        wrapper.chmod(0o700)
        # No host D-Bus or association data can be used by this fixture.
        for name, field, extra in (
            ("prior", "%F", ""),
            ("chosen", "%F", ""),
            ("single", "%f", ""),
            ("urls", "%U", ""),
            ("terminal", "%F", "Terminal=true\n"),
            ("cwd", "%F", f"Path={root / 'cwd'}\n"),
        ):
            desktop = root / "system/applications" / f"{name}.desktop"
            desktop.write_text(
                f"[Desktop Entry]\nType=Application\nName={name}\n"
                f'Exec="{sys.executable}" "{script}" {name} {field}\n'
                f"MimeType=text/plain;image/png;application/octet-stream;\n{extra}"
            )
        (root / "system/mime/globs2").write_text("50:text/plain:*.txt\n50:image/png:*.png\n")
        config = root / "config/mimeapps.list"
        config.write_text(
            "[Default Applications]\ntext/plain=prior.desktop;\nimage/png=prior.desktop;\n"
            "application/octet-stream=prior.desktop;\nx-scheme-handler/file=uri.desktop;\n"
        )
        text = root / 'home/a # name %.txt'
        second = root / 'home/another file.txt'
        png = root / 'home/b image.png'
        for file in (text, second, png):
            file.write_bytes(b"fixture")
        env = dict(os.environ, HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "config"),
                   XDG_DATA_HOME=str(root / "user"), XDG_CONFIG_DIRS=str(root / "configdirs"),
                   XDG_DATA_DIRS=str(root / "system"), REDIWM_TEST_NATIVE_TERMINAL=str(wrapper))
        env.pop("DBUS_SESSION_BUS_ADDRESS", None)

        def launch(expected, *args, cwd=None):
            marker.unlink(missing_ok=True)
            subprocess.run([probe, *map(str, args)], env=env, check=True, timeout=15)
            deliveries = [json.loads(line) for line in marker.read_text().splitlines()]
            assert [item[0] for item in deliveries] == expected, deliveries
            if cwd is not None:
                assert all(item[1] == str(cwd) for item in deliveries), deliveries

        launch([["prior", str(text)]], "default", text)
        launch([["chosen", str(text)]], "chosen.desktop", text)
        assert "text/plain=chosen.desktop;" in config.read_text()
        assert "x-scheme-handler/file=uri.desktop;" in config.read_text()
        launch([["chosen", str(text)]], "default", text)
        before = config.read_bytes()
        launch([["prior", str(text), str(png)]], "prior.desktop", text, png)
        assert config.read_bytes() == before
        launch([["single", str(text)], ["single", str(second)]], "single.desktop", text, second)
        launch([["urls", text.as_uri(), second.as_uri()]], "urls.desktop", text, second)
        launch([["terminal", str(text)]], "terminal.desktop", text)
        assert terminal_marker.exists()
        launch([["cwd", str(text)]], "cwd.desktop", text, cwd=root / "cwd")
        print("PASS: native default/selected launches, Remember, %f/%F/%U, terminal prefix and cwd")


if __name__ == "__main__":
    run(sys.argv[1])
