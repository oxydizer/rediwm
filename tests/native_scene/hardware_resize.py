#!/usr/bin/env python3
"""Matched committed-size native Wayland resize on a private physical session.

Run the ordinary logical grab, never an arbitrary window or host input.
Report fixture configure/commit timing and compositor CPU separately.
"""
from __future__ import annotations
import argparse
from collections import defaultdict, deque
from contextlib import contextmanager
import os
from pathlib import Path
import re
import stat
import subprocess
import time
from hardware_workload import Control, process_sample, wait_for
from hardware_overlay_drag import resize_coverage, overlay_fields

HZ = 59
STEPS = 720
INITIAL = (128, 128, 320, 240)


def trajectory(step):
    offset = step % 240
    distance = min(offset, 240 - offset)
    return 320 + distance * 2, 240 + distance


class ResizeControl(Control):
    def info(self, runtime):
        reply = self.ask("resize-info").splitlines()
        if len(reply) != 4 or reply[0] != "ok" or not re.fullmatch(r"native-session-\d+", reply[1]):
            raise RuntimeError("private native Wayland endpoint unavailable")
        endpoint = runtime / reply[1]
        if endpoint.is_symlink() or not stat.S_ISSOCK(endpoint.stat().st_mode):
            raise RuntimeError("refusing non-private Wayland endpoint")
        width, height = map(int, reply[2].split())
        if width < 800 or height < 600:
            raise RuntimeError("output too small for fixed resize")
        return reply[1], width, height, int(reply[3])

    def geometry(self, command, optional=False):
        reply = self.ask(command).split()
        if len(reply) == 5 and reply[0] == "ok":
            return tuple(map(int, reply[1:]))
        if optional and reply == ["unavailable"]:
            return None
        raise RuntimeError(f"{command}: {reply}")

    def step(self, width, height):
        actual = self.geometry(f"resize-step {width} {height}")
        if actual[:2] != INITIAL[:2] or not 320 <= actual[2] <= 560 or not 240 <= actual[3] <= 360:
            raise RuntimeError(f"resize anchor or committed geometry changed unexpectedly: {actual}")
        return actual


