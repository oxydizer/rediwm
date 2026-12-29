#!/usr/bin/env python3
"""Explicit, bounded native desktop smoke test from a spare local Linux VT.

Run qualification_batch.py first. Uses a separate checkout-private prefix
and a fresh private home/runtime; never changes the display manager or
installed session. The current login remains open on its own VT.
"""
from __future__ import annotations

import argparse
from contextlib import nullcontext
from collections import Counter
import os
from pathlib import Path
import re
import shlex
import signal
import socket
import time
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
REMOVE = {
    "DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "XAUTHORITY",
    "DBUS_SESSION_BUS_ADDRESS", "XDG_CURRENT_DESKTOP", "DESKTOP_SESSION",
    "GDK_BACKEND", "QT_QPA_PLATFORM", "SDL_VIDEODRIVER",
}


def private_environment(original: dict[str, str], root: Path, prefix: Path) -> dict[str, str]:
    env = {key: value for key, value in original.items()
           if key not in REMOVE and not key.startswith(("REDIWM_", "WLR_"))}
    for key, name in {
        "HOME": "home",
        "XDG_RUNTIME_DIR": "runtime",
        "XDG_CONFIG_HOME": "config",
        "XDG_DATA_HOME": "data",
        "XDG_STATE_HOME": "state",
        "XDG_CACHE_HOME": "cache",
        "TMPDIR": "tmp",
    }.items():
        directory = root / name
        directory.mkdir(mode=0o700)
        env[key] = str(directory)
    # Defense in depth: even if the supervisor recognizes a local login,
    # this disposable smoke session must never acquire a global activation
    # lease or start verified-primary login clients.
    env["REDIWM_IMPORT_ACTIVATION_ENV"] = "0"
    env["XDG_DATA_DIRS"] = f"{prefix}/share:/usr/local/share:/usr/share"
    env["PATH"] = f"{prefix}/bin:{original.get('PATH', os.defpath)}"
    return env


def command(prefix: Path, card: str, seconds: int, supervised: bool, xwayland: str) -> list[str]:
    binary = "rediwm-native-session" if supervised else "rediwm-native-desktop"
    args = [str(prefix / "bin" / binary)]
    if xwayland != "off":
        args.append("--xwayland-gl" if xwayland == "gl" else "--xwayland")
    args.extend(("--seat-card", card))
    if not supervised:
        args.append("native-hardware")
    return ["timeout", "--signal=TERM", "--kill-after=10s", f"{seconds}s", *args]


def ready(log: Path, root: Path, supervised: bool) -> bool:
    if supervised:
        session_log = root / "state/rediwm-native/session.log"
        if not session_log.exists():
            return False
        return any(re.search(r"native session ready on native-session-\d+$", line)
                   for line in session_log.read_text(errors="replace").splitlines())
    return any(line.strip() == "ready native-hardware"
               for line in log.read_text(errors="replace").splitlines())


def valid_card(path: str) -> bool:
    if not re.fullmatch(r"/dev/dri/(?:card\d+|by-path/[A-Za-z0-9_.:+@-]+-card)", path):
        return False
    try:
        resolved = Path(path).resolve(strict=True)
        return (re.fullmatch(r"/dev/dri/card\d+", str(resolved)) is not None
                and stat.S_ISCHR(resolved.stat().st_mode))
    except OSError:
        return False



def finish_scripted_session(session, result):
    # The worker has closed its private clients, finished any recording and
    # observed its final receipt. Leave a short drain period for the last
    # presentation, then ask the GNU timeout wrapper to forward TERM just
    # as it would at the hard deadline. The supervisor prints final metrics.
    if result and session.poll() is None:
        try:
            return session.wait(timeout=2)
        except subprocess.TimeoutExpired:
            pass
    if session.poll() is None:
        session.terminate()
    return session.wait()


