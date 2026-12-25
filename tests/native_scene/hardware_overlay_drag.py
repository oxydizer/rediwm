#!/usr/bin/env python3
"""Fixed pointer/drag A/B on an isolated physical native session.

The inherited IPC selects one disposable X11 test window. Do not send
keyboard/button events to the user's desktop or use an X11 host display.
This measures request-to-KMS-presentation, not physical input-to-photon.
"""
from __future__ import annotations

import argparse
from contextlib import ExitStack
import ctypes as C
import os
from pathlib import Path
import time

from hardware_workload import Control, X11, move_phase, process_sample, wait_for

HZ = 59
SECONDS = 12
TITLE = b"clint-overlay-benchmark"
PHASES = ("static", "changing", "static-again")


class Fixture:
    def __init__(self, x11, continuous=False, title=TITLE, width=320, height=240):
        self.x11 = x11
        self.continuous = continuous
        self.window = None
        ptr, win, pixel = C.c_void_p, C.c_ulong, C.c_ulong
        def bind(name, args, result):
            fn = getattr(x11.lib, name)
            fn.argtypes, fn.restype = args, result
            return fn
        create = bind("XCreateSimpleWindow", [ptr, win, C.c_int, C.c_int, C.c_uint, C.c_uint, C.c_uint, pixel, pixel], win)
        name = bind("XStoreName", [ptr, win, C.c_char_p], C.c_int)
        show = bind("XMapWindow", [ptr, win], C.c_int)
        self.background = bind("XSetWindowBackground", [ptr, win, pixel], C.c_int)
        self.clear = bind("XClearWindow", [ptr, win], C.c_int)
        self.destroy = bind("XDestroyWindow", [ptr, win], C.c_int)
        self.window = create(x11.display, x11.root, 32, 32, width, height, 0, 0, 0x1753bb)
        if not self.window:
            raise RuntimeError("private X11 fixture creation failed")
        name(x11.display, self.window, title)
        show(x11.display, self.window)
        x11.flush(x11.display)

    def paint(self, revision):
        color = (revision * 0x010307 + 0x1753bb) & 0xffffff if self.continuous else 0xffb12a if revision % 2 else 0x1753bb
        self.background(self.x11.display, self.window, color)
        self.clear(self.x11.display, self.window)
        self.x11.flush(self.x11.display)

    def poll(self):
        return None

    def close(self):
        if self.window:
            self.destroy(self.x11.display, self.window)
            self.x11.flush(self.x11.display)
            self.window = None


class DragControl(Control):
    def __init__(self, fd, update_every=6):
        super().__init__(fd)
        self.update_every = update_every
        self.fixture = None
        self.background = None
        self.dynamic = False
        self.steps = 0
        self.updates = 0

    def geometry(self, command, optional=False):
        reply = self.ask(command).split()
        if len(reply) == 5 and reply[0] == "ok":
            return tuple(map(int, reply[1:]))
        if optional and reply == ["unavailable"]:
            return None
        raise RuntimeError(f"{command}: {reply}")

    def box(self, _):
        return self.geometry("drag-window", optional=True)

    def begin(self, label):
        self.dynamic = label in ("changing", "changing-background")
        self.steps = 0
        self.updates = 0
        if self.geometry("drag-begin 32 32") != (32, 32, 320, 240):
            raise RuntimeError("fixture could not start a fixed grab")

    def position(self, _, x, y):
        self.steps += 1
        if self.dynamic and self.steps % self.update_every == 0:
            self.updates += 1
            (self.background if self.background is not None else self.fixture).paint(self.updates)
        result = self.geometry(f"drag-move {x} {y} {time.monotonic_ns()}")
        if result != (x, y, 320, 240):
            raise RuntimeError("dragged fixture did not reach requested geometry")

    def end(self):
        self.expect("drag-end")


def overlay_fields(line):
    return {key: int(value) for key, value in (word.split("=", 1) for word in line.split()[2:])}


def check_rejections(summary, rows):
    if len(rows) != 1:
        raise RuntimeError("missing or repeated promotion-rejection summary")
    values = overlay_fields(rows[0])
    expected = {"geometry", "occluded", "no_content", "mode", "no_cursor", "planes",
                "cursor_bounds", "allocation", "window_render", "cursor_buffer",
                "background", "request", "test_commit", "commit"}
    if set(values) != expected or any(value < 0 for value in values.values()):
        raise RuntimeError("malformed promotion-rejection summary")
    if sum(values.values()) != overlay_fields(summary)["rejected"]:
        raise RuntimeError("promotion rejection accounting does not balance")


