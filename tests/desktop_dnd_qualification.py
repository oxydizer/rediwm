#!/usr/bin/env python3
"""Private headless Desktop DnD qualification, with screenshot calibration.

Run under dbus-run-session. Coordinates are logical output pixels.
No host Desktop or Files service is used. Evidence is retained on every run.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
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


def parse_drop_actions(lines, *, outbound):
    """Associate every drop with its own wl_data_offer or wl_data_source."""
    object_kind = "wl_data_offer" if outbound else "wl_data_source"
    action_pattern = re.compile(
        rf"\b({object_kind}[#@]\d+)\.action\((\d+)\)")
    drop_pattern = re.compile(
        rf"\b({object_kind}[#@]\d+)\.dnd_drop_performed\(\)")
    # The receiver's wl_data_device.drop has no object ID for the offer.
    # Associate it with the offer from the latest wl_data_device.enter.
    enter_pattern = re.compile(
        r"\bwl_data_device[#@]\d+\.enter\([^\n]*?\b(wl_data_offer[#@]\d+)\)")
    leave_pattern = re.compile(r"\bwl_data_device[#@]\d+\.leave\(\)")
    receiver_drop_pattern = re.compile(r"\bwl_data_device[#@]\d+\.drop\(\)")
    actions = {}
    active_offer = None
    drops = []
    for line in lines:
        if match := action_pattern.search(line):
            actions[match[1]] = int(match[2])
        if outbound:
            if match := enter_pattern.search(line):
                active_offer = match[1]
            elif leave_pattern.search(line):
                active_offer = None
            if receiver_drop_pattern.search(line):
                drops.append(actions.get(active_offer))
                active_offer = None
        elif match := drop_pattern.search(line):
            drops.append(actions.get(match[1]))
    return drops


def check_drop_action(log_path, *, outbound, move):
    """Require one Wayland drop with a matching negotiated action."""
    drops = parse_drop_actions(
        log_path.read_text(errors="replace").splitlines(), outbound=outbound)
    expected = 2 if move else 1
    if drops != [expected]:
        raise AssertionError(
            f"Expected one Wayland drop with action {expected}, observed {drops}")


def checkout_revision(directory):
    result = subprocess.run(["git", "-C", str(directory), "rev-parse", "HEAD"],
                            capture_output=True, text=True, check=False)
    return result.stdout.strip() if result.returncode == 0 else None


def checkout_dirty(directory):
    result = subprocess.run(
        ["git", "-C", str(directory), "status", "--porcelain"],
        capture_output=True, text=True, check=False)
    return bool(result.stdout.strip()) if result.returncode == 0 else None


def executable_identity(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return {"path": str(path.resolve()), "size": path.stat().st_size,
            "sha256": digest.hexdigest()}


def save_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n")


def run(case, fixture="file", *, start=None, end=None, second=None, bin_dir=None):
    grouped = fixture.startswith("multi")
    calibrated = any(value is not None for value in (start, end, second))
    if calibrated and (start is None or end is None or grouped != (second is not None)):
        raise ValueError("provide --start and --end together, with --second for grouped fixtures only")
    if grouped and not case.startswith("desktop-"):
        raise ValueError("grouped calibration currently supports Desktop sources only")
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        raise RuntimeError("run using dbus-run-session")
    root = Path(tempfile.mkdtemp(prefix="rediwm-dnd-"))
    print(f"Evidence directory: {root}", flush=True)
    bin_dir = Path(bin_dir or ROOT / "zig-out/bin").resolve()
    run_data = {"argv": sys.orig_argv, "case": case, "fixture": fixture,
                "runner_checkout": checkout_revision(ROOT),
                "runner_checkout_dirty": checkout_dirty(ROOT),
                "binary_checkout": checkout_revision(bin_dir) if bin_dir.is_dir() else None,
                "binary_checkout_dirty": checkout_dirty(bin_dir) if bin_dir.is_dir() else None,
                "bin_dir": str(bin_dir), "stage": "startup", "exit_status": 1}
    dirs = {name: root / name for name in
            ("runtime", "home", "config", "data", "cache", "state", "desktop", "files")}
    for path in dirs.values():
        path.mkdir(mode=0o700)
    # Explicit allowlist: no host session display/activation or service sockets.
    env = {
        name: value for name, value in os.environ.items()
        if name in ("LANG", "LANGUAGE", "TZ", "DBUS_SESSION_BUS_ADDRESS",
                    "WLR_RENDER_DRM_DEVICE", "USER", "LOGNAME")
        or name.startswith("LC_")
    }
    # The launcher supplies the headless backend, one output and scale 1.
    env.update(HOME=str(dirs["home"]), XDG_RUNTIME_DIR=str(dirs["runtime"]),
               XDG_CONFIG_HOME=str(dirs["config"]), XDG_DATA_HOME=str(dirs["data"]),
               XDG_CACHE_HOME=str(dirs["cache"]), XDG_STATE_HOME=str(dirs["state"]),
               REDIWM_DESKTOP_DIR=str(dirs["desktop"]), REDIWM_FILES_DEVICES="0",
               REDIWM_DESKTOP_BUILTINS="0", XDG_CONFIG_DIRS=str(dirs["config"]),
               XDG_DATA_DIRS=str(dirs["data"]),
               DBUS_SYSTEM_BUS_ADDRESS="unix:path=/nonexistent-rediwm-test-system-bus",
               DISPLAY="", GIO_USE_VFS="local", PATH=str(bin_dir) + os.pathsep + os.defpath)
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
    sources = [source]
    if grouped:
        second_source = source_dir / "second-fixture.txt"
        if fixture == "multi-directory":
            second_source.mkdir()
            (second_source / "payload").write_bytes(b"second nested payload")
        elif fixture in ("multi-symlink", "multi-dangling"):
            if fixture == "multi-symlink":
                (root / "referent").write_bytes(b"untouched referent")
            second_source.symlink_to(root / "referent")
        else:
            second_source.write_bytes(b"distinct second payload")
        sources.append(second_source)
    referent_before = manifest(root / "referent")
    fixtures = [(manifest(p), p, dest_dir / p.name) for p in sources]
    before = manifest(source)

    def snapshot():
        return {"source": manifest(source_dir), "destination": manifest(dest_dir),
                "referent": manifest(root / "referent")}

    save_json(root / "before.json", snapshot())
    move = case.endswith("-move")
    compositor = files = None
    try:
        run_data["executables"] = {
            name: executable_identity(bin_dir / name)
            for name in ("rediwm", "rediwm-files")
        }
        compositor, comp_log = spawn_compositor(
            dirs["runtime"], config_content="[compositor]\nxwayland = false\n[desktop]\nenabled = true\n",
            env_extra=env, binary=bin_dir / "rediwm",
            base_env=env, renderer="gles2")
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
                files = subprocess.Popen([str(bin_dir / "rediwm-files"), str(dirs["files"])],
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
                run_data["stage"] = "calibration"
                shot = root / "before.png"
                ipc.screenshot(path=str(shot))
                print(f"Open screenshot: {shot}", flush=True)
                print(json.dumps(ipc.get_window_debug(wid), indent=2), flush=True)
                if not calibrated:
                    start = point("Fixture icon center")
                    second = point("Second fixture icon center") if grouped else None
                    end = point("Empty destination area")
                run_data["points"] = {"start": start, "second": second, "end": end}
                if grouped and (second == start or ipc.hit_test(*second).get("target_type") != "desktop"):
                    raise RuntimeError("second fixture must hit a distinct Desktop location")
                source_hit = ipc.hit_test(*start)
                target_hit = ipc.hit_test(*end)
                print("Source hit:", source_hit)
                print("Target hit:", target_hit)
                outbound = case.startswith("desktop-")
                desktop_hit, files_hit = (source_hit, target_hit) if outbound else (target_hit, source_hit)
                if (desktop_hit.get("target_type") != "desktop" or
                        files_hit.get("target_type") != "window" or files_hit.get("window_id") != wid):
                    raise RuntimeError("calibration does not hit Desktop and Files as required")
                if not calibrated and input("Confirm screenshot and coordinates (yes): ") != "yes":
                    raise RuntimeError("calibration declined")
                with (root / "jobs.jsonl").open("w") as events, JobObserver(dirs["runtime"], events) as observer:
                    baseline = observer.baseline()
                    evidence = JobEvidence(baseline, "move" if move else "copy", dest_dir, len(fixtures))
                    if grouped:
                        ipc.move_cursor(*second)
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
                        if not calibrated and input("Both selected (yes): ") != "yes":
                            raise RuntimeError("group selection calibration declined")
                    run_data["stage"] = "gesture"
                    if grouped:
                        time.sleep(1.0)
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
                    run_data["stage"] = "observation"
                    try:
                        run_data["job_id"] = observer.observe(evidence, timeout=15)
                    except TimeoutError as err:
                        actual = manifest(target)
                        if actual is not None and actual[0] == "symlink" and before[0] != "symlink":
                            raise AssertionError("Desktop created an implicit symlink instead of a transfer. "
                                                 + evidence.describe_timeout()) from err
                        raise TimeoutError(evidence.describe_timeout()) from err
                    finally:
                        try:
                            ipc.screenshot(path=str(root / "after.png"))
                        except Exception as capture_error:
                            run_data.setdefault("evidence_errors", []).append(
                                f"after screenshot: {capture_error}")
                        for _, src, dst in fixtures:
                            print(src.name, "Source:", manifest(src), "Destination:", manifest(dst))
                    run_data["stage"] = "integrity"
                    for original, src, dst in fixtures:
                        verify_transfer(original, src, dst, move=move)
                    if set(p.name for p in dest_dir.iterdir()) != {p.name for p in sources}:
                        raise AssertionError("unexpected destination entries")
                    if manifest(root / "referent") != referent_before:
                        raise AssertionError("symlink referent changed")
                    check_drop_action(root / "files.log", outbound=outbound, move=move)
                    run_data.update(stage="completed", exit_status=0)
                    print("PASS", case, fixture)
    except BaseException as err:
        run_data["error"] = f"{type(err).__name__}: {err}"
        if isinstance(err, KeyboardInterrupt):
            run_data["exit_status"] = 130
        log_path = dirs["runtime"] / "compositor.log"
        if log_path.exists():
            print("Compositor log tail:\n" + "\n".join(log_path.read_text(errors="replace").splitlines()[-35:]), flush=True)
        raise
    finally:
        # Save the observed outcome before process cleanup can fail.
        try:
            save_json(root / "after.json", snapshot())
        except Exception as evidence_error:
            run_data.setdefault("evidence_errors", []).append(
                f"after manifest: {evidence_error}")
        try:
            save_json(root / "run.json", run_data)
        except Exception as evidence_error:
            run_data.setdefault("evidence_errors", []).append(
                f"run metadata: {evidence_error}")
            print(f"Unable to save run metadata: {evidence_error}", flush=True)
        for name, process in (("Files", files), ("compositor", compositor)):
            if process is not None:
                try:
                    stop_process(process)
                except Exception as cleanup_error:
                    run_data.setdefault("evidence_errors", []).append(
                        f"{name} cleanup: {cleanup_error}")
        # Reflect cleanup errors even if the transfer itself was successful.
        if run_data.get("evidence_errors"):
            run_data["exit_status"] = 1
            try:
                save_json(root / "run.json", run_data)
            except Exception as evidence_error:
                print(f"Unable to update run metadata: {evidence_error}", flush=True)
            if run_data["stage"] == "completed":
                raise RuntimeError("qualification evidence or process cleanup failed")
        print(f"Retained evidence: {root}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=("files-move", "files-copy", "desktop-move", "desktop-copy"))
    parser.add_argument("--fixture", choices=("file", "directory", "symlink", "dangling", "multi-file", "multi-directory", "multi-symlink", "multi-dangling"), default="file")
    parser.add_argument("--start", nargs=2, type=int, metavar=("X", "Y"), help="pre-calibrated source")
    parser.add_argument("--second", nargs=2, type=int, metavar=("X", "Y"), help="pre-calibrated second source")
    parser.add_argument("--end", nargs=2, type=int, metavar=("X", "Y"), help="pre-calibrated destination")
    parser.add_argument("--bin-dir", type=Path, help="directory containing both compositor and Files binaries")
    args = parser.parse_args()
    run(args.case, args.fixture, start=args.start, second=args.second, end=args.end, bin_dir=args.bin_dir)