def percentile(values, fraction):
    if not values:
        raise RuntimeError("no timing samples")
    return sorted(values)[max(0, (len(values) * fraction + 99) // 100 - 1)]


def client_metrics(requests, log):
    """Match changed client configure events to requested dimensions.

    Match only a prior unconsumed request within 200 ms. Keep unmatched
    requests explicit; never turn a dropped configure into a newer sample.
    """
    pending = defaultdict(deque)
    for sent, width, height in requests:
        pending[width, height].append(sent)
    receipt, submit, local = [], [], []
    changed, outside = 0, 0
    for line in log.splitlines():
        if not line.startswith("resize-client "):
            continue
        row = dict((k, int(v)) for k, v in (word.split("=", 1) for word in line.split()[1:]))
        if not row["resizing"] or not row["changed"] or row["receive_ns"] < requests[0][0]:
            continue
        changed += 1
        if row["submit_ns"] < row["receive_ns"]:
            raise RuntimeError("invalid client clock")
        candidates = pending[row["width"], row["height"]]
        cutoff = row["receive_ns"] - 200_000_000
        while candidates and candidates[0] < cutoff:
            candidates.popleft()
        if not candidates or candidates[0] > row["receive_ns"]:
            outside += 1
            continue
        # Repeated sizes around a turnaround can be ambiguous if a client
        # skipped an earlier configure. Do not guess which request was used.
        eligible = []
        while candidates and candidates[0] <= row["receive_ns"]:
            eligible.append(candidates.popleft())
        if len(eligible) != 1:
            outside += 1
            continue
        sent = eligible[0]
        receipt.append((row["receive_ns"] - sent) / 1e6)
        submit.append((row["submit_ns"] - sent) / 1e6)
        local.append((row["submit_ns"] - row["receive_ns"]) / 1e6)
    if len(receipt) < len(requests) * 8 // 10:
        raise RuntimeError(f"insufficient matched client configures: {len(receipt)}/{len(requests)}")
    return (
        f"resize-client-metrics requests={len(requests)} changed={changed} matched={len(receipt)} "
        f"unmatched={len(requests)-len(receipt)} unmatched_client={outside} "
        f"request_to_configure_p50_ms={percentile(receipt,50):.3f} "
        f"request_to_configure_p95_ms={percentile(receipt,95):.3f} "
        f"request_to_submit_p95_ms={percentile(submit,95):.3f} "
        f"configure_to_submit_p95_ms={percentile(local,95):.3f}"
    )


def benchmark_coverage(rows):
    result = resize_coverage(rows)
    stats = overlay_fields(rows[0])
    if stats["size_changes"] < STEPS * 7 // 10:
        raise RuntimeError(f"sparse resize promotion: {stats['size_changes']} size changes for {STEPS} requests")
    return result


def cost_coverage(resize_rows, cost_rows, cached, *, summary=None, fast=False):
    if len(cost_rows) != 1:
        raise RuntimeError("missing or repeated resize cost summary")
    values = overlay_fields(cost_rows[0])
    expected = {"allocations", "alloc_total_us", "window_render_total_us", "background_repainted",
                "background_reused", "background_completed", "background_total_us", "background_readbacks",
                "background_readback_failed", "test_calls", "test_total_us", "commit_total_us"}
    if set(values) != expected or any(value < 0 for value in values.values()):
        raise RuntimeError("invalid resize cost summary")
    completed = overlay_fields(resize_rows[0])["completed"]
    if (values["background_repainted"] + values["background_reused"] != completed or
            values["background_reused"] != values["background_completed"] or
            values["background_readback_failed"] or not values["background_repainted"]):
        raise RuntimeError("primary background accounting incomplete")
    if cached:
        if values["background_completed"] * 4 < completed * 3 or not values["background_readbacks"]:
            raise RuntimeError("insufficient independently held primary coverage")
    elif values["background_reused"] or values["background_readbacks"]:
        raise RuntimeError("baseline unexpectedly reused the background")
    if fast:
        if not cached or summary is None:
            raise RuntimeError("missing commit-only promotion proof")
        entered = overlay_fields(summary)["entered"]
        if entered <= 0 or values["test_calls"] != entered:
            raise RuntimeError("commit-only resize must validate each entry exactly once")
    elif summary is not None:
        size_changes = overlay_fields(resize_rows[0])["size_changes"]
        if values["test_calls"] < size_changes:
            raise RuntimeError("baseline did not validate size changes")
    return (f"resize-cost-PASS background_reused={values['background_completed']}/{completed} "
            f"test_calls={values['test_calls']} test_total_us={values['test_total_us']}")


def capacity_coverage(resize_rows, cost_rows, capacity_rows, enabled, padded=False):
    if len(capacity_rows) != 1:
        raise RuntimeError("missing or repeated resize capacity summary")
    values = overlay_fields(capacity_rows[0])
    expected = {"cropped", "readbacks", "refusals", "disabled", "peak_pixels", "proofs", "shrink_proofs", "proof_us"}
    if set(values) != expected or any(value < 0 for value in values.values()):
        raise RuntimeError("invalid resize capacity summary")
    resize = overlay_fields(resize_rows[0])
    completed = resize["completed"]
    allocations = overlay_fields(cost_rows[0])["allocations"]
    if values["readbacks"] > resize["readbacks"] or values["cropped"] > completed or values["readbacks"] > values["cropped"]:
        raise RuntimeError("invalid cropped-plane completion accounting")
    if values["refusals"] or values["disabled"]:
        raise RuntimeError("capacity mode refused; no performance qualification")
    if padded:
        if (not enabled or not 0 < allocations <= completed // 10 or not 0 < values["peak_pixels"] <= 2 * 640 * 384 or
                any(values[name] for name in ("cropped", "readbacks", "proofs", "shrink_proofs", "proof_us"))):
            raise RuntimeError("padded scanout unexpectedly cropped or exceeded capacity budget")
    elif enabled:
        # Fixture maximum 560x360; two 640x384 bucketed ARGB images.
        if (not 0 < allocations <= completed // 10 or
                values["cropped"] * 4 < completed * 3 or not values["readbacks"] or
                not 0 < values["peak_pixels"] <= 2 * 640 * 384 or
                values["proofs"] != 2 or values["shrink_proofs"] != 1):
            raise RuntimeError("insufficient bounded allocation reuse or cropped readback coverage")
    elif values["cropped"] or values["readbacks"] or values["proofs"] or values["shrink_proofs"] or values["proof_us"]:
        raise RuntimeError("baseline unexpectedly used cropped capacity")
    return (f"resize-capacity-PASS allocations={allocations} cropped={values['cropped']}/{completed} "
            f"readbacks={values['readbacks']} peak_pixels={values['peak_pixels']} proofs={values['proofs']} proof_us={values['proof_us']}")


def padded_coverage(resize_rows, padded_rows, padded, baseline_proof_us=0):
    if len(padded_rows) != 1:
        raise RuntimeError("missing plane-dimension and padded proof accounting")
    values = overlay_fields(padded_rows[0])
    expected = {"completed", "readbacks", "refusals", "disabled", "blend", "allocations", "alloc_proofs",
                "shrink_proofs", "slots", "shrink_slots", "plane_proofs", "readback_slots", "proof_us", "plane_changed", "plane_same"}
    if set(values) != expected or any(v < 0 for v in values.values()):
        raise RuntimeError("invalid padded-plane summary")
    resize = overlay_fields(resize_rows[0])
    if values["plane_changed"] + values["plane_same"] != resize["size_changes"]:
        raise RuntimeError("actual plane changes do not account for committed window size changes")
    if padded:
        if (values["completed"] != resize["completed"] or values["readbacks"] != resize["readbacks"] or
                values["refusals"] or values["disabled"] or values["blend"] != 1 or
                not 0 < values["allocations"] <= values["alloc_proofs"] <= values["allocations"] + 2 or
                values["shrink_proofs"] < 2 or values["slots"] != 3 or values["shrink_slots"] != 3 or
                values["plane_proofs"] != values["alloc_proofs"] or values["readback_slots"] != 3 or
                not values["proof_us"] or not values["plane_changed"] or
                values["plane_same"] * 10 < resize["size_changes"] * 9):
            raise RuntimeError("padded-plane fallback, incomplete per-slot transparency proof, or unstable plane dimensions")
    elif values["plane_same"] or any(values[name] for name in expected - {"plane_changed", "plane_same"}):
        raise RuntimeError("cropped baseline unexpectedly padded or held plane dimensions")
    return (f"resize-padded-PASS mode={'padded' if padded else 'capacity'} completed={values['completed']} "
            f"readbacks={values['readbacks']} plane_changed={values['plane_changed']} plane_same={values['plane_same']} "
            f"alloc_proofs={values['alloc_proofs']} shrink_proofs={values['shrink_proofs']} plane_proofs={values['plane_proofs']} "
            f"proof_us={values['proof_us'] if padded else baseline_proof_us}")


def repair_coverage(rows):
    if len(rows) != 1:
        raise RuntimeError("missing or repeated single-head repair summary")
    values = dict(word.split("=", 1) for word in rows[0].split()[1:])
    if set(values) != {"head", "full", "partial", "clean", "pixels", "extent_pixels"}:
        raise RuntimeError("invalid repair summary")
    v = {key: int(value) for key, value in values.items()}
    if (any(n < 0 for n in v.values()) or v["partial"] < STEPS * 9 // 10 or
            not 0 < v["pixels"] < v["extent_pixels"] or v["full"] < 2):
        raise RuntimeError("partial primary repair was not sufficiently exercised")
    return (f"resize-repair-PASS full={v['full']} partial={v['partial']} clean={v['clean']} "
            f"pixels={v['pixels']} extent_pixels={v['extent_pixels']} "
            f"area_change_percent={(v['pixels']/v['extent_pixels']-1)*100:+.1f}")


def repair_proof_coverage(rows):
    if len(rows) != 1:
        raise RuntimeError("missing, repeated or failed primary pixel proof")
    values = dict(word.split("=", 1) for word in rows[0].split()[1:])
    if set(values) != {"head", "slot0", "slot1", "failed"}:
        raise RuntimeError("invalid primary pixel proof")
    v = {key: int(value) for key, value in values.items()}
    if v["failed"] != 0 or min(v["slot0"], v["slot1"]) < 8:
        raise RuntimeError("insufficient matching full redraws on both slots or pixel mismatch")
    return f"resize-repair-proof-PASS slot0={v['slot0']} slot1={v['slot1']} failed=0 RGB=pixel-exact"


def gpu_pass_values(rows):
    """Require complete, disjoint-free GPU pass accounting.

    This is elapsed GL command time, not KMS scanout time, GPU utilization or
    end-to-end input latency. Do not infer a result from only ready samples.
    """
    headers = [row for row in rows if row.startswith("clint-resize-gpu ")]
    if headers != ["clint-resize-gpu supported=1 stopped=1 invalid=0 disjoint=0"]:
        raise RuntimeError("GPU timer unavailable, invalid or incomplete")
    values = {}
    for row in rows:
        if not row.startswith("clint-resize-gpu-pass "):
            continue
        fields = dict(word.split("=", 1) for word in row.split()[1:])
        kind = fields.pop("kind")
        expected = {"attempts", "samples", "dropped", "total_ns", "mean_us", "p95_upper_us", "max_us"}
        if kind in values or set(fields) != expected:
            raise RuntimeError("invalid GPU pass summary")
        v = {key: int(value) for key, value in fields.items()}
        if (any(n < 0 for n in v.values()) or v["attempts"] != v["samples"] or v["dropped"] or
                bool(v["samples"]) != bool(v["total_ns"]) or
                (not v["samples"] and any(v.values())) or
                (v["samples"] and v["mean_us"] != v["total_ns"] // v["samples"] // 1000)):
            raise RuntimeError("incomplete GPU pass sampling")
        values[kind] = v
    if set(values) != {"primary", "window", "background", "proof"}:
        raise RuntimeError("missing GPU pass classes")
    return values


def gpu_coverage(rows, overlay):
    values = gpu_pass_values(rows)
    if overlay:
        if (values["window"]["samples"] + values["proof"]["samples"] // 2 < STEPS * 9 // 10 or
                not values["background"]["samples"] or values["proof"]["samples"] != 4):
            raise RuntimeError("insufficient GPU overlay resize coverage")
    elif (values["primary"]["samples"] < STEPS * 9 // 10 or
          any(values[k]["samples"] for k in ("window", "background", "proof"))):
        raise RuntimeError("insufficient or unexpected GPU legacy resize coverage")
    return values


def background_panels(width, height):
    if not 800 <= width <= 4096 or not 600 <= height <= 4096:
        raise RuntimeError("complex scene requires a bounded 800x600 to 4096x4096 output")
    w, h = min(width * 45 // 100, 960), min(height // 2, 640)
    return {i: (24 + (i % 4) * (width - w - 48) // 3,
                24 + (i // 4) * (height - h - 88) // 2, w, h)
            for i in range(12)}


def background_evidence(log, width, height):
    expected = background_panels(width, height)
    actual = {}
    ready = False
    for line in log.splitlines():
        match = re.fullmatch(r"resize-background-presented index=(\d+) x=(\d+) y=(\d+) width=(\d+) height=(\d+)", line)
        if match and not ready:
            index, x, y, w, h = map(int, match.groups())
            if index in actual or expected.get(index) != (x, y, w, h):
                raise RuntimeError("invalid or duplicate static panel receipt")
            actual[index] = (x, y, w, h)
        elif line == "resize-background-ready panels=12" and not ready and actual == expected:
            ready = True
        else:
            raise RuntimeError(f"unexpected static scene evidence: {line}")
    if not ready:
        raise RuntimeError("missing presented static panels")
    pixels = sum(w*h for x,y,w,h in actual.values())
    return f"resize-background-PASS panels={len(actual)} blended_pixels={pixels} output={width}x{height}"


def stop_client(client):
    if client.poll() is None:
        client.terminate()
        try:
            client.wait(timeout=3)
        except subprocess.TimeoutExpired:
            client.kill()
            client.wait()


@contextmanager
def background_scene(fixture, runtime, env, width, height, scene):
    if scene == "simple":
        print("resize-scene simple", flush=True)
        yield
        return
    background_panels(width, height)
    log = runtime.parent / "resize-background.log"
    with log.open("wb") as output, subprocess.Popen(
            [str(fixture), "--background", str(width), str(height)],
            env=env, stdout=output, stderr=subprocess.STDOUT) as client:
        try:
            def presented():
                if client.poll() is not None:
                    raise RuntimeError(f"static background exited: {client.returncode}")
                evidence = log.read_text(errors="strict")
                if "resize-background-ready panels=12\n" in evidence:
                    return background_evidence(evidence, width, height)
                return None

            evidence = wait_for(presented, "static background did not present every panel")
            initial = log.read_bytes()
            print("resize-scene complex", flush=True)
            print(evidence, flush=True)
            yield
            if client.poll() is not None or log.read_bytes() != initial:
                raise RuntimeError("static scene changed during resize")
            print("resize-background-stable: all 12 presented panels retained", flush=True)
        finally:
            stop_client(client)


def run(control, fixture, runtime, scene="simple", amd_validation=False):
    display, width, height, pid = control.info(runtime)
    env = dict(os.environ, WAYLAND_DISPLAY=display, XDG_RUNTIME_DIR=str(runtime))
    env.pop("WAYLAND_SOCKET", None)
    with background_scene(fixture, runtime, env, width, height, scene):
        run_resize(control, fixture, runtime, env, width, height, pid, amd_validation)
    print("resize-workload-PASS: fixed trajectory, real client commits and clean release", flush=True)


def run_resize(control, fixture, runtime, env, width, height, pid, amd_validation=False):
    log = runtime.parent / "resize-client.log"
    requests = []
    gaps = []
    worst_late = 0.0
    with log.open("wb") as output, subprocess.Popen([str(fixture)], env=env, stdout=output, stderr=subprocess.STDOUT) as client:
        try:
            wait_for(lambda: control.geometry("resize-window", optional=True), "native resize fixture did not map")
            from hardware_amd_validation import worker_arm
            worker_arm(runtime, pid, amd_validation)
            if control.geometry("resize-begin") != INITIAL:
                raise RuntimeError("could not start fixed native resize grab")
            time.sleep(0.3)
            before = process_sample(pid)
            start = time.monotonic_ns()
            for index in range(1, STEPS + 1):
                deadline = start + (index - 1) * 1_000_000_000 // HZ
                now = time.monotonic_ns()
                if deadline > now:
                    time.sleep((deadline - now) / 1e9)
                sent = time.monotonic_ns()
                worst_late = max(worst_late, (sent - deadline) / 1e6)
                w, h = trajectory(index)
                actual = control.step(w, h)
                requests.append((sent, w, h))
                gaps.append(max(abs(w - actual[2]), abs(h - actual[3])))
            end = start + STEPS * 1_000_000_000 // HZ
            if end > time.monotonic_ns():
                time.sleep((end - time.monotonic_ns()) / 1e9)
            elapsed = (time.monotonic_ns() - start) / 1e9
            after = process_sample(pid)
            wait_for(lambda: control.geometry("resize-window") == INITIAL, "client did not catch up at final size")
            time.sleep(0.25)
            control.expect("resize-end")
            time.sleep(0.5)
            if client.poll() is not None:
                raise RuntimeError(f"resize fixture exited: {client.returncode}")
            cpu = after["cpu_s"] - before["cpu_s"]
            print(f"resize-workload output={width}x{height} requests={len(requests)} hz={HZ} elapsed_s={elapsed:.3f} worst_late_ms={worst_late:.3f}", flush=True)
            print(f"resize-compositor-cpu_s={cpu:.3f} elapsed_s={elapsed:.3f} mean_core_percent={100*cpu/elapsed:.3f}", flush=True)
            print(f"resize-ipc-geometry gap_p50_px={percentile(gaps,50)} gap_p95_px={percentile(gaps,95)} gap_max_px={max(gaps)}", flush=True)
            (runtime.parent / "resize-requests.tsv").write_text("request_ns\twidth\theight\n" + "".join(f"{t}\t{w}\t{h}\n" for t,w,h in requests))
            if worst_late > 100 or elapsed > STEPS / HZ + 0.25:
                raise RuntimeError("request schedule was not comparable")
            print(client_metrics(requests, log.read_text(errors="strict")), flush=True)
        finally:
            try:
                control.expect("resize-end")
            except (RuntimeError, OSError):
                pass
            stop_client(client)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fd", type=int, required=True)
    parser.add_argument("--runtime", type=Path, required=True)
    parser.add_argument("--fixture", type=Path, required=True)
    parser.add_argument("--scene", choices=("simple", "complex"), default="simple")
    parser.add_argument("--amd-validation", action="store_true")
    parser.add_argument("--shm-probe", choices=("small", "full"))
    args = parser.parse_args()
    control = ResizeControl(args.fd)
    try:
        if args.shm_probe:
            display, _, _, pid = control.info(args.runtime)
            env = dict(os.environ, WAYLAND_DISPLAY=display, XDG_RUNTIME_DIR=str(args.runtime))
            env.pop("WAYLAND_SOCKET", None)
            before = process_sample(pid)
            start = time.monotonic_ns()
            result = subprocess.run([str(args.fixture), "--shm-probe", args.shm_probe], env=env, check=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=22)
            elapsed = (time.monotonic_ns() - start) / 1e9
            cpu = process_sample(pid)["cpu_s"] - before["cpu_s"]
            print(result.stdout, end="", flush=True)
            expected = "shm-fixture-PASS updates=240 width=320 height=240 patch_pixels=" + ("256" if args.shm_probe == "small" else "76800")
            if result.stdout.splitlines().count(expected) != 1:
                raise RuntimeError("incomplete SHM fixture receipts")
            print(f"shm-workload-PASS mode={args.shm_probe} updates=240 elapsed_s={elapsed:.3f} cpu_s={cpu:.3f}", flush=True)
        else:
            run(control, args.fixture, args.runtime, args.scene, args.amd_validation)
    finally:
        control.close()


if __name__ == "__main__":
    main()