def promotion_coverage(summary, reuse, requested=HZ * SECONDS * len(PHASES), require_position=True):
    # A coverage gate, not attribution of every scanout to a move request.
    # A few successful flips cannot qualify a mostly legacy benchmark.
    values = overlay_fields(summary)
    completed = values["completed"]
    rejected = values["rejected"]
    if completed * 10 < requested * 9 or completed * 10 < (completed + rejected) * 9:
        raise RuntimeError(f"insufficient promoted frames: {completed} completed, {rejected} rejected across {requested} requests")
    if reuse and require_position and values["reused_completed"] * 4 < completed:
        raise RuntimeError("insufficient position-only reuse for the static phases")
    return f"drag-promotion-coverage completed={completed} rejected={rejected} requests={requested}"


def resize_coverage(rows):
    if len(rows) != 1:
        raise RuntimeError("missing or repeated resize summary")
    values = overlay_fields(rows[0])
    expected = {"attempts", "deferred", "rejected", "accepted", "completed", "size_changes",
                "current", "waiting", "max_gap_px", "readbacks", "readback_failed"}
    if set(values) != expected or any(value < 0 for value in values.values()):
        raise RuntimeError("malformed resize summary")
    if (values["attempts"] != values["deferred"] + values["rejected"] + values["accepted"] or
            values["accepted"] != values["completed"] or
            values["current"] + values["waiting"] != values["completed"]):
        raise RuntimeError("incomplete resize accounting")
    if values["size_changes"] < 10 or values["size_changes"] > values["completed"] or not values["current"]:
        raise RuntimeError("insufficient distinct committed-size presentations")
    if values["readback_failed"] or values["readbacks"] != (values["size_changes"] + 15) // 16:
        raise RuntimeError("resize plane size readback did not qualify")
    if not values["waiting"] and values["max_gap_px"]:
        raise RuntimeError("inconsistent committed/requested geometry")
    return ("resize-PASS: committed size changes and 1:1 plane readbacks "
            f"completed={values['completed']} size_changes={values['size_changes']} "
            f"pending_client={values['waiting']} max_gap_px={values['max_gap_px']}")


def drag_latency_summary(log, expected=HZ * SECONDS * len(PHASES)):
    rows = [line for line in log.splitlines() if line.startswith("clint-move-latency ")]
    if len(rows) != 2:
        raise RuntimeError("missing or repeated drag latency accounting")
    fields = [dict((key, int(value)) for key, value in (word.split("=", 1) for word in row.split()[1:])) for row in rows]
    if len({(row["head"], row["connector"]) for row in fields}) != 1 or {row["recording"] for row in fields} != {0, 1}:
        raise RuntimeError("unexpected output or recording bucket")
    measured = next(row for row in fields if row["recording"] == 0)
    unused = next(row for row in fields if row["recording"] == 1)
    if unused["requests"] or unused["presented"] or measured["requests"] != expected:
        raise RuntimeError("not every scripted drag request accounted for")
    accounted = sum(measured[key] for key in ("noop", "coalesced", "invalid", "abandoned", "presented"))
    if accounted != expected or measured["invalid"] or measured["abandoned"] or not measured["presented"]:
        raise RuntimeError("incomplete or invalid drag presentation samples")
    if not 0 < measured["ipc_p50_upper_us"] <= measured["ipc_p95_upper_us"] <= measured["ipc_p99_upper_us"]:
        raise RuntimeError("invalid drag latency distribution")
    if measured["ipc_mean_us"] < measured["mean_us"]:
        raise RuntimeError("impossible drag timing order")
    return next(row for row in rows if "recording=0 " in row)


def adaptive_guard_summary(lines, expected_us):
    rows = [row for row in lines if row.startswith("clint-adaptive-guard ")]
    if rows != [f"clint-adaptive-guard guard_us={expected_us}"]:
        raise RuntimeError("missing or incorrect adaptive readiness guard")
    return rows[0]


def adaptive_uncertainty_summary(lines):
    rows = [row for row in lines if row.startswith("clint-adaptive-uncertainty ")]
    if len(rows) != 1:
        raise RuntimeError("missing uncertainty policy summary")
    v = dict((k, int(n)) for k, n in (word.split("=", 1) for word in rows[0].split()[1:]))
    if set(v) != {"observations", "escalated", "max_streak", "max_window"} or not all(n >= 0 for n in v.values()):
        raise RuntimeError("malformed uncertainty policy summary")
    if v["escalated"] > v["observations"] or v["max_streak"] > 3 or v["max_window"] > 12 or (v["escalated"] and v["max_streak"] != 3 and v["max_window"] != 12):
        raise RuntimeError("invalid uncertainty escalation")
    return rows[0]


