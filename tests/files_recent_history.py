#!/usr/bin/env python3
"""Independent headless integration coverage for Files Recent history."""
from pathlib import Path
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]


def run():
    subprocess.run(
        [
            sys.executable,
            str(ROOT / "tests" / "files_controls.py"),
            "--recent-history-only",
        ],
        cwd=ROOT,
        check=True,
    )


if __name__ == "__main__":
    run()
