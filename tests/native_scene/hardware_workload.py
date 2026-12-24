#!/usr/bin/env python3
"""Deterministic GLX + managed recording workload in a disposable KMS session.

Only the hardware harness can supply the inherited connected IPC channel.
Use compositor window-move IPC, not host-wide keyboard/mouse injection. Record
actual timing/counts and fail on missing windows, recording, or receipt.
"""
from __future__ import annotations

import argparse
import ctypes as C
import json
import struct
import sys
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import time


def wait_for(predicate, label, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise RuntimeError(label)


class Control:
    def __init__(self, fd):
        self.socket = socket.socket(fileno=fd)
        self.socket.settimeout(8)
        self.measure_moves = False

    def ask(self, command):
        self.socket.sendall(command.encode("ascii"))
        reply = self.socket.recv(4097)
        if not reply or len(reply) > 4096:
            raise RuntimeError("invalid benchmark IPC reply")
        return reply.decode("utf-8")

    def expect(self, command):
        reply = self.ask(command)
        if reply != "ok":
            raise RuntimeError(f"{command}: {reply}")

    def recording(self):
        state, receipt = self.ask("record-status").split()
        return state, int(receipt)

    def info(self, runtime):
        reply = self.ask("info").splitlines()
        if len(reply) != 5 or reply[0] != "ok" or not re.fullmatch(r":\d+", reply[1]):
            raise RuntimeError(f"private X11 endpoint unavailable: {reply[:1]}")
        authority = Path(reply[2]).resolve(strict=True)
        if not authority.is_relative_to(runtime.resolve(strict=True)):
            raise RuntimeError("refusing non-private Xauthority")
        return reply[1], str(authority), *map(int, reply[3].split()), int(reply[4])

    def box(self, _):
        values = self.ask("window").split()
        if values[0] != "ok" or len(values) != 5:
            return None
        return tuple(map(int, values[1:]))

    def position(self, _, x, y):
        command = f"measure-move {x} {y} {time.monotonic_ns()}" if self.measure_moves else f"move {x} {y}"
        reply = self.ask(command).split()
        if len(reply) != 5 or reply[0] != "ok" or tuple(map(int, reply[1:3])) != (x,y):
            raise RuntimeError(f"native window move refused: {reply}")

    def begin_metrics(self):
        self.measure_moves = os.environ.get("REDIWM_NATIVE_MOVE_LATENCY") == "1"

    def end_metrics(self):
        self.measure_moves = False

    def close(self):
        self.socket.close()


class WlrootsControl:
    def __init__(self, runtime):
        sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
        from ipc_client import IPCClient
        from ui_driver import UIDriver
        self.ipc = IPCClient(runtime, timeout=8).connect()
        self.runtime = runtime
        self.ui = UIDriver(self.ipc)
        self.window_id = None
        self.started = False
        self.home = Path(os.environ["HOME"])
        self.receipts = self.home / "Videos" / "Recordings"

    def info(self, runtime):
        self.ipc.wait_for("wallpaper_presented", timeout_ms=10000)
        info = self.ipc.get_runtime()
        outputs = self.ipc.get_outputs()
        if info.get("nested") or info.get("backend") not in ("drm", "multi") or info.get("renderer") != "gles2" or info.get("renderer_fallback") or len(outputs) != 1:
            raise RuntimeError(f"not the required private physical GLES2 wlroots session: {info}")
        if not Path(self.ipc.socket_path).resolve().is_relative_to(runtime.resolve()):
            raise RuntimeError("refusing IPC outside private runtime")
        display = info.get("xwayland_display") or ""
        if not re.fullmatch(r":\d+", display):
            raise RuntimeError("private wlroots Xwayland display unavailable")
        pid, uid, _ = struct.unpack("3i", self.ipc.sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if uid != os.getuid() or pid <= 0:
            raise RuntimeError("unexpected compositor peer")
        output = outputs[0]
        print(f"workload-wlroots-runtime={json.dumps(info, sort_keys=True)} output={json.dumps(output, sort_keys=True)}", flush=True)
        return display, None, output["logical_width"], output["logical_height"], pid

    def box(self, _):
        candidates = [w for w in self.ipc.get_windows() if w.get("backend") == "xwayland" and (w.get("title") or "").lower() == "glxgears"]
        if not candidates:
            return None
        if len(candidates) != 1:
            raise RuntimeError("ambiguous wlroots GLX window")
        window = candidates[0]
        self.window_id = window["id"]
        return tuple(window[k] for k in ("x", "y", "width", "height"))

    def position(self, _, x, y):
        if self.window_id is None:
            raise RuntimeError("no wlroots GLX window")
        self.ipc.action("move_window_to", {"id": self.window_id, "x": x, "y": y})

    def recording(self):
        active = self.ipc.query("get_capture_state")["active_sessions"]
        published = sum(1 for p in self.receipts.glob("Recording-*.mp4") if p.stat().st_size > 0)
        if active:
            return "recording", published
        if self.started:
            return "starting", published
        if list(self.receipts.glob("*.part-*")):
            return "saving", published
        return "idle", published

    def expect(self, command):
        if command == "record-start":
            if self.recording()[0] != "idle":
                raise RuntimeError("wlroots recorder busy")
            self.ipc.key(29, True)
            self.ipc.key(42, True)
            try:
                self.ipc.key_down_up(19)
            finally:
                self.ipc.key(42, False)
                self.ipc.key(29, False)
            wait_for(lambda: self.ui.widgets("capture_picker"), "recording picker unavailable")
            self.ui.panel_click("capture_picker", "monitor")
            self.started = True
        elif command == "record-stop" and self.started:
            self.ui.panel_click("taskbar", "capture_indicator")
            self.started = False
        else:
            raise RuntimeError(f"unknown or unowned recording request: {command}")

    def begin_metrics(self):
        self.ipc.get_perf()  # Initialize the existing GPU timer before resetting.
        self.ipc.reset_perf()

    def end_metrics(self):
        data = self.ipc.get_perf()
        path = self.runtime.parent / "wlroots-perf.json"
        path.write_text(json.dumps(data, indent=2, sort_keys=True))
        frame = data.get("frame_work", {})
        print("workload-wlroots-perf=" + json.dumps({k: data.get(k) for k in ("output_commits", "output_failed_commits", "missed_frames", "capture_sdr_copies", "refresh_hz")}, sort_keys=True), flush=True)
        print("workload-wlroots-frame-work=" + json.dumps({k: frame.get(k) for k in ("cpu_frame", "scene_commit_cpu", "gpu_elapsed", "gpu_timing_available")}, sort_keys=True), flush=True)

    def close(self):
        self.ipc.close()



class X11:
    """Minimal Xlib client: only query/move the one private test window."""
    def __init__(self, display):
        self.lib = C.CDLL("libX11.so.6")
        ptr, win = C.c_void_p, C.c_ulong
        def bind(name, args, result):
            fn = getattr(self.lib, name)
            fn.argtypes, fn.restype = args, result
            return fn
        self.open = bind("XOpenDisplay", [C.c_char_p], ptr)
        self.close = bind("XCloseDisplay", [ptr], C.c_int)
        self.root_window = bind("XDefaultRootWindow", [ptr], win)
        self.query = bind("XQueryTree", [ptr, win, C.POINTER(win), C.POINTER(win), C.POINTER(C.POINTER(win)), C.POINTER(C.c_uint)], C.c_int)
        self.fetch = bind("XFetchName", [ptr, win, C.POINTER(ptr)], C.c_int)
        self.free = bind("XFree", [ptr], C.c_int)
        self.move = bind("XMoveWindow", [ptr, win, C.c_int, C.c_int], C.c_int)
        self.flush = bind("XFlush", [ptr], C.c_int)
        self.geometry = bind("XGetGeometry", [ptr, win, C.POINTER(win), C.POINTER(C.c_int), C.POINTER(C.c_int), C.POINTER(C.c_uint), C.POINTER(C.c_uint), C.POINTER(C.c_uint), C.POINTER(C.c_uint)], C.c_int)
        self.display = self.open(display.encode())
        if not self.display:
            raise RuntimeError("cannot connect to the private Xwayland display")
        self.root = self.root_window(self.display)

    def find_gears(self):
        root, parent = C.c_ulong(), C.c_ulong()
        children = C.POINTER(C.c_ulong)()
        count = C.c_uint()
        if not self.query(self.display, self.root, C.byref(root), C.byref(parent), C.byref(children), C.byref(count)):
            return None
        matches = []
        try:
            for window in children[:count.value]:
                name = C.c_void_p()
                if self.fetch(self.display, window, C.byref(name)) and name.value:
                    try:
                        if C.string_at(name).lower() == b"glxgears":
                            matches.append(window)
                    finally:
                        self.free(name)
        finally:
            if children:
                self.free(C.cast(children, C.c_void_p))
        if len(matches) > 1:
            raise RuntimeError("ambiguous private GLX test window")
        return matches[0] if matches else None

    def box(self, window):
        root = C.c_ulong()
        x, y = C.c_int(), C.c_int()
        width, height, border, depth = (C.c_uint() for _ in range(4))
        if not self.geometry(self.display, window, C.byref(root), C.byref(x), C.byref(y), C.byref(width), C.byref(height), C.byref(border), C.byref(depth)):
            raise RuntimeError("GLX window geometry unavailable")
        return x.value, y.value, width.value, height.value

    def position(self, window, x, y):
        self.move(self.display, window, x, y)
        self.flush(self.display)


def points(seconds, hz, dx, dy):
    # Integer arithmetic: a continuous four-second rectangle, repeating at
    # the same sample count. No randomized events or cumulative sleep drift.
    period = hz * 4
    for index in range(seconds * hz):
        leg, step = divmod(index % period, hz)
        x = (step * dx // hz if leg == 0 else dx if leg == 1 else dx - step * dx // hz if leg == 2 else 0)
        y = (0 if leg == 0 else step * dy // hz if leg == 1 else dy if leg == 2 else dy - step * dy // hz)
        yield 32 + x, 32 + y


def move_phase(x11, window, seconds, hz, dx, dy, gears):
    start = time.monotonic()
    worst = 0.0
    count = 0
    last = None
    for count, (x, y) in enumerate(points(seconds, hz, dx, dy), 1):
        due = start + (count - 1) / hz
        time.sleep(max(0, due - time.monotonic()))
        if gears.poll() is not None:
            raise RuntimeError("glxgears exited during movement")
        delay = time.monotonic() - due
        worst = max(worst, delay)
        if delay > 0.250:
            raise RuntimeError(f"movement schedule missed by {delay:.3f}s")
        x11.position(window, x, y)
        last = (x, y)
    time.sleep(max(0, start + seconds - time.monotonic()))
    wait_for(lambda: (x11.box(window) or ())[:2] == last, "X11 movement did not settle", 2)
    print(f"workload-move seconds={seconds} hz={hz} requests={count} worst_late_ms={worst*1000:.3f} elapsed_ms={(time.monotonic()-start)*1000:.3f} start_ns={round(start*1e9)} end_ns={time.monotonic_ns()}", flush=True)


def process_sample(pid):
    proc = Path(f"/proc/{pid}")
    fields = (proc / "stat").read_text().rsplit(")", 1)[1].split()
    cpu_s = (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")
    sample = {"cpu_s": cpu_s, "threads": int(fields[17]), "fds": None}
    try:
        sample["fds"] = len(list((proc / "fd").iterdir()))
    except OSError:
        pass
    try:
        for line in (proc / "smaps_rollup").read_text().splitlines():
            if line.startswith("Pss:"):
                sample["pss_kib"] = int(line.split()[1])
                break
    except OSError:
        sample["pss_kib"] = None
    return sample



def wlroots_trace_summary(log_text, workload_text):
    """Count actual presentation events in active phase windows.

    Sequence gaps are NOT the native guarded target metric. Output can be
    intentionally idle before new damage is ready; report gaps separately.
    """
    phases = [(int(a), int(b)) for a,b in re.findall(r"^workload-move .* start_ns=(\d+) end_ns=(\d+)$", workload_text, re.M)]
    if len(phases) != 3:
        raise RuntimeError("missing comparative workload phase timestamps")
    presentations = []
    for line in log_text.splitlines():
        match = re.search(r"frame_trace\): P (.*)$", line)
        if not match:
            continue
        fields = dict(word.split("=", 1) for word in match[1].split())
        if not int(fields["presented"]):
            continue
        presentations.append((fields["out"], int(fields["when"]), int(fields["vseq"])))
    if not presentations:
        raise RuntimeError("no wlroots presentation trace; use the frame-trace build")
    summaries = []
    for index, (start,end) in enumerate(phases):
        rows = sorted((when, seq, output) for output,when,seq in presentations if start <= when < end)
        if not rows:
            raise RuntimeError(f"no presentation events in phase {index}")
        if len({row[2] for row in rows}) != 1:
            raise RuntimeError("expected one physical output")
        gaps = [(b[1] - a[1]) & 0xffffffff for a,b in zip(rows, rows[1:])]
        summaries.append({"phase": ("before", "recording", "after")[index], "presentations":len(rows), "sequence_gaps":sum(g-1 for g in gaps if 0 < g < 32), "large_or_invalid_gaps":sum(not 0<g<32 for g in gaps)})
    return summaries

def capture_cadence_summary(log, grid, deliveries):
    rows = [line for line in log.splitlines() if line.startswith("recorder-cadence ")]
    if len(rows) != 1 or len(deliveries) != 1:
        raise RuntimeError("missing or multiple capture cadence summaries")
    values = dict((k, int(v)) for k, v in (word.split("=", 1) for word in rows[0].split()[1:]))
    if values["grid"] != int(grid) or values["invalid_time"]:
        raise RuntimeError("wrong capture clock mode or invalid presentation time")
    delivered = int(deliveries[0].split("=")[1])
    # A stop may land between one compositor ready and recorder dispatch.
    if not 0 <= delivered - values["ready"] <= 1 or not 0 <= values["requests"] - delivered <= 1:
        raise RuntimeError("capture request/ready accounting disagrees")
    if values["gaps"] != values["ready"] - 1 or values["short_gaps"] + values["long_gaps"] > values["gaps"]:
        raise RuntimeError("invalid capture gap accounting")
    return rows[0]


def late_schedule_summary(lines, idle, margin_ms=0, adaptive=False):
    rows = [line for line in lines if line.startswith("clint-late-schedule ")]
    if len(rows) != 1:
        raise RuntimeError("missing or repeated late scheduling summary")
    values = dict((k, int(v)) for k, v in (word.split("=", 1) for word in rows[0].split()[1:]))
    if set(values) != {"arms", "fires", "cancelled", "errors", "max_delay_ms", "margin_ms", "backed_off"} or any(v < 0 for v in values.values()):
        raise RuntimeError("invalid late scheduling counters")
    if values["errors"] or values["arms"] != values["fires"] + values["cancelled"]:
        raise RuntimeError("unresolved or failed deadline timer")
    if values["margin_ms"] != margin_ms or values["backed_off"]:
        raise RuntimeError("fixed-margin experiment did not retain its requested budget")
    if idle and any(values.values()):
        raise RuntimeError("unexpected timer in idle/Calendar workload")
    if not idle and (values["arms"] < 100 or values["fires"] < 100 or not 0 < values["max_delay_ms"] <= (50 if adaptive else 51 - margin_ms if margin_ms else 26)):
        raise RuntimeError("late scheduling did not exercise its bounded timer")
    return rows[0]



def adaptive_reserve_summary(lines, idle):
    rows = [line for line in lines if line.startswith("clint-adaptive-reserve ")]
    if len(rows) != 1:
        raise RuntimeError("missing or repeated adaptive reserve summary")
    metrics = dict((k, int(v)) for k, v in (word.split("=", 1) for word in rows[0].split()[1:]))
    required = {"samples", "healthy", "risk_events", "widened", "tightened", "epochs", "min_us", "max_us", "final_us"}
    if set(metrics) != required or any(v < 0 for v in metrics.values()):
        raise RuntimeError("malformed adaptive reserve counters")
    if idle:
        if any(metrics.values()):
            raise RuntimeError("adaptive reserve queried or trained while idle")
    else:
        if metrics["epochs"] != 1 or metrics["samples"] < 120 or metrics["healthy"] > metrics["samples"]:
            raise RuntimeError("insufficient fresh single-output adaptive evidence")
        if metrics["widened"] > metrics["risk_events"] or metrics["tightened"] * 120 > metrics["healthy"]:
            raise RuntimeError("adaptive reserve changed without supporting evidence")
        if not 2000 <= metrics["min_us"] <= metrics["final_us"] <= metrics["max_us"] <= 50000:
            raise RuntimeError("adaptive reserve outside supported bounds")
    return rows[0]

def move_latency_summary(log, expected_requests=2880, phase_sweep=False):
    rows = [line for line in log.splitlines() if line.startswith("clint-move-latency ")]
    if len(rows) != 2:
        raise RuntimeError("expected two movement summaries on one unchanged head")
    fields = [dict((key, int(value)) for key, value in
                   (word.split("=", 1) for word in row.split()[1:])) for row in rows]
    required = {"head", "connector", "recording", "requests", "noop", "coalesced",
                "invalid", "abandoned", "presented", "mean_us", "p50_upper_us",
                "p95_upper_us", "p99_upper_us", "max_us", "publish_mean_us",
                "publish_p95_upper_us", "ipc_mean_us", "ipc_p50_upper_us",
                "ipc_p95_upper_us", "ipc_p99_upper_us", "ipc_max_us"}
    if any(set(row) != required or any(v < 0 for v in row.values()) for row in fields):
        raise RuntimeError("malformed movement summary")
    if len({(row["head"], row["connector"]) for row in fields}) != 1 or {row["recording"] for row in fields} != {0, 1}:
        raise RuntimeError("unexpected output or recording buckets")
    if sum(row["requests"] for row in fields) != expected_requests:
        raise RuntimeError("not every movement request accounted for")
    for row in fields:
        if row["requests"] != sum(row[key] for key in ("noop", "coalesced", "invalid", "abandoned", "presented")):
            raise RuntimeError("movement accounting does not balance")
        if row["invalid"] or row["abandoned"] or not row["presented"]:
            raise RuntimeError("invalid, abandoned or missing movement samples")
        if not 0 < row["p50_upper_us"] <= row["p95_upper_us"] <= row["p99_upper_us"]:
            raise RuntimeError("invalid latency distribution")
        if not row["mean_us"] <= row["ipc_mean_us"] or not 0 < row["ipc_p50_upper_us"] <= row["ipc_p95_upper_us"] <= row["ipc_p99_upper_us"]:
            raise RuntimeError("invalid IPC latency distribution")
    # Superseded requests are explicitly reported, not silently discarded or
    # assigned a latency from a frame containing a newer position.
    if phase_sweep:
        rows += move_phase_summary(log, fields)
    return rows


def move_phase_summary(log, totals):
    """Reject phase-biased evidence: counts must agree with primary latency."""
    phase_lines = [line for line in log.splitlines() if line.startswith("clint-move-phase ")]
    stage_lines = [line for line in log.splitlines() if line.startswith("clint-move-stage ")]
    if len(phase_lines) != 18 or len(stage_lines) != 2:
        raise RuntimeError("incomplete phase or queue-stage summary")
    def decode(line):
        return dict((key, int(value)) for key, value in
                    (word.split("=", 1) for word in line.split()[1:]))
    phases = [decode(line) for line in phase_lines]
    stages = [decode(line) for line in stage_lines]
    for total in totals:
        keys = ("head", "connector", "recording")
        group = [row for row in phases if all(row.get(k) == total[k] for k in keys)]
        stage = [row for row in stages if all(row.get(k) == total[k] for k in keys)]
        if len(group) != 9 or {row["bin"] for row in group} != set(range(9)) or len(stage) != 1:
            raise RuntimeError("missing or duplicated phase bin")
        if sum(row["arrivals"] for row in group) != total["requests"] - total["noop"] or sum(row["presented"] for row in group) != total["presented"] or stage[0]["samples"] != total["presented"]:
            raise RuntimeError("phase and stage counts do not balance")
        if any(not 0 <= row["busy"] <= row["arrivals"] or not 0 <= row["presented"] <= row["arrivals"] for row in group):
            raise RuntimeError("impossible phase counts")
        if any(row["arrivals"] < 10 for row in group if row["bin"] < 8):
            raise RuntimeError("not every vblank phase sampled; repeat or change cadence")
        if next(row["arrivals"] for row in group if row["bin"] == 8) > max(2, total["requests"] // 20):
            raise RuntimeError("too many unclassified vblank phases")
        if abs(total["ipc_mean_us"] - stage[0]["before_queue_mean_us"] - stage[0]["queued_mean_us"]) > 2:
            raise RuntimeError("latency stage means do not balance")
    return stage_lines + phase_lines


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--fd", type=int)
    modes.add_argument("--wlroots", action="store_true")
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--gears-log", type=Path, required=True)
    args = parser.parse_args()
    hz = 59 if os.environ.get("REDIWM_NATIVE_MOVE_SWEEP") == "1" else 60
    control = WlrootsControl(args.runtime) if args.wlroots else Control(args.fd)
    x11 = None
    gears = None
    started = False
    try:
        display, authority, logical_w, logical_h, compositor_pid = control.info(args.runtime)
        os.environ["DISPLAY"] = display
        if authority is not None:
            os.environ["XAUTHORITY"] = authority
        else:
            os.environ.pop("XAUTHORITY", None)
        executable = shutil.which("glxgears")
        if executable is None:
            raise RuntimeError("glxgears is required")
        x11 = X11(display)
        with args.gears_log.open("wb") as log:
            prefix = [shutil.which("stdbuf"), "-oL"] if shutil.which("stdbuf") else []
            gears = subprocess.Popen([*prefix, executable, "-info", "-geometry", "320x240+32+32"], stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, close_fds=True)
            window = wait_for(x11.find_gears, "GLX window did not map")
            _, _, width, height = x11.box(window)
            _, _, screen_w, screen_h = x11.box(x11.root)
            box = wait_for(lambda: control.box(window), "compositor GLX window not mapped")
            dx, dy = min(240, logical_w - box[2] - 64), min(120, logical_h - box[3] - 64)
            if dx != 240 or dy != 120 or (width,height) != (320,240):
                raise RuntimeError("output or client too small for the fixed comparison workload")
            control.position(window, 32, 32)
            wait_for(lambda: (control.box(window) or ())[:2] == (32, 32), "initial compositor geometry did not settle")
            print(f"workload-ready window={width}x{height} compositor_box={box[2]}x{box[3]} output={screen_w}x{screen_h} logical={logical_w}x{logical_h} path={dx}x{dy} pid={compositor_pid}", flush=True)
            control.begin_metrics()
            resource_start = time.monotonic()
            sample = process_sample(compositor_pid)
            print("workload-resources-before=" + json.dumps(sample, sort_keys=True), flush=True)
            move_phase(control, window, 8, hz, dx, dy, gears)
            state, original_receipt = control.recording()
            if state != "idle":
                raise RuntimeError("recorder is not idle before test")
            record_requested = time.monotonic()
            control.expect("record-start")
            started = True
            wait_for(lambda: control.recording()[0] == "recording", "recorder did not start")
            print(f"workload-recording-start ready_ms={(time.monotonic()-record_requested)*1000:.3f}", flush=True)
            move_phase(control, window, 32, hz, dx, dy, gears)
            record_stopped = time.monotonic()
            control.expect("record-stop")
            started = False
            print("workload-recording-stop", flush=True)
            move_phase(control, window, 8, hz, dx, dy, gears)
            wait_for(lambda: control.recording() == ("idle", original_receipt + 1), "recording receipt not published", 10)
            if shutil.which("stdbuf") and not re.search(r"frames in .* FPS", args.gears_log.read_text(errors="replace")):
                raise RuntimeError("glxgears did not report rendered frames")
            final = process_sample(compositor_pid)
            print("workload-resources-after=" + json.dumps(final, sort_keys=True), flush=True)
            cpu = final["cpu_s"] - sample["cpu_s"]
            elapsed = time.monotonic() - resource_start
            print(f"workload-compositor-cpu_s={cpu:.3f} elapsed_s={elapsed:.3f} mean_core_percent={100*cpu/elapsed:.3f}", flush=True)
            control.end_metrics()
            print(f"workload-PASS: fixed GLX movement and managed recording receipt observed_ms={(time.monotonic()-record_stopped)*1000:.3f}", flush=True)
    finally:
        if started:
            try:
                control.expect("record-stop")
            except (OSError, RuntimeError):
                pass
        if gears is not None and gears.poll() is None:
            gears.terminate()
            try:
                gears.wait(timeout=2)
            except subprocess.TimeoutExpired:
                gears.kill()
                gears.wait()
        if x11 is not None:
            x11.close(x11.display)
        control.close()


if __name__ == "__main__":
    main()