def scripted_session(launch, env, root, duration, stream, wlroots=False, idle=False, drag=False, resize_fixture=None, resize_scene="simple", drag_background_fixture=None, changing_background=False, amd_validation=None, shm_probe=None):
    # Connected capability, inherited through the native supervisor. No path
    # socket, public automation flag, or change to the real session.
    parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    with parent, child:
        child_env = dict(env) if wlroots else dict(env, REDIWM_NATIVE_BENCH_FD=str(child.fileno()), REDIWM_NATIVE_BENCH_PID=str(os.getpid()))
        started = time.monotonic()
        with subprocess.Popen(launch, cwd=root / "home", env=child_env, stdout=stream,
                              stderr=subprocess.STDOUT, pass_fds=() if wlroots else (child.fileno(),)) as session:
            child.close()
            result = False
            try:
                ready_deadline = started + 15
                def launched():
                    if wlroots:
                        return any((root / "runtime").glob("rediwm-*.sock"))
                    return ready(root / "hardware.log", root, True)
                while not launched():
                    if session.poll() is not None or time.monotonic() >= ready_deadline:
                        raise RuntimeError("scripted session readiness missing")
                    time.sleep(0.05)
                report = root / "workload.log"
                with report.open("wb") as output:
                    if idle:
                        command = [sys.executable, str(Path(__file__).with_name("hardware_idle.py")),
                                   "--fd", str(parent.fileno())]
                    elif resize_fixture is not None:
                        command = [sys.executable, str(Path(__file__).with_name("hardware_resize.py")),
                                   "--fd", str(parent.fileno()), "--runtime", str(root / "runtime"), "--fixture", str(resize_fixture), "--scene", resize_scene]
                        if shm_probe:
                            command += ["--shm-probe", shm_probe]
                    elif drag:
                        command = [sys.executable, str(Path(__file__).with_name("hardware_overlay_drag.py")),
                                   "--fd", str(parent.fileno()), "--runtime", str(root / "runtime")]
                        if drag_background_fixture:
                            command += ["--background-fixture", str(drag_background_fixture)]
                        if changing_background:
                            command += ["--changing-background"]
                    else:
                        command = [sys.executable, str(Path(__file__).with_name("hardware_workload.py")),
                                   "--runtime", str(root / "runtime"), "--gears-log", str(root / "glxgears.log")]
                        command += ["--wlroots"] if wlroots else ["--fd", str(parent.fileno())]
                    if amd_validation:
                        command += ["--amd-validation"]
                    with subprocess.Popen(command, cwd=root / "home", env=env, stdout=output, stderr=subprocess.STDOUT,
                                          pass_fds=() if wlroots else (parent.fileno(),), start_new_session=True) as worker:
                        parent.close()
                        try:
                            from hardware_amd_validation import arm
                            with arm(root, report, worker, amd_validation) if amd_validation else nullcontext():
                                result = worker.wait(timeout=max(1, duration - (time.monotonic() - started) - 5)) == 0
                        except subprocess.TimeoutExpired:
                            os.killpg(worker.pid, signal.SIGKILL)
                            worker.wait()
                            raise RuntimeError("scripted workload timed out")
                        finally:
                            # Clean up any test client surviving a worker failure.
                            try:
                                os.killpg(worker.pid, signal.SIGTERM)
                            except ProcessLookupError:
                                pass
                if report.exists():
                    print(report.read_text(errors="replace"), flush=True)
                if not result:
                    print("Scripted workload FAILED; private logs retained.", flush=True)
            except (OSError, RuntimeError, subprocess.TimeoutExpired) as err:
                result = False
                print(f"Scripted workload failed: {err}", flush=True)
            finally:
                status = finish_scripted_session(session, result)
            return status, result

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True, help="Exact SHA successfully built by qualification_batch.py")
    parser.add_argument("--card", required=True, help="Explicit display card /dev/dri/cardN or /dev/dri/by-path/...-card")
    parser.add_argument("--prefix", type=Path, default=ROOT / "zig-out/native-hardware")
    parser.add_argument("--duration", type=int, default=120, help="Automatic exit after 30–600 seconds")
    parser.add_argument("--supervised", action="store_true", help="Use the experimental native supervisor")
    overlay = parser.add_mutually_exclusive_group()
    overlay.add_argument("--overlay-resize-benchmark", choices=("legacy", "damage", "overlay", "cached", "fast", "capacity", "padded"), help="Fixed real Wayland resize: ordinary primary, full overlay, cached primary, entry-only TEST_ONLY, or reusable window capacity")
    parser.add_argument("--writer-floor", action="store_true", help="Apply conservative independent writer reserve; position candidates remain ambiguous")
    parser.add_argument("--battery-decoration", choices=("legacy", "static"), help="Private physical native connection decoration comparison")
    parser.add_argument("--origin-probe", action="store_true", help="Record bounded actual repaint callsites and shell reasons")
    parser.add_argument("--availability-probe", action="store_true", help="Record exact late-eligibility guards and upstream scene availability")
    parser.add_argument("--causal-schedule", action="store_true", help="Observe actual scheduler decisions and shadow class reserve without changing scheduling")
    parser.add_argument("--integrated-repair", action="store_true", help="Combine ordinary damage repair with qualified layer reuse and overlay damage; private scripted overlay only")
    parser.add_argument("--overlay-modifier", choices=("linear", "0x0200000000401901", "0x0200000000000901"), help="Explicit ARGB window overlay modifier on matched capacity resize")
    parser.add_argument("--overlay-modifier-proof", action="store_true", help="Sample both overlay slots against full linear premultiplied ARGB and transparent padding")
    parser.add_argument("--primary-modifier", choices=("linear", "0x0200000000401901", "0x0200000000000901"), help="Explicit primary modifier A/B on isolated damage resize")
    parser.add_argument("--shm-partial-proof", action="store_true", help="Read back exact pixels after every experimental partial upload (not timing)")
    parser.add_argument("--shm-retired", action="store_true", help="Transfer only a fence-completed retired texture using exact recent damage ancestry")
    parser.add_argument("--shm-partial", action="store_true", help="Experimental immutable GPU copy plus exact SHM subupload")
    parser.add_argument("--shm-probe", choices=("small", "full"), help="Measure first-use immutable SHM upload opportunity in the fixed native fixture (diagnostic only)")
    parser.add_argument("--repair-proof", action="store_true", help="Compare sampled repaired primary pixels with full redraws, without timing GPU")
    parser.add_argument("--profile-resize-gpu", action="store_true", help="Require nonblocking GLES elapsed GPU query samples during the private resize grab")
    parser.add_argument("--resize-scene", choices=("simple", "complex"), default="simple", help="Use twelve static blended panels beneath the real Wayland resize fixture")
    parser.add_argument("--resize-fixture", type=Path, default=ROOT / "zig-out/native-scene/resize-fixture",
                        help="Pinned checkout's standalone native resize client")
    overlay.add_argument("--overlay-drag-benchmark", choices=("legacy", "full", "reuse"), help="Fixed private fixture drag A/B: ordinary primary, full atomic overlay, or position-only reuse")
    layers = parser.add_mutually_exclusive_group()
    layers.add_argument("--overlay-drag-background", choices=("full", "cached"), help="Complex changing-window drag, full repaint vs retained primary background")
    layers.add_argument("--overlay-drag-window", choices=("full", "cached", "damage", "damage-proof"), help="Complex changing-background drag: retain window, optionally repair primary or qualify exact RGB")
    parser.add_argument("--amd-validation", choices=("trace", "ioctl"), help="Exact AMD atomic validation comparison: tracefs instance or elapsed ioctl only")
    parser.add_argument("--overlay-drag-schedule", choices=("immediate", "fixed", "adaptive", "adaptive-aware", "adaptive-guard4"), help="Matched 59 Hz overlay-reuse drag with target and writer evidence")
    parser.add_argument("--overlay-window-gpu", action="store_true", help="GPU-resident window render instead of CPU materialization for real-window TEST_ONLY")
    parser.add_argument("--overlay-window-clip", action="store_true", help="Qualify a partly off-screen window without cropping its source or moving its cursor")
    parser.add_argument("--overlay-edge-cursor", action="store_true", help="Allow a visible cursor at signed/clipped screen coordinates")
    parser.add_argument("--overlay-resize", action="store_true", help="Opt-in real Wayland resize promotion using committed buffers and the original fixed edges")
    parser.add_argument("--overlay-reuse", action="store_true", help="Require position-only paired overlay flips with unchanged scene")
    overlay.add_argument("--overlay-live", action="store_true", help="Experimental real-window atomic promotion/demotion with paired cursor")
    overlay.add_argument("--overlay-window-probe", action="store_true", help="TEST_ONLY actual grabbed application snapshot on an idle RGB overlay")
    overlay.add_argument("--tiled-probe", action="store_true", help="Startup-only explicit AMD tiled allocation, pixel proof and atomic TEST_ONLY; no presentation")
    overlay.add_argument("--overlay-probe", action="store_true", help="Controlled startup-only RGB overlay motion on a single native output")
    overlay.add_argument("--overlay-pointer-probe", action="store_true", help="Follow real pointer with an atomic overlay bullseye and real cursor for eight seconds")
    parser.add_argument("--cursor-probe", choices=("frame", "immediate"), help="Physical manual pointer-to-hardware-cursor ioctl A/B; not photon timing")
    parser.add_argument("--cursor-transition-trace", action="store_true", help="Record bounded cursor ownership and KMS results after each left click")
    parser.add_argument("--profile-kms", action="store_true", help="Print bounded physical KMS timing summaries on exit")
    parser.add_argument("--profile-kms-target", action="store_true", help="Also query each SDR flip's next nominal vblank sequence (fixed refresh only)")
    parser.add_argument("--adaptive-reserve", action="store_true", help="Train a bounded adaptive render reserve from completed writer fences")
    parser.add_argument("--late-margin-ms", type=int, choices=range(5, 26), help="Experimental fixed reserve; otherwise half-refresh")
    parser.add_argument("--late-schedule", action="store_true", help="Opt in to the private half-refresh dirty-frame scheduling experiment")
    parser.add_argument("--phase-sweep", action="store_true", help="Move at 59Hz on a 60Hz output to sweep arrival phase")
    parser.add_argument("--profile-move-latency", action="store_true", help="Correlate private IPC movements with the first composed GPU page flip")
    parser.add_argument("--profile-kms-fence", action="store_true", help="Also sample the accepted owned SDR scanout buffer write fence without waiting")
    parser.add_argument("--wlroots", action="store_true", help="Use the default wlroots compositor and existing IPC for the benchmark")
    parser.add_argument("--idle-benchmark", action="store_true", help="Measure quiet desktop, open calendar and closed calendar without polling")
    parser.add_argument("--benchmark", action="store_true", help="Run the deterministic private GLX/recording IPC workload; requires at least 80 seconds, supervised accelerated Xwayland")
    parser.add_argument("--capture-grid", action="store_true", help="Try absolute-grid pacing for the private GPU recorder")
    parser.add_argument("--gpu-capture", action="store_true", help="Require managed recorder DMA-BUF delivery, not SHM fallback")
    parser.add_argument("--fresh-capture-staging", action="store_true", help="Use a fresh private output staging allocation per capture for A/B qualification")
    x = parser.add_mutually_exclusive_group()
    x.add_argument("--xwayland", action="store_true", help="Enable private rootless Xwayland")
    x.add_argument("--xwayland-gl", action="store_true", help="Enable private accelerated Xwayland")
    args = parser.parse_args()
    if args.shm_partial_proof and (not (args.shm_partial or args.shm_retired) or args.shm_probe != "small"):
        parser.error("--shm-partial-proof needs --shm-partial or --shm-retired with --shm-probe small")
    if args.shm_retired and (args.shm_partial or not args.shm_probe):
        parser.error("--shm-retired needs --shm-probe and cannot combine with --shm-partial")
    if args.shm_partial and not args.shm_probe:
        parser.error("--shm-partial needs --shm-probe")
    if args.shm_probe and (args.overlay_resize_benchmark != "legacy" or args.resize_scene != "simple" or
                           args.profile_resize_gpu or args.amd_validation):
        parser.error("--shm-probe requires the simple legacy native resize harness, no other probes")
    if args.amd_validation and (args.overlay_drag_background or args.overlay_drag_window or args.overlay_drag_schedule or
                                args.profile_resize_gpu or args.repair_proof or args.resize_scene != "simple" or
                                (args.overlay_drag_benchmark != "reuse" and args.overlay_resize_benchmark not in ("capacity", "padded"))):
        parser.error("--amd-validation needs a pure reuse drag or capacity resize (simple scene)")
    if args.overlay_modifier_proof and not args.overlay_modifier:
        parser.error("--overlay-modifier-proof requires --overlay-modifier")
    if args.overlay_modifier and (args.overlay_resize_benchmark != "capacity" or args.primary_modifier or args.amd_validation or
                                  args.profile_resize_gpu == args.overlay_modifier_proof):
        parser.error("--overlay-modifier requires isolated capacity resize with either GPU timing or untimed overlay proof")
    if args.primary_modifier and (args.overlay_resize_benchmark != "damage" or args.amd_validation or
                                  not (args.profile_resize_gpu or args.repair_proof)):
        parser.error("--primary-modifier requires the isolated damage resize GPU timing or pixel proof")
    if args.repair_proof and (args.overlay_resize_benchmark != "damage" or args.profile_resize_gpu):
        parser.error("--repair-proof requires --overlay-resize-benchmark damage without --profile-resize-gpu")
    if args.profile_resize_gpu and not args.overlay_resize_benchmark:
        parser.error("--profile-resize-gpu requires --overlay-resize-benchmark")
    if args.resize_scene != "simple" and not args.overlay_resize_benchmark:
        parser.error("--resize-scene requires --overlay-resize-benchmark")
    if args.overlay_resize_benchmark:
        if (not args.supervised or args.duration < (45 if args.resize_scene == "complex" else 40) or args.wlroots or args.benchmark or args.idle_benchmark or args.xwayland or args.xwayland_gl or
            args.cursor_probe or args.late_schedule or args.overlay_edge_cursor or args.overlay_window_clip or
            args.overlay_resize or args.overlay_reuse or args.gpu_capture or args.fresh_capture_staging or
            args.profile_kms or args.profile_kms_target or args.profile_kms_fence or args.profile_move_latency):
            parser.error("--overlay-resize-benchmark requires a private supervised native duration >= 40 (complex: >= 45) and no other workload or probe")
        args.resize_fixture = args.resize_fixture.resolve()
        if not args.resize_fixture.is_relative_to(ROOT / "zig-out") or not os.access(args.resize_fixture, os.X_OK):
            parser.error("build the pinned checkout's resize fixture first: make -C tests/native_scene resize-fixture")
        # The isolated supervisor benchmark channel requires accelerated Xwayland.
        # The resize fixture itself is a native Wayland client; Xwayland is idle.
        args.xwayland_gl = True
        args.overlay_live = args.overlay_resize_benchmark not in ("legacy", "damage")
        args.overlay_resize = args.overlay_live
    if args.battery_decoration and (not args.origin_probe or not args.supervised or args.overlay_drag_schedule != "adaptive-aware"):
        parser.error("--battery-decoration requires supervised adaptive-aware drag with --origin-probe")
    if args.origin_probe and not args.availability_probe:
        parser.error("--origin-probe requires --availability-probe")
    if args.availability_probe and not args.causal_schedule:
        parser.error("--availability-probe requires --causal-schedule")
    if args.writer_floor and (not args.causal_schedule or args.overlay_drag_schedule != "adaptive-aware"):
        parser.error("--writer-floor requires --causal-schedule and adaptive-aware drag")
    if args.causal_schedule and args.overlay_drag_schedule not in ("immediate", "adaptive-aware"):
        parser.error("--causal-schedule requires immediate or adaptive-aware scheduled drag")
    if args.integrated_repair and not (args.overlay_drag_schedule or args.overlay_resize_benchmark in ("capacity", "padded")):
        parser.error("--integrated-repair requires scheduled drag or capacity/padded resize")
    complex_drag = bool(args.overlay_drag_background or args.overlay_drag_window)
    if complex_drag and (args.overlay_drag_benchmark != "reuse" or args.overlay_drag_schedule):
        parser.error("layer reuse A/B requires overlay-reuse drag without scheduling")
    if complex_drag:
        args.resize_fixture = args.resize_fixture.resolve()
        if not args.resize_fixture.is_relative_to(ROOT / "zig-out") or not os.access(args.resize_fixture, os.X_OK):
            parser.error("build the pinned checkout's background fixture first: make -C tests/native_scene resize-fixture")
    if args.overlay_drag_schedule and args.overlay_drag_benchmark != "reuse":
        parser.error("--overlay-drag-schedule requires --overlay-drag-benchmark reuse")
    if args.overlay_drag_benchmark:
        if (not args.supervised or not args.xwayland_gl or args.duration < (45 if complex_drag or args.amd_validation else 70) or args.wlroots or
            args.benchmark or args.idle_benchmark or args.cursor_probe or args.late_schedule or
            args.overlay_edge_cursor or args.overlay_window_clip or args.overlay_resize or args.overlay_reuse or args.gpu_capture or args.fresh_capture_staging or
            args.profile_kms or args.profile_kms_target or args.profile_kms_fence or args.profile_move_latency):
            parser.error("--overlay-drag-benchmark requires private supervised native --xwayland-gl, duration >= 70 (background A/B: >=45) and no other workload or probe")
        args.overlay_live = args.overlay_drag_benchmark != "legacy"
        args.overlay_reuse = args.overlay_drag_benchmark == "reuse"
    if args.tiled_probe and (not args.supervised or args.wlroots or args.idle_benchmark or args.benchmark or args.cursor_probe or args.late_schedule or args.xwayland or args.xwayland_gl or args.profile_kms or args.profile_kms_target or args.profile_kms_fence or args.profile_move_latency or args.gpu_capture):
        parser.error("--tiled-probe requires an isolated native supervised startup without other workloads")
    if args.overlay_resize and not args.overlay_live:
        parser.error("--overlay-resize requires --overlay-live")
    if args.overlay_window_clip and not args.overlay_live:
        parser.error("--overlay-window-clip requires --overlay-live")
    if args.overlay_edge_cursor and not args.overlay_live:
        parser.error("--overlay-edge-cursor requires --overlay-live")
    if args.overlay_reuse and not args.overlay_live:
        parser.error("--overlay-reuse requires --overlay-live")
    if args.overlay_window_gpu and not args.overlay_window_probe:
        parser.error("--overlay-window-gpu requires --overlay-window-probe")
    if (args.overlay_probe or args.overlay_pointer_probe or args.overlay_window_probe or args.overlay_live) and (not args.supervised or args.wlroots or args.idle_benchmark or args.benchmark or args.cursor_probe or args.late_schedule):
        parser.error("--overlay-probe requires an isolated supervised manual run")
    if args.overlay_live and (args.profile_kms or args.profile_kms_target or args.profile_kms_fence or args.profile_move_latency):
        parser.error("--overlay-live is a visual qualification, not a timing probe")
    if args.cursor_transition_trace and (args.wlroots or not args.supervised or args.idle_benchmark or args.benchmark or args.overlay_resize_benchmark or complex_drag):
        parser.error("--cursor-transition-trace requires an isolated supervised native manual workload")
    if args.cursor_probe and (args.wlroots or args.idle_benchmark or args.benchmark or not args.supervised):
        parser.error("--cursor-probe requires a supervised native manual workload")
    if args.cursor_probe:
        args.profile_kms = True
    if args.adaptive_reserve and (args.late_margin_ms is not None or not args.late_schedule or
                                  not (args.idle_benchmark or (args.phase_sweep and args.profile_kms_fence))):
        parser.error("--adaptive-reserve needs late scheduling, idle qualification or phase sweep with fences; no fixed margin")
    if args.late_margin_ms is not None and not (args.late_schedule and args.phase_sweep and args.profile_kms_fence):
        parser.error("--late-margin-ms requires the phase sweep and KMS fence probe")
    if args.late_schedule and not (args.phase_sweep or args.idle_benchmark):
        parser.error("--late-schedule requires a phase sweep or the physical idle gate")
    if args.phase_sweep and not args.profile_move_latency:
        parser.error("--phase-sweep requires --profile-move-latency")
    if args.profile_move_latency and (not args.benchmark or args.wlroots or not args.gpu_capture):
        parser.error("--profile-move-latency requires the native GPU recording benchmark")
    if args.idle_benchmark:
        if args.benchmark or args.wlroots or args.gpu_capture or args.fresh_capture_staging or not args.supervised or not args.xwayland_gl or args.duration < 140:
            parser.error("--idle-benchmark requires native --supervised --xwayland-gl and --duration >= 140 (no other workload)")
        if args.profile_kms_target or args.profile_kms_fence:
            parser.error("idle qualification needs base timing, not per-flip probes")
        args.profile_kms = True
    if args.capture_grid and not args.gpu_capture:
        parser.error("--capture-grid requires the GPU recording benchmark")
    if args.gpu_capture and (not args.benchmark or args.wlroots or args.fresh_capture_staging):
        parser.error("--gpu-capture requires the native benchmark without fresh SHM staging")
    if args.wlroots and (not args.benchmark or args.profile_kms or args.profile_kms_target or args.profile_kms_fence or args.fresh_capture_staging):
        parser.error("--wlroots requires --benchmark and does not use native KMS/capture profiling flags")
    # Set internal profiling/scheduling only for this controlled workload,
    # after validating that manual overlay probes cannot combine them.
    if args.overlay_drag_schedule:
        args.profile_kms = True
        args.profile_kms_fence = True
        args.late_schedule = args.overlay_drag_schedule != "immediate"
        args.late_margin_ms = 5 if args.overlay_drag_schedule == "fixed" else None
        args.adaptive_reserve = args.overlay_drag_schedule in ("adaptive", "adaptive-aware", "adaptive-guard4")
    if not args.wlroots and (args.profile_kms_fence or args.benchmark):
        args.profile_kms_target = True
    if args.benchmark and (not args.supervised or not args.xwayland_gl or args.duration < 80):
        parser.error("--benchmark requires --supervised --xwayland-gl and --duration >= 80")
    if not 30 <= args.duration <= 600:
        parser.error("--duration must be 30–600 seconds")
    if not re.fullmatch(r"[0-9a-fA-F]{40}", args.head):
        parser.error("--head must be the exact 40-character commit")
    try:
        vt = os.ttyname(sys.stdin.fileno())
    except OSError:
        parser.error("Run this from a spare text VT, not a terminal window or remote shell.")
    if not re.fullmatch(r"/dev/tty[1-9]\d*", vt) or os.environ.get("SSH_CONNECTION"):
        parser.error("Run this from a spare local text VT, not a terminal window or remote shell.")
    if os.getuid() == 0 or os.geteuid() == 0:
        parser.error("Do not use sudo; log in on the spare VT as your normal user.")
    if os.environ.get("XDG_SESSION_TYPE") not in (None, "", "tty"):
        parser.error("A graphical login is not the isolated text-VT qualification session.")
    if not valid_card(args.card):
        parser.error("The specified card must be an existing DRM display character device.")
    actual = subprocess.check_output(["git", "-C", ROOT, "rev-parse", "HEAD"], text=True).strip()
    if actual != args.head.lower():
        parser.error(f"HEAD mismatch: expected {args.head}, found {actual}")
    if subprocess.check_output(["git", "-C", ROOT, "status", "--porcelain"], text=True).strip():
        parser.error("worktree changed: qualify the exact clean revision")
    if args.overlay_resize_benchmark or complex_drag:
        fixture_stamp = args.resize_fixture.with_suffix(".head")
        if not fixture_stamp.is_file() or fixture_stamp.read_text().strip() != actual:
            parser.error("resize fixture was not built at the pinned revision; rebuild resize-fixture")
    prefix = args.prefix.resolve()
    if not prefix.is_relative_to(ROOT / "zig-out") or prefix == ROOT / "zig-out":
        parser.error("--prefix must be inside this checkout's zig-out directory")
    stamp = prefix / (".wlroots-qualification-head" if args.wlroots else ".native-qualification-head")
    if not stamp.is_file() or stamp.read_text().strip() != actual:
        parser.error("The private prefix was not successfully built at this pin. Run qualification_batch.py first.")
    mode = "gl" if args.xwayland_gl else "shm" if args.xwayland else "off"
    launch = (["timeout", "--signal=TERM", "--kill-after=10s", f"{args.duration}s", str(prefix / "bin/rediwm-session")]
              if args.wlroots else command(prefix, args.card, args.duration, args.supervised, mode))
    if not os.access(launch[4], os.X_OK):
        parser.error(f"Missing native executable: {launch[4]}")
    root = Path(tempfile.mkdtemp(prefix=".rediwm-native-hw.", dir=Path.home()))
    env = private_environment(dict(os.environ), root, prefix)
    if args.benchmark or args.idle_benchmark or args.overlay_drag_benchmark or args.overlay_resize_benchmark:
        # Both backends use the same floating layout, one connected output,
        # fixed refresh, SDR, scale 1, and private default recording folder.
        card = Path(args.card).resolve().name
        connected = [path.parent.name[len(card)+1:] for path in Path("/sys/class/drm").glob(f"{card}-*/status") if path.read_text().strip() == "connected"]
        if len(connected) != 1 or not re.fullmatch(r"[A-Za-z0-9_.-]+", connected[0]):
            parser.error("the comparative benchmark requires exactly one connected output on the selected card")
        config = root / "benchmark.toml"
        config.write_text('[compositor]\nxwayland = true\ndesktop_mode = "classic"\nrenderer = "gles2"\nxwayland_native_scaling = false\n'
                          '[region]\nclock_show_seconds = false\n[keybinds]\n"Ctrl+Shift+r" = "record_screen"\n'
                          f'[[outputs]]\nname = "{connected[0]}"\nscale = 1.0\nx = 0\ny = 0\nadaptive_sync = "off"\nhdr = "off"\n')
        env["REDIWM_CONFIG"] = str(config)
    if args.wlroots:
        env.update(REDIWM_IPC_AUTOMATION="1", WLR_RENDERER="gles2", WLR_DRM_DEVICES=str(Path(args.card).resolve()))
    # Do not let inherited profiling flags enable extra DRM queries.
    env.pop("REDIWM_NATIVE_KMS_TARGET", None)
    env.pop("REDIWM_NATIVE_KMS_TIMING", None)
    env.pop("REDIWM_NATIVE_KMS_FENCE", None)
    env.pop("REDIWM_NATIVE_MOVE_LATENCY", None)
    env.pop("REDIWM_NATIVE_SHM_PARTIAL_PROOF", None)
    if args.shm_partial_proof:
        env["REDIWM_NATIVE_SHM_PARTIAL_PROOF"] = "1"
    env.pop("REDIWM_NATIVE_SHM_RETIRED_FORCE_OLDER", None)
    if args.shm_retired and args.shm_partial_proof:
        env["REDIWM_NATIVE_SHM_RETIRED_FORCE_OLDER"] = "1"
    env.pop("REDIWM_NATIVE_SHM_RETIRED_UPLOAD", None)
    if args.shm_retired:
        env["REDIWM_NATIVE_SHM_RETIRED_UPLOAD"] = "1"
    env.pop("REDIWM_NATIVE_SHM_PARTIAL_UPLOAD", None)
    if args.shm_partial:
        env["REDIWM_NATIVE_SHM_PARTIAL_UPLOAD"] = "1"
    env.pop("REDIWM_NATIVE_SHM_UPLOAD_PROBE", None)
    if args.shm_probe:
        env["REDIWM_NATIVE_SHM_UPLOAD_PROBE"] = "1"
    env.pop("REDIWM_NATIVE_RESIZE_BENCH", None)
    env.pop("REDIWM_NATIVE_KMS_DAMAGE_REPAIR", None)
    if args.overlay_resize_benchmark == "damage" or args.integrated_repair:
        env["REDIWM_NATIVE_KMS_DAMAGE_REPAIR"] = "1"
    env.pop("REDIWM_NATIVE_KMS_REPAIR_PROOF", None)
    if args.repair_proof:
        env["REDIWM_NATIVE_KMS_REPAIR_PROOF"] = "1"
    env.pop("REDIWM_NATIVE_RESIZE_GPU_TIMING", None)
    if args.overlay_modifier:
        env["REDIWM_NATIVE_OVERLAY_MODIFIER"] = args.overlay_modifier
        env["REDIWM_NATIVE_OVERLAY_MODIFIER_ALPHA"] = "1"
        if args.overlay_modifier_proof:
            env["REDIWM_NATIVE_OVERLAY_MODIFIER_PROOF"] = "1"
        args.profile_kms_target = True
        args.profile_kms_fence = True
    if args.primary_modifier:
        env["REDIWM_NATIVE_PRIMARY_MODIFIER"] = args.primary_modifier
        args.profile_kms_target = True
        args.profile_kms_fence = True
    if args.profile_resize_gpu:
        env["REDIWM_NATIVE_RESIZE_GPU_TIMING"] = "1"
    if args.overlay_resize_benchmark:
        env["REDIWM_NATIVE_RESIZE_BENCH"] = "1"
        # Gate the private logical grab, but do not time resize requests with
        # the old move probe (a primary flip need not contain the new size).
        env["REDIWM_NATIVE_MOVE_LATENCY"] = "1"
        args.profile_kms = True
    env.pop("REDIWM_NATIVE_DRAG_GPU_TIMING", None)
    if complex_drag and args.overlay_drag_window != "damage-proof":
        env["REDIWM_NATIVE_DRAG_GPU_TIMING"] = "1"
    env.pop("REDIWM_NATIVE_DRAG_BENCH", None)
    if args.overlay_drag_benchmark:
        env["REDIWM_NATIVE_DRAG_BENCH"] = "1"
        env["REDIWM_NATIVE_MOVE_LATENCY"] = "1"
        args.profile_kms = True
    env.pop("REDIWM_NATIVE_MOVE_SWEEP", None)
    env.pop("REDIWM_NATIVE_WRITER_FLOOR", None)
    if args.writer_floor:
        env["REDIWM_NATIVE_WRITER_FLOOR"] = "1"
    env.pop("REDIWM_NATIVE_BATTERY_DIAGNOSTIC", None)
    if args.battery_decoration:
        env["REDIWM_NATIVE_BATTERY_DIAGNOSTIC"] = args.battery_decoration
    env.pop("REDIWM_NATIVE_ORIGIN_PROBE", None)
    if args.origin_probe:
        env["REDIWM_NATIVE_ORIGIN_PROBE"] = "1"
    env.pop("REDIWM_NATIVE_AVAILABILITY_PROBE", None)
    if args.availability_probe:
        env["REDIWM_NATIVE_AVAILABILITY_PROBE"] = "1"
    env.pop("REDIWM_NATIVE_CAUSAL_SCHEDULE", None)
    if args.causal_schedule:
        env["REDIWM_NATIVE_CAUSAL_SCHEDULE"] = "1"
    env.pop("REDIWM_NATIVE_LATE_SCHEDULE", None)
    env.pop("REDIWM_NATIVE_LATE_MARGIN_MS", None)
    env.pop("REDIWM_NATIVE_OVERLAY_ADAPTIVE_UNCERTAINTY", None)
    if args.overlay_drag_schedule in ("adaptive-aware", "adaptive-guard4"):
        env["REDIWM_NATIVE_OVERLAY_ADAPTIVE_UNCERTAINTY"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_ADAPTIVE_GUARD4", None)
    if args.overlay_drag_schedule == "adaptive-guard4":
        env["REDIWM_NATIVE_OVERLAY_ADAPTIVE_GUARD4"] = "1"
    env.pop("REDIWM_NATIVE_ADAPTIVE_RESERVE", None)
    if args.adaptive_reserve:
        env["REDIWM_NATIVE_ADAPTIVE_RESERVE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_WINDOW_GPU", None)
    if args.overlay_window_gpu:
        env["REDIWM_NATIVE_OVERLAY_WINDOW_GPU"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_WINDOW_CLIP", None)
    if args.overlay_window_clip:
        env["REDIWM_NATIVE_OVERLAY_WINDOW_CLIP"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_EDGE_CURSOR", None)
    if args.overlay_edge_cursor:
        env["REDIWM_NATIVE_OVERLAY_EDGE_CURSOR"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_VALIDATION", None)
    if args.amd_validation:
        env["REDIWM_NATIVE_OVERLAY_VALIDATION"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_WINDOW_REUSE", None)
    if args.overlay_drag_window in ("cached", "damage", "damage-proof") or args.integrated_repair:
        env["REDIWM_NATIVE_OVERLAY_WINDOW_REUSE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_BACKGROUND_DAMAGE", None)
    env.pop("REDIWM_NATIVE_OVERLAY_BACKGROUND_PROOF", None)
    if args.overlay_drag_window in ("damage", "damage-proof") or args.integrated_repair:
        env["REDIWM_NATIVE_OVERLAY_BACKGROUND_DAMAGE"] = "1"
    if args.overlay_drag_window == "damage-proof":
        env["REDIWM_NATIVE_OVERLAY_BACKGROUND_PROOF"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_BACKGROUND_REUSE", None)
    if args.overlay_resize_benchmark in ("cached", "fast", "capacity", "padded") or args.overlay_drag_background == "cached" or args.integrated_repair:
        env["REDIWM_NATIVE_OVERLAY_BACKGROUND_REUSE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_RESIZE_COMMIT_ONLY", None)
    if args.overlay_resize_benchmark in ("fast", "capacity", "padded"):
        env["REDIWM_NATIVE_OVERLAY_RESIZE_COMMIT_ONLY"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_RESIZE_CAPACITY", None)
    if args.overlay_resize_benchmark in ("capacity", "padded"):
        env["REDIWM_NATIVE_OVERLAY_RESIZE_CAPACITY"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_RESIZE_PADDED", None)
    if args.overlay_resize_benchmark == "padded":
        env["REDIWM_NATIVE_OVERLAY_RESIZE_PADDED"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_RESIZE", None)
    if args.overlay_resize:
        env["REDIWM_NATIVE_OVERLAY_RESIZE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_REUSE", None)
    if args.overlay_reuse:
        env["REDIWM_NATIVE_OVERLAY_REUSE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_LIVE", None)
    if args.overlay_live:
        env["REDIWM_NATIVE_OVERLAY_LIVE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_WINDOW", None)
    if args.overlay_window_probe:
        env["REDIWM_NATIVE_OVERLAY_WINDOW"] = "1"
    if args.tiled_probe:
        env["REDIWM_NATIVE_TILED_PROBE"] = "1"
    env.pop("REDIWM_NATIVE_OVERLAY_PROBE", None)
    env.pop("REDIWM_NATIVE_OVERLAY_POINTER", None)
    if args.overlay_pointer_probe:
        env["REDIWM_NATIVE_OVERLAY_POINTER"] = "1"
    if args.overlay_probe:
        env["REDIWM_NATIVE_OVERLAY_PROBE"] = "1"
    if args.cursor_transition_trace:
        env["REDIWM_NATIVE_CURSOR_TRACE"] = "1"
        env["REDIWM_NATIVE_CURSOR_DIAGNOSTICS"] = "1"
    env.pop("REDIWM_NATIVE_CURSOR_PROBE", None)
    env.pop("REDIWM_NATIVE_CURSOR_IMMEDIATE", None)
    if args.cursor_probe:
        env["REDIWM_NATIVE_CURSOR_PROBE"] = "1"
        if args.cursor_probe == "immediate":
            env["REDIWM_NATIVE_CURSOR_IMMEDIATE"] = "1"
    if args.late_margin_ms is not None:
        env["REDIWM_NATIVE_LATE_MARGIN_MS"] = str(args.late_margin_ms)
    if args.late_schedule:
        env["REDIWM_NATIVE_MOVE_LATENCY"] = "1"
        env["REDIWM_NATIVE_LATE_SCHEDULE"] = "1"
    if args.phase_sweep:
        env["REDIWM_NATIVE_MOVE_SWEEP"] = "1"
    if args.profile_move_latency:
        env["REDIWM_NATIVE_MOVE_LATENCY"] = "1"
    if args.profile_kms_fence:
        env["REDIWM_NATIVE_KMS_FENCE"] = "1"
    if args.idle_benchmark:
        env["REDIWM_NATIVE_IDLE_PROBE"] = "1"
    env.pop("REDIWM_NATIVE_GPU_CAPTURE", None)
    env.pop("REDIWM_RECORDER_GPU_CAPTURE", None)
    env.pop("REDIWM_RECORDER_CADENCE_PROBE", None)
    env.pop("REDIWM_RECORDER_GRID_CADENCE", None)
    if args.gpu_capture:
        env["REDIWM_NATIVE_GPU_CAPTURE"] = "1"
        env["REDIWM_RECORDER_GPU_CAPTURE"] = "1"
        env["REDIWM_RECORDER_CADENCE_PROBE"] = "1"
        if args.capture_grid:
            env["REDIWM_RECORDER_GRID_CADENCE"] = "1"
    env["REDIWM_NATIVE_CAPTURE_REUSE"] = "0" if args.fresh_capture_staging else "1"
    if args.profile_kms or args.profile_kms_target:
        env["REDIWM_NATIVE_KMS_TIMING"] = "1"
    if args.profile_kms_target:
        env["REDIWM_NATIVE_KMS_TARGET"] = "1"
    log = root / "hardware.log"
    print(f"HEAD {actual}\nLocal VT {vt}\nPrivate test directory {root}\nLog {log}", flush=True)
    print("Your other login and files are not replaced. This test ends automatically. Do not lock or suspend yet.",
          flush=True)
    workload_ok = True
    with log.open("wb") as stream:
        stream.write((shlex.join(launch) + "\nWorkload: " + ("overlay-resize-" + args.overlay_resize_benchmark if args.overlay_resize_benchmark else "overlay-drag-" + args.overlay_drag_benchmark if args.overlay_drag_benchmark else "idle" if args.idle_benchmark else "comparison" if args.benchmark else "manual") + "\nResize scene: " + args.resize_scene + "\nLate scheduling: " + (args.overlay_drag_schedule if args.overlay_drag_schedule in ("adaptive-aware", "adaptive-guard4") else "adaptive" if args.adaptive_reserve else f"fixed-{args.late_margin_ms}ms" if args.late_margin_ms is not None else "half-refresh" if args.late_schedule else "immediate") + "\nCursor path: " + (args.cursor_probe or "default") + "\nCapture cadence: " + ("grid" if args.capture_grid else "relative") + "\nCapture staging: " + ("gpu" if args.gpu_capture else "fresh" if args.fresh_capture_staging else "reused") + "\n\n").encode())
        stream.flush()
        try:
            if args.benchmark or args.idle_benchmark or args.overlay_drag_benchmark or args.overlay_resize_benchmark:
                status, workload_ok = scripted_session(launch, env, root, args.duration, stream, args.wlroots, args.idle_benchmark, bool(args.overlay_drag_benchmark), args.resize_fixture if args.overlay_resize_benchmark else None, args.resize_scene, args.resize_fixture if complex_drag else None, bool(args.overlay_drag_window), args.amd_validation, args.shm_probe)
            else:
                status = subprocess.run(launch, cwd=root / "home", env=env, stdout=stream,
                                        stderr=subprocess.STDOUT, close_fds=True).returncode
        except OSError as err:
            stream.write(f"Could not launch native desktop: {err}\n".encode())
            status = 127
    acknowledged = workload_ok if args.wlroots else ready(log, root, args.supervised)
    print(f"Native process exit: {status}; readiness: {'observed' if acknowledged else 'NOT observed'}",
          flush=True)
    if args.supervised:
        print(f"Supervisor log: {root / ('state/rediwm/session.log' if args.wlroots else 'state/rediwm-native/session.log')}", flush=True)
    print(f"Private files retained at {root}. Physical visual checks require your confirmation.", flush=True)
    if args.wlroots and workload_ok:
        try:
            from hardware_workload import wlroots_trace_summary
            import json
            summary = wlroots_trace_summary((root / "state/rediwm/session.log").read_text(errors="replace"), (root / "workload.log").read_text(errors="replace"))
            print("wlroots-presentation-phases=" + json.dumps(summary, sort_keys=True), flush=True)
            (root / "wlroots-presentation-phases.json").write_text(json.dumps(summary, indent=2, sort_keys=True))
        except (OSError, RuntimeError, KeyError, ValueError) as err:
            print(f"wlroots presentation analysis failed: {err}", flush=True)
            workload_ok = False
    if args.profile_kms or args.profile_kms_target:
        timing_log = root / "state/rediwm-native/session.log" if args.supervised else log
        lines = timing_log.read_text(errors="replace").splitlines() if timing_log.exists() else []
        prefixes = ("clint-kms ", "clint-kms-deadlines ", "clint-kms-latency ")
        if args.profile_kms_target:
            prefixes += ("clint-kms-target ", "clint-kms-outliers ")
        if args.profile_kms_fence:
            prefixes += ("clint-kms-fence ",)
        rows = [line for line in lines if line.startswith(prefixes)]
        diagnostics = [line for line in lines if line.startswith("native KMS GPU ")]
        if diagnostics:
            print("\n".join(diagnostics), flush=True)
        if rows:
            print("\n".join(rows), flush=True)
        if args.overlay_drag_schedule:
            print("\n".join(line for line in lines if line.startswith("clint-kms-atomic ")), flush=True)
        if args.causal_schedule:
            print("\n".join(line for line in lines if line.startswith(("clint-causal-", "clint-writer-floor ", "clint-guard-", "clint-origin-"))), flush=True)
        if args.battery_decoration:
            print("\n".join(line for line in lines if line.startswith("clint-battery-policy ")), flush=True)
        if args.profile_kms_target:
            details = [line for line in lines if line.startswith(("clint-kms-outlier ", "clint-kms-fence-outlier "))]
            if details:
                print("\n".join(details), flush=True)
        # A partial summary cannot qualify a profiled run. Each controller
        # emits all three lines with the same head and connector identifiers.
        groups = [Counter(tuple(line.split()[1:3]) for line in rows if line.startswith(prefix)) for prefix in prefixes]
        if not groups[0] or any(group != groups[0] for group in groups[1:]):
            print("Complete KMS timing summary NOT observed (process may have exited uncleanly).", flush=True)
            return 1
    if args.shm_probe:
        from hardware_shm_upload import coverage, actual_coverage, retired_coverage
        session_log = root / "state/rediwm-native/session.log"
        rows = [row for row in session_log.read_text(errors="replace").splitlines()
                if row.startswith("clint-shm-upload ")] if session_log.exists() else []
        print("\n".join(rows), flush=True)
        try:
            print(coverage(rows, args.shm_probe), flush=True)
            all_rows = session_log.read_text(errors="replace").splitlines()
            actual = [line for line in all_rows if line.startswith("clint-shm-actual ")]
            print("\n".join(actual), flush=True)
            print(actual_coverage(rows, actual, args.shm_probe, args.shm_partial or args.shm_retired, args.shm_partial_proof, args.shm_retired), flush=True)
            if args.shm_retired:
                pool_rows = [line for line in all_rows if line.startswith("clint-shm-retired ")]
                print("\n".join(pool_rows), flush=True)
                print(retired_coverage(pool_rows, actual, args.shm_probe, args.shm_partial_proof), flush=True)
            from hardware_resize import gpu_pass_values
            gpu_rows = [line for line in all_rows if line.startswith("clint-resize-gpu")]
            print("\n".join(gpu_rows), flush=True)
            if not args.shm_partial_proof:
                gpu = gpu_pass_values(gpu_rows)
                if gpu["primary"]["samples"] < 235 or any(gpu[key]["samples"] for key in ("window", "background", "proof")):
                    raise RuntimeError("incomplete primary elapsed GPU accounting")
        except (RuntimeError, ValueError, KeyError) as err:
            print(f"shm-upload-FAIL: {err}", flush=True)
            workload_ok = False
    if args.overlay_resize_benchmark == "damage":
        from hardware_resize import repair_coverage
        session_log = root / "state/rediwm-native/session.log"
        repair_rows = [row for row in session_log.read_text(errors="replace").splitlines()
                       if row.startswith("clint-kms-repair ")] if session_log.exists() else []
        print("\n".join(repair_rows), flush=True)
        try:
            print(repair_coverage(repair_rows), flush=True)
        except (RuntimeError, ValueError, KeyError) as err:
            print(f"resize-repair-FAIL: {err}", flush=True)
            workload_ok = False
    if args.overlay_modifier:
        from hardware_overlay_modifier import coverage
        session_log = root / "state/rediwm-native/session.log"
        rows = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        print("\n".join(row for row in rows if row.startswith("clint-overlay-modifier ")), flush=True)
        try:
            print(coverage(rows, args.overlay_modifier, args.overlay_modifier_proof), flush=True)
        except (RuntimeError, ValueError, KeyError) as err:
            print(f"overlay-modifier-FAIL: {err}", flush=True)
            workload_ok = False
    if args.primary_modifier:
        from hardware_primary_modifier import coverage
        session_log = root / "state/rediwm-native/session.log"
        rows = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        print("\n".join(row for row in rows if row.startswith("clint-primary-modifier ")), flush=True)
        try:
            print(coverage(rows, args.primary_modifier), flush=True)
        except (RuntimeError, ValueError, KeyError) as err:
            print(f"primary-modifier-FAIL: {err}", flush=True)
            workload_ok = False
    if args.repair_proof:
        from hardware_resize import repair_proof_coverage
        session_log = root / "state/rediwm-native/session.log"
        rows = [row for row in session_log.read_text(errors="replace").splitlines()
                if row.startswith("clint-kms-repair-proof ")] if session_log.exists() else []
        print("\n".join(rows), flush=True)
        try:
            print(repair_proof_coverage(rows), flush=True)
        except (RuntimeError, ValueError, KeyError) as err:
            print(f"resize-repair-proof-FAIL: {err}", flush=True)
            workload_ok = False
    if args.profile_resize_gpu:
        from hardware_resize import gpu_coverage
        session_log = root / "state/rediwm-native/session.log"
        rows = [line for line in session_log.read_text(errors="replace").splitlines()
                if line.startswith(("clint-resize-gpu ", "clint-resize-gpu-pass "))] if session_log.exists() else []
        print("\n".join(rows), flush=True)
        try:
            gpu_coverage(rows, args.overlay_live)
            print("resize-gpu-PASS: complete elapsed GPU pass accounting", flush=True)
        except (RuntimeError, KeyError, ValueError) as err:
            print(f"resize-gpu-FAIL: {err}", flush=True)
            workload_ok = False
    if args.overlay_live:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        rows = [line for line in lines if line.startswith("clint-live-overlay")]
        print("\n".join(rows), flush=True)
        summaries = [line for line in rows if line.startswith("clint-live-overlay summary ")]
        if not summaries or any("FAIL" in line for line in rows):
            print("Live overlay qualification did not complete.", flush=True)
            return 1
        match = re.search(r"entered=(\d+) frames=(\d+) exited=(\d+) rejected=\d+ completed=(\d+) restored=(\d+)", summaries[-1])
        reason_rows = [line for line in rows if line.startswith("clint-live-overlay rejections ")]
        try:
            from hardware_overlay_drag import check_rejections, promotion_coverage, resize_coverage, overlay_fields
            check_rejections(summaries[-1], reason_rows)
            if args.overlay_drag_benchmark:
                from hardware_overlay_drag import HZ, SECONDS, PHASES
                print(promotion_coverage(summaries[-1], args.overlay_reuse, HZ * SECONDS * (1 if complex_drag or args.amd_validation else len(PHASES)), not complex_drag), flush=True)
            if args.overlay_resize:
                resize_rows = [line for line in rows if line.startswith("clint-live-overlay resize ")]
                if args.overlay_resize_benchmark:
                    from hardware_resize import benchmark_coverage, cost_coverage, capacity_coverage, padded_coverage
                    print(benchmark_coverage(resize_rows), flush=True)
                    cost_rows = [line for line in rows if line.startswith("clint-live-overlay resize-cost ")]
                    print(cost_coverage(resize_rows, cost_rows, args.overlay_resize_benchmark in ("cached", "fast", "capacity", "padded"),
                                        summary=summaries[-1], fast=args.overlay_resize_benchmark in ("fast", "capacity", "padded")), flush=True)
                    capacity_rows = [line for line in rows if line.startswith("clint-live-overlay resize-capacity ")]
                    print(capacity_coverage(resize_rows, cost_rows, capacity_rows, args.overlay_resize_benchmark in ("capacity", "padded"),
                                            padded=args.overlay_resize_benchmark == "padded"), flush=True)
                    if args.overlay_resize_benchmark in ("capacity", "padded"):
                        padded_rows = [line for line in rows if line.startswith("clint-live-overlay resize-padded ")]
                        print(padded_coverage(resize_rows, padded_rows, args.overlay_resize_benchmark == "padded",
                                              baseline_proof_us=overlay_fields(capacity_rows[0])["proof_us"]), flush=True)
                else:
                    print(resize_coverage(resize_rows), flush=True)
        except (KeyError, ValueError, RuntimeError) as err:
            print(f"overlay coverage-FAIL: {err}", flush=True)
            return 1
        if not match or int(match[1]) == 0 or int(match[2]) <= int(match[1]) or match[1] != match[3] or match[2] != match[4] or match[3] != match[5]:
            print("No complete promoted movement and demotion cycle observed.", flush=True)
            return 1
        if args.overlay_reuse:
            stats = re.search(r"repainted=(\d+) reused=(\d+) reused_completed=(\d+) reuse_rejected=(\d+) readbacks=(\d+) readback_failed=(\d+)", summaries[-1])
            if (not stats or stats[2] != stats[3] or int(stats[1]) + int(stats[2]) != int(match[2]) or int(stats[6]) != 0 or
                    (int(stats[2]) != 0 and int(stats[5]) == 0) or (not complex_drag and int(stats[2]) == 0)):
                print("No complete position-only overlay reuse observed.", flush=True)
                return 1
        if args.overlay_edge_cursor:
            edge = re.search(r"edge_attempted=(\d+) edge_accepted=(\d+) edge_completed=(\d+) edge_rejected=(\d+)", summaries[-1])
            if not edge or int(edge[2]) == 0 or edge[2] != edge[3] or int(edge[1]) != int(edge[2]) + int(edge[4]):
                print("No complete clipped-cursor overlay presentation observed.", flush=True)
                return 1
        if args.overlay_window_clip:
            clip = re.search(r"window_clip_attempted=(\d+) window_clip_accepted=(\d+) window_clip_completed=(\d+) window_clip_rejected=(\d+)", summaries[-1])
            if not clip or int(clip[2]) == 0 or clip[2] != clip[3] or int(clip[1]) != int(clip[2]) + int(clip[4]):
                print("No complete clipped-window overlay presentation observed.", flush=True)
                return 1
    if args.overlay_window_probe:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        rows = [line for line in lines if line.startswith("clint-window-overlay")]
        if rows:
            print("\n".join(rows), flush=True)
        if not any(row.startswith("clint-window-overlay PASS ") for row in rows):
            print("No actual grabbed window passed overlay TEST_ONLY", flush=True)
            return 1
    if args.tiled_probe:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        rows = [line for line in lines if line.startswith("clint-tile-")]
        print("\n".join(rows), flush=True)
        if not any(row.startswith("clint-tile-probe PASS ") for row in rows):
            print("Tiled-layout probe did not complete with unchanged active scanout", flush=True)
            return 1
    if args.overlay_pointer_probe:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        rows = [line for line in lines if line.startswith("clint-overlay-pointer")]
        if rows:
            print("\n".join(rows), flush=True)
        if not any(row.startswith("clint-overlay-pointer PASS ") for row in rows):
            print("Paired pointer and overlay probe did not complete", flush=True)
            return 1
    if args.overlay_probe:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        rows = [line for line in lines if line.startswith("clint-overlay")]
        if rows:
            print("\n".join(rows), flush=True)
        if not any(row.startswith("clint-overlay PASS ") for row in rows):
            print("Overlay probe did not complete and detach", flush=True)
            return 1
    if args.cursor_probe:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        rows = [line for line in lines if line.startswith("clint-cursor ")]
        if rows:
            print("\n".join(rows), flush=True)
        groups = [dict(token.split("=", 1) for token in line.split()[1:]) for line in rows]
        if len(groups) != 2 or {row.get("dragging") for row in groups} != {"0", "1"}:
            print("Complete single-head cursor samples NOT observed", flush=True)
            return 1
        for row in groups:
            accounted = sum(int(row[field]) for field in ("excluded", "noop", "coalesced", "abandoned", "invalid", "accepted"))
            if accounted != int(row["events"]) or int(row["accepted"]) == 0 or int(row["invalid"]):
                print("Cursor accounting incomplete or no usable samples; move the pointer and drag a window in both runs", flush=True)
                return 1
        if args.cursor_probe == "immediate" and sum(int(row["fast"]) for row in groups) == 0:
            print("No immediate hardware cursor move succeeded", flush=True)
            return 1
    if args.late_schedule:
        session_log = root / "state/rediwm-native/session.log"
        lines = session_log.read_text(errors="replace").splitlines() if session_log.exists() else []
        try:
            from hardware_workload import late_schedule_summary, adaptive_reserve_summary
            print(late_schedule_summary(lines, args.idle_benchmark, args.late_margin_ms or 0, args.adaptive_reserve), flush=True)
            if args.adaptive_reserve:
                print(adaptive_reserve_summary(lines, args.idle_benchmark), flush=True)
                if args.overlay_drag_schedule in ("adaptive-aware", "adaptive-guard4"):
                    from hardware_overlay_drag import adaptive_uncertainty_summary, adaptive_guard_summary
                    print(adaptive_uncertainty_summary(lines), flush=True)
                    print(adaptive_guard_summary(lines, 4000 if args.overlay_drag_schedule == "adaptive-guard4" else 2000), flush=True)
        except (KeyError, ValueError, RuntimeError) as err:
            print(f"late-schedule-FAIL: {err}", flush=True)
            workload_ok = False
    if args.overlay_drag_benchmark:
        from hardware_overlay_drag import drag_latency_summary, atomic_schedule_summary, move_background_coverage, background_damage_coverage, HZ, SECONDS, PHASES
        session_log = root / "state/rediwm-native/session.log"
        try:
            drag_log = session_log.read_text(errors="replace")
            print(drag_latency_summary(drag_log, HZ * SECONDS * (1 if complex_drag or args.amd_validation else len(PHASES))), flush=True)
            print("drag-latency-PASS: complete request-to-presentation accounting", flush=True)
            if complex_drag:
                lines = drag_log.splitlines()
                gpu_rows = [row for row in lines if row.startswith(("clint-resize-gpu ", "clint-resize-gpu-pass "))]
                layer = "window" if args.overlay_drag_window else "background"
                move_rows = [row for row in lines if row.startswith(f"clint-live-overlay move-{layer} ")]
                summaries = [row for row in lines if row.startswith("clint-live-overlay summary ")]
                if args.overlay_drag_window != "damage-proof":
                    print("\n".join(gpu_rows), flush=True)
                    print(move_background_coverage(summaries[-1], move_rows, gpu_rows, (args.overlay_drag_window or args.overlay_drag_background) in ("cached", "damage"), retain_window=bool(args.overlay_drag_window)), flush=True)
                if args.overlay_drag_window in ("damage", "damage-proof"):
                    damage_rows = [row for row in lines if row.startswith("clint-live-overlay background-damage ")]
                    print(background_damage_coverage(damage_rows, summaries[-1], move_rows, gpu_rows, args.overlay_drag_window == "damage-proof"), flush=True)
            if args.overlay_drag_schedule:
                print(atomic_schedule_summary(session_log.read_text(errors="replace")), flush=True)
            if args.causal_schedule:
                from hardware_overlay_schedule_compare import causal_coverage
                print(causal_coverage(drag_log.splitlines(), args.writer_floor), flush=True)
            if args.availability_probe:
                from hardware_overlay_schedule_compare import guard_coverage
                print(guard_coverage(drag_log.splitlines()), flush=True)
            if args.origin_probe:
                from hardware_overlay_schedule_compare import origin_coverage
                print(origin_coverage(drag_log.splitlines()), flush=True)
            if args.battery_decoration:
                from hardware_overlay_schedule_compare import battery_coverage
                receipt, goal = battery_coverage(drag_log.splitlines(), args.battery_decoration)
                print(receipt, flush=True)
                if args.battery_decoration == "static":
                    print("battery-zero-late-goal-" + ("PASS" if goal else "FAIL"), flush=True)
                    if not goal:
                        workload_ok = False
            if args.writer_floor:
                from hardware_overlay_schedule_compare import writer_floor_coverage
                print(writer_floor_coverage(drag_log.splitlines()), flush=True)
        except (OSError, RuntimeError, ValueError, KeyError) as err:
            print(f"drag-latency-FAIL: {err}", flush=True)
            workload_ok = False
    if args.amd_validation:
        try:
            from hardware_amd_validation import summarize
            from hardware_overlay_drag import overlay_fields
            session = (root / "state/rediwm-native/session.log").read_text(errors="strict")
            workload = (root / "workload.log").read_text(errors="strict")
            kind = "position" if args.overlay_drag_benchmark else "resize"
            name = "summary" if kind == "position" else "resize"
            rows = [overlay_fields(line) for line in session.splitlines() if line.startswith(f"clint-live-overlay {name} ")]
            if len(rows) != 1:
                raise RuntimeError("missing unique overlay completion summary")
            expected = rows[0]["reused_completed" if kind == "position" else "size_changes"]
            trace = (root / "amd-validation.trace").read_text(errors="strict") if args.amd_validation == "trace" else ""
            result = summarize(session, workload, trace, args.amd_validation, kind, expected)
            if kind == "resize":
                plane_rows = [overlay_fields(line) for line in session.splitlines() if line.startswith("clint-live-overlay resize-padded ")]
                counts = dict(word.split("=", 1) for word in result.split() if "=" in word)
                if (len(plane_rows) != 1 or int(counts["plane_changed_samples"]) != plane_rows[0]["plane_changed"] or
                        int(counts["plane_same_samples"]) != plane_rows[0]["plane_same"]):
                    raise RuntimeError("measured atomic plane dimensions do not match accepted frame accounting")
            print(result, flush=True)
        except (OSError, RuntimeError, ValueError, KeyError) as err:
            print(f"amd-validation-FAIL: {err}", flush=True)
            workload_ok = False
    if args.profile_move_latency:
        from hardware_workload import move_latency_summary
        session_log = root / "state/rediwm-native/session.log"
        try:
            summary = move_latency_summary(session_log.read_text(errors="replace"),
                                           48 * (59 if args.phase_sweep else 60), args.phase_sweep)
            print("move-latency-PASS: complete movement accounting (not a comparative latency gate)", flush=True)
            for row in summary:
                print(row, flush=True)
        except (OSError, ValueError, KeyError, RuntimeError) as err:
            print(f"move-latency-FAIL: {err}", flush=True)
            workload_ok = False
    if args.gpu_capture:
        session_log = root / "state/rediwm-native/session.log"
        contents = session_log.read_text(errors="replace") if session_log.exists() else ""
        deliveries = [line for line in contents.splitlines() if line.startswith("native GPU capture delivered=")]
        encoder = [line for line in contents.splitlines() if "gpu capture recording through" in line]
        fallback = [line for line in contents.splitlines() if "gpu capture unavailable:" in line]
        print("\n".join(deliveries + encoder + fallback), flush=True)
        try:
            from hardware_workload import capture_cadence_summary
            print(capture_cadence_summary(contents, args.capture_grid, deliveries), flush=True)
        except (ValueError, KeyError, RuntimeError) as err:
            print(f"capture-cadence-FAIL: {err}", flush=True)
            workload_ok = False
        if not deliveries or not encoder or fallback:
            print("DMA-BUF recording transport NOT qualified.", flush=True)
            workload_ok = False
    if status not in (0, 124) or not acknowledged or not workload_ok:
        print("\n".join(log.read_text(errors="replace").splitlines()[-20:]), flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