def atomic_schedule_summary(log):
    rows = [line for line in log.splitlines() if line.startswith("clint-kms-atomic ")]
    targets = [line for line in log.splitlines() if line.startswith("clint-kms-target ")]
    if len(rows) != 1 or len(targets) != 1:
        raise RuntimeError("missing or repeated atomic/target evidence")
    fields = lambda line: dict((k, int(v)) for k, v in (word.split("=", 1) for word in line.split()[1:]))
    v, t = fields(rows[0]), fields(targets[0])
    expected = {"head", "connector", "position", "rendered", "demote",
                "position_evidence", "rendered_evidence", "demote_evidence"}
    if set(v) != expected or any(n < 0 for n in v.values()) or (v["head"], v["connector"]) != (t["head"], t["connector"]):
        raise RuntimeError("invalid single-head atomic evidence")
    for kind in ("position", "rendered", "demote"):
        if v[kind + "_evidence"] > v[kind]:
            raise RuntimeError("atomic evidence exceeds completions")
    if (v["position"] < 100 or v["rendered"] < 20 or v["demote"] < 3 or
            v["position_evidence"] < 100 or v["rendered_evidence"] < 10):
        raise RuntimeError("insufficient matched position-only or rendered writer evidence")
    if t["matched"] + t["later"] + t["earlier"] + t["abandoned"] != t["eligible"] or t["earlier"]:
        raise RuntimeError("incomplete or earlier-than-target presentation accounting")
    return ("drag-atomic-PASS " + " ".join(f"{k}={v[k]}" for k in sorted(expected - {"head", "connector"})) +
            f" matched={t['matched']} later={t['later']} unclassified={t['unclassified']}")


