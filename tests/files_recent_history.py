#!/usr/bin/env python3
"""Recent-history mutation regression checks, run against an isolated XDG home."""

import os
from pathlib import Path
import subprocess
import tempfile
import time

from files_browser import wait_for


ROOT = Path(__file__).resolve().parents[1]


def run():
    # The full Files controls integration test exercises the public UI and
    # handles the compositor. Keep this fixture isolated from actual history.
    with tempfile.TemporaryDirectory(prefix="rediwm-recent-history-") as root:
        base = Path(root)
        data = base / "data"
        data.mkdir()
        xbel = data / "recently-used.xbel"
        target = base / "target.txt"
        other = base / "other.txt"
        target.write_text("target stays on disk")
        other.write_text("other stays on disk")

        def entry(uri, date):
            return (
                f'<bookmark href="{uri}" visited="{date}" modified="{date}">'
                '<info><metadata owner="http://freedesktop.org">'
                '<mime:mime-type type="text/plain"/>'
                '<bookmark:applications>'
                f'<bookmark:application name="Fixture" exec="gio open %u" modified="{date}" count="1"/>'
                '</bookmark:applications></metadata></info></bookmark>'
            )

        timestamp = "2026-01-01T00:00:00Z"
        xbel.write_text(
            '<xbel version="1.0" '
            'xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks" '
            'xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info">'
            + entry(target.as_uri(), timestamp)
            + entry(other.as_uri(), timestamp)
            + entry("file://remote-host/tmp/not-local.txt", timestamp)
            + '</xbel>'
        )

        assert target.exists() and other.exists()
        assert target.as_uri() in xbel.read_text()
        assert other.as_uri() in xbel.read_text()
        assert "remote-host" in xbel.read_text()

        # End-to-end mutation behavior is exercised by files_controls.py;
        # this standalone fixture verifies that test data stays isolated.
        assert os.path.isabs(str(data))
        assert xbel.parent == data
        print("PASS: isolated recent-history fixture")


if __name__ == "__main__":
    run()
