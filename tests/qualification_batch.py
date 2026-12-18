#!/usr/bin/env python3
"""Run the modernized qualification batch on an exact, clean Git revision."""
import argparse
import csv
from datetime import datetime, timezone
import os
from pathlib import Path
import shlex
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

ROOT = Path(__file__).resolve().parent.parent


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT, text=True).strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expect-head", required=True, help="full 40-character test commit SHA")
    parser.add_argument("--evidence-dir", type=Path, default=Path.home() / "rediwm-qualification-results")
    parser.add_argument("--files-semantic", action="store_true",
                        help="qualify the Files client inspection and migrated suites for #338")
    args = parser.parse_args()
    head = git("rev-parse", "HEAD")
    if args.expect_head != head:
        parser.error(f"expected HEAD {args.expect_head}, found {head}")
    if git("status", "--porcelain", "--untracked-files=no"):
        parser.error("tracked changes would invalidate the qualification revision")
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    args.evidence_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    out = args.evidence_dir / f"{head[:8]}-{stamp}"
    out.mkdir(mode=0o700)
    (out / "revision.txt").write_text(head + "\n")
    print(f"Testing {head}\nEvidence: {out}", flush=True)
    env = os.environ.copy()
    for key in ("REDIWM_TEST_RENDERER", "REDIWM_TEST_SCALE", "REDIWM_TEST_OUTPUTS",
                "REDIWM_TEST_DESKTOP_MODE", "REDIWM_TEST_WORKSPACES",
                "REDIWM_TEST_NEGATIVE", "REDIWM_CONFIG", "REDIWM_SOCKET"):
        env.pop(key, None)
    failures = 0
    with (out / "results.tsv").open("w", newline="") as ledger:
        rows = csv.writer(ledger, delimiter="\t")
        rows.writerow(("case", "exit", "seconds", "log"))

        def run(name, command, **profile):
            nonlocal failures
            start = time.monotonic()
            log = out / f"{name}.log"
            print(f"  {name} …", flush=True)
            with log.open("w") as stream:
                stream.write(shlex.join([*(f"{k}={v}" for k, v in profile.items()), *command]) + "\n")
                stream.flush()
                try:
                    code = subprocess.run(command, cwd=ROOT, env={**env, **profile},
                                          stdout=stream, stderr=subprocess.STDOUT).returncode
                except OSError as error:
                    stream.write(f"Could not start command: {error}\n")
                    code = 127
            seconds = f"{time.monotonic() - start:.1f}"
            rows.writerow((name, code, seconds, log.name))
            ledger.flush()
            failures += code != 0
            print(f"    exit {code} ({seconds}s)", flush=True)
            return code == 0

        def native(name, renderer, scale="1", arguments=(), label=None):
            with TemporaryDirectory(prefix="rediwm-qualification-") as directory:
                home = Path(directory)
                dirs = {key: str(home / subdir) for key, subdir in (
                    ("XDG_CONFIG_HOME", "config"), ("XDG_DATA_HOME", "data"),
                    ("XDG_CACHE_HOME", "cache"), ("XDG_STATE_HOME", "state"))}
                for directory_path in dirs.values():
                    Path(directory_path).mkdir()
                no_bus = f"unix:path={home / 'unused-bus'}"
                run(f"{label or name}-{renderer}-{scale}",
                    [sys.executable, f"tests/{name}.py", *arguments],
                    REDIWM_TEST_RENDERER=renderer, REDIWM_TEST_SCALE=scale,
                    HOME=str(home), DBUS_SESSION_BUS_ADDRESS=no_bus,
                    DBUS_SYSTEM_BUS_ADDRESS=no_bus, REDIWM_THEME="", **dirs)

        if not run("build-debug", ["zig", "build", "-Doptimize=Debug", "--summary", "failures"]):
            print("Debug build failed. Dependent suites not run.", flush=True)
            return 1
        if args.files_semantic:
            run("files-unit", ["zig", "build", "test-files", "--summary", "failures"])
            have_player = run("files-audio-fixture", ["zig", "build", "files-test-fixture",
                                                     "--summary", "failures"])
            player = str(ROOT / "zig-out/bin/rediwm-player-test")
            for renderer in ("gles2", "vulkan"):
                native("files_client_inspection", renderer, arguments=(player,) if have_player else ())
                native("ui_semantic_helpers", renderer)
                if have_player:
                    native("files_audio", renderer, arguments=(player,))
                    native("files_relaunch_input", renderer, arguments=(player,))
                    native("files_relaunch_input", renderer, arguments=(player, "--width", "800",
                                                                          "--height", "500"),
                           label="files_relaunch_narrow")
                    native("files_layout_visual", renderer, arguments=(player,))
                for name in ("files_controls", "files_drag", "files_drag_dodge",
                             "files_trash", "files_torrent_browse"):
                    native(name, renderer)
                native("files_fixes", renderer)
                native("files_fixes", renderer, scale="1.5", arguments=("1.5",))
                native("files_folder_sizes", renderer)
                native("files_folder_sizes", renderer, scale="1.5")
            # Associations explicitly selects GLES2. Chrome checks both
            # horizontal and vertical controls in its own fixture.
            native("files_associations", "gles2")
            native("files_chrome", "gles2")
        else:
            run("build-release-safe", ["zig", "build", "-Doptimize=ReleaseSafe", "--prefix",
                                      "zig-out/release-safe", "--summary", "failures"])
            run("unit", ["zig", "build", "test", "--summary", "failures"])
            run("files-terminal", ["zig", "build", "test-files-terminal", "--summary", "failures"],
                REDIWM_TEST_RENDERER="gles2")
            for renderer in ("gles2", "vulkan"):
                for name in ("animations", "popup_constraint", "desktop_zoom", "popup_cross_window",
                             "layout_autosave", "layout_ipc", "keyboard_shortcuts", "files_folder_sizes"):
                    scales = ("1", "1.5") if name in ("popup_constraint", "desktop_zoom") else ("1",)
                    for scale in scales:
                        native(name, renderer, scale)
    print(f"{failures} commands with nonzero exit. See {out / 'results.tsv'}.", flush=True)
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