def move_background_coverage(summary, rows, gpu_rows, cached, requested=HZ * SECONDS, retain_window=False):
    from hardware_resize import gpu_pass_values
    if len(rows) != 1:
        raise RuntimeError("missing move background completion evidence")
    v = overlay_fields(rows[0])
    expected = {"repainted", "reused", "completed", "readbacks", "readback_failed"}
    if retain_window:
        expected.add("background_changed")
    if set(v) != expected or any(n < 0 for n in v.values()):
        raise RuntimeError("malformed move background evidence")
    if (v["repainted"] + v["reused"] != overlay_fields(summary)["repainted"] or
            v["reused"] != v["completed"] or v["readback_failed"] or
            v["readbacks"] != (v["completed"] + 15) // 16):
        raise RuntimeError("move background retention/readback accounting failed")
    gpu = gpu_pass_values(gpu_rows)
    window, background = gpu["window"]["samples"], gpu["background"]["samples"]
    retained, changing = (window, background) if retain_window else (background, window)
    if changing < requested // 2 or gpu["primary"]["samples"] or gpu["proof"]["samples"]:
        raise RuntimeError("insufficient live changing-layer GPU evidence")
    if retain_window and (v["background_changed"] < changing * 4 // 5 or
                          v["background_changed"] > v["repainted"] + v["reused"] or
                          v["reused"] > v["background_changed"]):
        raise RuntimeError("insufficient exact changed-background and unchanged-window evidence")
    if cached:
        if v["reused"] * 5 < (v["repainted"] + v["reused"]) * 4 or not retained or retained * 5 > changing:
            raise RuntimeError("cached drag did not avoid enough retained-layer rendering")
    elif v["reused"] or retained * 10 < changing * 9 or changing * 10 < retained * 9:
        raise RuntimeError("baseline did not render both layers")
    total_ms = sum(gpu[k]["total_ns"] for k in gpu) / 1e6
    label = "window" if retain_window else "background"
    changed = f" background_changed={v['background_changed']}" if retain_window else ""
    return (f"drag-{label}-PASS repainted={v['repainted']} reused={v['reused']} readbacks={v['readbacks']} "
            f"window_samples={window} background_samples={background} gpu_ms={total_ms:.3f} "
            f"window_ms={gpu['window']['total_ns']/1e6:.3f} background_ms={gpu['background']['total_ns']/1e6:.3f}{changed}")


def background_damage_coverage(rows, summary, move_rows, gpu_rows, proof):
    from hardware_resize import gpu_pass_values
    if len(rows) != 1 or len(move_rows) != 1:
        raise RuntimeError("missing background damage evidence")
    v = overlay_fields(rows[0])
    window = overlay_fields(move_rows[0])
    expected = {"full", "partial", "pixels", "extent_pixels", "slot0", "slot1", "proof0", "proof1", "failed"}
    if set(v) != expected or any(n < 0 for n in v.values()):
        raise RuntimeError("malformed background damage counters")
    total = v["full"] + v["partial"]
    live = overlay_fields(summary)
    if (v["failed"] or v["slot0"] + v["slot1"] != v["partial"] or
            min(v["slot0"], v["slot1"]) < 50 or v["partial"] * 10 < total * 9 or
            not 0 < v["pixels"] < v["extent_pixels"] or
            total != live["repainted"] or live["frames"] != live["completed"] or live["entered"] != live["restored"] or
            window["reused"] != window["completed"] or window["readbacks"] != (window["completed"] + 15) // 16 or
            window["readback_failed"] or window["reused"] * 5 < total * 4):
        raise RuntimeError("insufficient complete damage repair or retained window evidence")
    if proof:
        if min(v["proof0"], v["proof1"]) < 4 or gpu_rows:
            raise RuntimeError("RGB proof coverage missing or mixed with timed GPU samples")
    elif v["proof0"] or v["proof1"] or gpu_pass_values(gpu_rows)["background"]["samples"] != total:
        raise RuntimeError("GPU timing coverage does not match repaired background")
    return "drag-background-damage-PASS " + " ".join(f"{k}={v[k]}" for k in sorted(expected)) + f" area_change_percent={(v['pixels']/v['extent_pixels']-1)*100:+.1f}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fd", type=int, required=True)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--background-fixture", type=Path)
    parser.add_argument("--changing-background", action="store_true")
    parser.add_argument("--amd-validation", action="store_true")
    args = parser.parse_args()
    if args.amd_validation and args.background_fixture:
        parser.error("AMD validation is a fixed static drag only")
    if args.changing_background and not args.background_fixture:
        parser.error("--changing-background needs the complex scene fixture")
    control = DragControl(args.fd, 1 if args.background_fixture else 6)
    fixture = background = x11 = None
    scene_stack = ExitStack()
    try:
        display, authority, width, height, pid = control.info(args.runtime)
        if authority is None or width < 624 or height < 384:
            raise RuntimeError("private X11 output too small for fixed overlay path")
        if args.background_fixture:
            from hardware_resize import background_scene, ResizeControl
            socket_name, scene_width, scene_height, scene_pid = ResizeControl.info(control, args.runtime)
            if (scene_width, scene_height, scene_pid) != (width, height, pid):
                raise RuntimeError("background and X11 fixture output mismatch")
            env = dict(os.environ, WAYLAND_DISPLAY=socket_name, XDG_RUNTIME_DIR=str(args.runtime))
            env.pop("WAYLAND_SOCKET", None)
            scene_stack.enter_context(background_scene(args.background_fixture, args.runtime, env, width, height, "complex"))
        os.environ.update(DISPLAY=display, XAUTHORITY=authority)
        x11 = X11(display)
        if args.changing_background:
            # Map a distinctly named, larger X11 window below the dragged
            # fixture. It remains a live scene leaf even when covered.
            background = Fixture(x11, continuous=True, title=b"clint-changing-background", width=480, height=360)
            control.background = background
        fixture = Fixture(x11, continuous=bool(args.background_fixture) and not args.changing_background)
        control.fixture = fixture
        wait_for(lambda: control.box(fixture.window), "private fixture did not map")
        print(f"drag-ready fixture=320x240 output={width}x{height} hz={HZ} path=240x120 pid={pid}", flush=True)
        time.sleep(1)
        from hardware_amd_validation import worker_arm
        worker_arm(args.runtime, pid, args.amd_validation)
        total_cpu = total_elapsed = 0.0
        for label in (("static",) if args.amd_validation else ("changing-background",) if args.changing_background else ("changing",) if args.background_fixture else PHASES):
            control.begin(label)
            time.sleep(0.20)
            before = process_sample(pid)
            start = time.monotonic()
            move_phase(control, fixture.window, SECONDS, HZ, 240, 120, fixture)
            elapsed = time.monotonic() - start
            after = process_sample(pid)
            cpu = after["cpu_s"] - before["cpu_s"]
            total_cpu += cpu
            total_elapsed += elapsed
            print(f"drag-phase={label} requests={control.steps} content_updates={control.updates} cpu_s={cpu:.3f} elapsed_s={elapsed:.3f} mean_core_percent={100*cpu/elapsed:.3f}", flush=True)
            control.end()
            time.sleep(1)
        print(f"drag-compositor-cpu_s={total_cpu:.3f} elapsed_s={total_elapsed:.3f} mean_core_percent={100*total_cpu/total_elapsed:.3f}", flush=True)
        print("drag-PASS: fixed pointer/scene move phases and clean releases", flush=True)
    finally:
        try:
            control.end()
        except (OSError, RuntimeError):
            pass
        if fixture is not None:
            fixture.close()
        if background is not None:
            background.close()
        if x11 is not None:
            x11.close(x11.display)
        scene_stack.close()
        control.close()


if __name__ == "__main__":
    main()
