#!/usr/bin/env python3
"""Private headless Desktop DnD qualification, with screenshot calibration.

Run under dbus-run-session. Coordinates are logical output pixels.
No host Desktop or Files service is used. Evidence is retained on every run.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

from desktop_dnd_integrity import JobEvidence, JobObserver, manifest, verify_transfer
from ipc_client import IPCClient, ROOT, spawn_compositor, stop_process

CTRL = 29
LEFT = 272


def wait_until(predicate, description, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.05)
    raise TimeoutError(description)


def point(prompt):
    values = input(prompt + " (x y): ").split()
    if len(values) != 2:
        raise ValueError("expected two logical coordinates")
    return tuple(map(int, values))


def run(case, fixture="file"):
    grouped = fixture.startswith("multi")
    if grouped and not case.startswith("desktop-"):
        raise ValueError("grouped calibration currently supports Desktop sources only")
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        raise RuntimeError("run using dbus-run-session")
    root = Path(tempfile.mkdtemp(prefix="rediwm-dnd-"))
    print(f"Evidence directory: {root}", flush=True)
    dirs = {name: root / name for name in
            ("runtime", "home", "config", "data", "cache", "state", "desktop", "files")}
    for path in dirs.values():
        path.mkdir(mode=0o700)
    env = dict(os.environ)
    for name in ("WAYLAND_DISPLAY", "DISPLAY", "REDIWM_SOCKET",
                 "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID"):
        env.pop(name, None)
    env.update(HOME=str(dirs["home"]), XDG_RUNTIME_DIR=str(dirs["runtime"]),
               XDG_CONFIG_HOME=str(dirs["config"]), XDG_DATA_HOME=str(dirs["data"]),
               XDG_CACHE_HOME=str(dirs["cache"]), XDG_STATE_HOME=str(dirs["state"]),
               REDIWM_DESKTOP_DIR=str(dirs["desktop"]), REDIWM_FILES_DEVICES="0",
               REDIWM_DESKTOP_BUILTINS="0", XDG_CONFIG_DIRS=str(dirs["config"]),
               XDG_DATA_DIRS=str(dirs["data"]),
               DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus",
               PATH=str(ROOT / "zig-out/bin") + os.pathsep + env["PATH"])
    # spawn_compositor inherits the host environment, so override all relevant
    # values and prevent accidental connection to the host display.
    # An empty REDIWM_SOCKET is NOT equivalent to an unset variable: the
    # compositor treats its presence as an explicit pathname. Leaving it
    # empty prevents the IPC socket from being created.
    for name in ("DISPLAY", "WAYLAND_DISPLAY", "REDIWM_SOCKET",
                 "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID"):
        env.pop(name, None)
    env["WAYLAND_DEBUG"] = "client"
    env["REDIWM_CONFIG"] = str(dirs["runtime"] / "rediwm-config.toml")
    source_dir, dest_dir = (dirs["files"], dirs["desktop"]) if case.startswith("files-") else (dirs["desktop"], dirs["files"])
    source = source_dir / "integrity-fixture.txt"
    target = dest_dir / source.name
    source.write_bytes(b"RediWM disposable DnD fixture\x00\xff\n")
    if fixture != "file" and not grouped:
        source.unlink()
        if fixture == "directory":
            source.mkdir()
            (source / "payload").write_bytes(b"nested fixture")
            (source / "dangling").symlink_to("missing")
        else:
            referent = root / "referent"
            if fixture == "symlink":
                referent.write_bytes(b"untouched referent")
            source.symlink_to(referent)
    referent_before = manifest(root / "referent")
    sources = [source]
    if grouped:
        second = source_dir / "second-fixture.txt"
        if fixture == "multi-directory":
            second.mkdir()
            (second / "payload").write_bytes(b"second nested payload")
        elif fixture in ("multi-symlink", "multi-dangling"):
            if fixture == "multi-symlink":
                (root / "referent").write_bytes(b"untouched referent")
            second.symlink_to(root / "referent")
        else:
            second.write_bytes(b"distinct second payload")
        sources.append(second)
    referent_before = manifest(root / "referent")
    fixtures = [(manifest(p), p, dest_dir / p.name) for p in sources]
    before = manifest(source)
    move = case.endswith("-move")
    compositor = files = None
    try:
        compositor, comp_log = spawn_compositor(dirs["runtime"], config_content="[desktop]\nenabled = true\n", env_extra=env)
        # Distinguish an early compositor exit from an IPC readiness timeout.
        def ipc_ready():
            if compositor.poll() is not None:
                raise RuntimeError(f"Compositor exited ({compositor.returncode}); see {dirs['runtime'] / 'compositor.log'}")
            return list(dirs["runtime"].glob("rediwm-*.sock"))

        wait_until(ipc_ready, "private compositor IPC socket missing", timeout=15)
        with comp_log, IPCClient(dirs["runtime"], timeout=15) as ipc:
            ipc.wait_for("wallpaper_presented", timeout_ms=15000)
            display = wait_until(lambda: next((p.name for p in dirs["runtime"].glob("wayland-*")
                                               if not p.name.endswith(".lock")), None),
                                 "private Wayland socket missing")
            env["WAYLAND_DISPLAY"] = display
            with (root / "files.log").open("w") as log:
                files = subprocess.Popen([str(ROOT / "zig-out/bin/rediwm-files"), str(dirs["files"])],
                                         env=env, stdout=log, stderr=log)
                window = wait_until(lambda: next((w for w in ipc.get_windows()
                                                  if "files" in w.get("app_id", "").lower()), None),
                                    "Files window missing")
                wid = window["id"]
                ipc.action("set_window_size", {"id": wid, "width": 600, "height": 420})
                ipc.action("move_window_to", {"id": wid, "x": 300, "y": 80})
                ipc.wait_for("window_geometry_settled", window_id=wid)
                ipc.wait_for_frame()
                wait_until(lambda: list(dirs["runtime"].glob("files-io-*.sock")), "Files endpoint missing")
                shot = root / "before.png"
                ipc.screenshot(path=str(shot))
                print(f"Open screenshot: {shot}", flush=True)
                print(json.dumps(ipc.get_window_debug(wid), indent=2), flush=True)
                start = point("Fixture icon center")
                second_point = point("Second fixture icon center") if grouped else None
                if grouped and (second_point == start or ipc.hit_test(*second_point).get("target_type") != "desktop"):
                    raise RuntimeError("second fixture must hit a distinct Desktop location")
                end = point("Empty destination area")
                source_hit = ipc.hit_test(*start)
                target_hit = ipc.hit_test(*end)
                print("Source hit:", source_hit)
                print("Target hit:", target_hit)
                outbound = case.startswith("desktop-")
                desktop_hit, files_hit = (source_hit, target_hit) if outbound else (target_hit, source_hit)
                if desktop_hit.get("target_type") != "desktop" or files_hit.get("window_id") != wid:
                    raise RuntimeError("calibration does not hit Desktop and Files as required")
                if input("Confirm screenshot and coordinates (yes): ") != "yes":
                    raise RuntimeError("calibration declined")
                with (root / "jobs.jsonl").open("w") as events, JobObserver(dirs["runtime"], events) as observer:
                    baseline = observer.baseline()
                    evidence = JobEvidence(baseline, "move" if move else "copy", dest_dir, len(fixtures))
                    if grouped:
                        ipc.move_cursor(*second_point)
                        ipc.pointer_button(LEFT, True)
                        ipc.pointer_button(LEFT, False)
                        ipc.key(CTRL, True)
                        try:
                            ipc.move_cursor(*start)
                            ipc.pointer_button(LEFT, True)
                            ipc.pointer_button(LEFT, False)
                        finally:
                            ipc.key(CTRL, False)
                        ipc.wait_for_frame()
                        ipc.screenshot(path=str(root / "selection.png"))
                        print(f"Confirm both icons selected in {root / 'selection.png'}", flush=True)
                        if input("Both selected (yes): ") != "yes":
                            raise RuntimeError("group selection calibration declined")
                    ipc.move_cursor(*start)
                    try:
                        if not move:
                            ipc.key(CTRL, True)
                        ipc.pointer_button(LEFT, True)
                        # Desktop App.tick requires a 150 ms hold AND >4 px motion.
                        if outbound:
                            time.sleep(.25)
                        # Cross the drag threshold while still on the source.
                        dx = 12 if start[0] < 1260 else -12
                        ipc.move_cursor(start[0] + dx, start[1])
                        ipc.wait_for_frame()
                        if outbound:
                            time.sleep(.25)
                            ipc.wait_for_frame()
                            ipc.screenshot(path=str(root / "drag-source.png"))
                        ipc.move_cursor(*end)
                        ipc.wait_for_frame()
                        if outbound:
                            time.sleep(.25)
                            ipc.wait_for_frame()
                            ipc.screenshot(path=str(root / "drag-target.png"))
                        ipc.pointer_button(LEFT, False)
                    finally:
                        ipc.pointer_button(LEFT, False)
                        if not move:
                            ipc.key(CTRL, False)
                    try:
                        observer.observe(evidence, timeout=15)
                    except TimeoutError as err:
                        actual = manifest(target)
                        if actual is not None and actual[0] == "symlink" and before[0] != "symlink":
                            raise AssertionError("Desktop created an implicit symlink instead of a transfer") from err
                        raise
                    finally:
                        ipc.screenshot(path=str(root / "after.png"))
                        for _, src, dst in fixtures:
                            print(src.name, "Source:", manifest(src), "Destination:", manifest(dst))
                    for original, src, dst in fixtures:
                        verify_transfer(original, src, dst, move=move)
                    if set(p.name for p in dest_dir.iterdir()) != {p.name for p in sources}:
                        raise AssertionError("unexpected destination entries")
                    if manifest(root / "referent") != referent_before:
                        raise AssertionError("symlink referent changed")
                    print("PASS", case, fixture)
    except Exception:
        log_path = dirs["runtime"] / "compositor.log"
        if log_path.exists():
            print("Compositor log tail:\\n" + "\\n".join(log_path.read_text(errors="replace").splitlines()[-35:]), flush=True)
        raise
    finally:
        if files is not None:
            stop_process(files)
        if compositor is not None:
            stop_process(compositor)
        print(f"Retained evidence: {root}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=("files-move", "files-copy", "desktop-move", "desktop-copy"))
    parser.add_argument("--fixture", choices=("file", "directory", "symlink", "dangling", "multi-file", "multi-directory", "multi-symlink", "multi-dangling"), default="file")
    args = parser.parse_args()
    run(args.case, args.fixture)
