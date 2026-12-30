#!/usr/bin/env python3
"""Compare immediate, fixed-5ms, and adaptive matched physical overlay drags."""
import argparse
from pathlib import Path
import subprocess
import sys


def fields(row):
    return dict(word.split("=", 1) for word in row.split()[1:] if "=" in word)


def compare(reports, qualified=True):
    rows = {}
    workloads = []
    for mode, lines in reports.items():
        ready = [fields(line) for line in lines if line.startswith("drag-ready ")]
        phases = [fields(line.replace("drag-phase=", "drag-phase label=", 1)) for line in lines if line.startswith("drag-phase=")]
        if len(ready) != 1 or len(phases) != 3:
            raise RuntimeError(f"{mode}: missing output or workload phases")
        workloads.append((ready[0]["output"], ready[0]["fixture"], ready[0]["hz"], ready[0]["path"],
                          tuple((phase["label"], phase["requests"], phase["content_updates"]) for phase in phases)))
        values = [fields(line) for line in lines if line.startswith("clint-move-latency ") and "recording=0 " in line]
        cpu = [fields(line) for line in lines if line.startswith("drag-compositor-cpu_s=")]
        atomic = [fields(line) for line in lines if line.startswith("drag-atomic-PASS ")]
        if not values or len(cpu) != 1 or len(atomic) != (0 if mode == "legacy" else 1):
            raise RuntimeError(f"{mode}: incomplete latency/CPU/atomic evidence")
        # hardware_smoke prints the latency summary after its gate, once.
        if any(value != values[0] for value in values):
            raise RuntimeError(f"{mode}: inconsistent latency summaries")
        v = values[0]
        rows[mode] = v
        cpu_value = next(line.split()[0].split("=")[1] for line in lines if line.startswith("drag-compositor-cpu_s="))
        print(f"drag-schedule-result mode={mode} requests={v['requests']} presented={v['presented']} "
              f"coalesced={v['coalesced']} cpu_s={cpu_value} mean_us={v['ipc_mean_us']} "
              f"p95_us={v['ipc_p95_upper_us']} p99_us={v['ipc_p99_upper_us']} max_us={v['ipc_max_us']} "
              f"late_targets={atomic[0]['later'] if atomic else 'unmeasured'} unclassified_targets={atomic[0]['unclassified'] if atomic else 'unmeasured'}", flush=True)
    if len(set(workloads)) != 1 or len({v["requests"] for v in rows.values()}) != 1:
        raise RuntimeError("different request counts across modes")
    if qualified:
        print("drag-schedule-comparison-PASS: matched workloads and accounted presentations", flush=True)


def causal_coverage(lines, writer_floor=False):
    def one(prefix):
        found = [fields(row) for row in lines if row.startswith(prefix)]
        if len(found) != 1:
            raise RuntimeError(f"missing unique {prefix} evidence")
        return found[0]
    target = one("clint-kms-target ")
    kms = one("clint-kms ")
    atomic = one("clint-kms-atomic ")
    fence = one("clint-kms-fence ")
    summary = one("clint-causal-coverage ")
    rows = [fields(row) for row in lines if row.startswith("clint-causal-shadow ")]
    reasons = [fields(row) for row in lines if row.startswith("clint-causal-reason ")]
    if len(rows) != 2 or {row["class"] for row in rows} != {"position", "writer"}:
        raise RuntimeError("missing causal classes")
    if len(reasons) != 8 or len({row["reason"] for row in reasons}) != 8:
        raise RuntimeError("missing scheduler reason accounting")
    sums = {k: sum(int(row[k]) for row in rows) for k in ("completed", "classified", "matched", "later", "earlier")}
    if (sums["completed"] != int(kms["completed"]) or
            sums["classified"] != int(target["eligible"]) - int(target["abandoned"]) or
            any(sums[k] != int(target[k]) for k in ("matched", "later", "earlier")) or
            sum(int(row["completed"]) for row in reasons) != sums["completed"] or
            int(next(row["completed"] for row in rows if row["class"] == "position")) != int(atomic["position"]) or
            int(summary["candidate_writers"]) > int(summary["candidates"]) or
            sum(int(row["signal_near"]) for row in rows) != int(fence["near"]) or
            sum(int(row["signal_near_late"]) for row in rows) != int(fence["near_late"])):
        raise RuntimeError("causal class/reason accounting does not match real presentation")
    if any(int(r["classified"]) != int(r["matched"]) + int(r["later"]) + int(r["earlier"]) for r in rows):
        raise RuntimeError("causal classified samples do not balance")
    expected = one("clint-kms-outliers ")
    outliers = [fields(row) for row in lines if row.startswith("clint-causal-outlier ")]
    if len(outliers) != int(expected["retained"]):
        raise RuntimeError("causal retained outlier evidence incomplete")
    return f"clint-causal-PASS completed={sums['completed']} later={sums['later']} candidates={summary['candidates']} candidate_writers={summary['candidate_writers']} shadow_only={int(not writer_floor)}"


def writer_floor_coverage(lines):
    def one(prefix):
        found = [fields(row) for row in lines if row.startswith(prefix)]
        if len(found) != 1:
            raise RuntimeError(f"missing unique {prefix} evidence")
        return found[0]
    policy = one("clint-writer-floor ")
    target = one("clint-kms-target ")
    kms = one("clint-kms ")
    decisions, raised = int(policy["decisions"]), int(policy["raised"])
    if (not 0 < raised <= decisions or decisions != int(policy["ambiguous"]) or
            raised != sum(int(policy[key]) for key in ("cold", "uncertain", "learned")) or
            int(policy["max_us"]) <= 0 or int(policy["learned"]) <= 0):
        raise RuntimeError("independent writer floor not exercised or accounting invalid")
    classified = int(target["eligible"]) - int(target["abandoned"])
    if int(target["later"]) or int(target["earlier"]) or int(kms["abandoned"]) or int(target["abandoned"]):
        raise RuntimeError(f"writer-floor-goal-FAIL later={target['later']} earlier={target['earlier']} "
                           f"abandoned={kms['abandoned']} classified={classified} unclassified={target['unclassified']}")
    return (f"writer-floor-goal-PASS decisions={decisions} raised={raised} learned={policy['learned']} "
            f"later=0 earlier=0 abandoned=0 classified={classified} unclassified={target['unclassified']}")


GUARDS = ("timer", "started", "session", "single_head", "no_move", "future_move", "stale_move",
          "capture_suspended", "locked", "disabled", "software", "hdr", "transform", "bypass", "cpu_capture")


def guard_coverage(lines):
    def one(prefix):
        found = [fields(row) for row in lines if row.startswith(prefix)]
        if len(found) != 1:
            raise RuntimeError(f"missing unique {prefix} evidence")
        return found[0]
    count = one("clint-guard-coverage ")
    kms = one("clint-kms ")
    out = one("clint-kms-outliers ")
    sampled, inactive = int(count["sampled"]), int(count["inactive"])
    if sampled != int(kms["completed"]) or int(count["conflicts"]) or not 0 <= inactive <= sampled or not 0 <= int(count["blocked"]) <= sampled:
        raise RuntimeError("guard evidence does not reconcile with completions")
    rows = [fields(row) for row in lines if row.startswith("clint-guard-count ")]
    if len(rows) != len(GUARDS) or {row["guard"] for row in rows} != set(GUARDS):
        raise RuntimeError("missing per-guard counts")
    if any(not 0 <= int(row["completed"]) <= inactive for row in rows) or sum(int(row["completed"]) for row in rows) < inactive:
        raise RuntimeError("guard failure counts impossible")
    causal = [fields(row) for row in lines if row.startswith("clint-causal-outlier ")]
    actual = [fields(row) for row in lines if row.startswith("clint-guard-outlier ")]
    if int(out["retained"]) != int(out["outliers"]) or len(actual) != len(causal) or len(actual) != int(out["retained"]):
        raise RuntimeError("bounded outlier overflow or missing guard evidence")
    ids = [row["seq"] for row in causal]
    if len(set(ids)) != len(ids) or set(ids) != {row["seq"] for row in actual}:
        raise RuntimeError("guard outlier sequence correlation failed")
    by_seq = {row["seq"]: row for row in causal}
    for row in actual:
        v = {k: int(n) for k, n in row.items()}
        begin = int(by_seq[row["seq"]]["begin_ns"])
        if (v["sampled"] != 1 or not 0 <= v["mask"] < 1 << len(GUARDS) or
                v["eligible"] != int(v["mask"] == 0) or not 0 < v["guard_ns"] <= begin):
            raise RuntimeError("guard sample invalid")
        for first, last in (("first_dirty_ns", "latest_dirty_ns"), ("first_pub_ns", "latest_pub_ns"),
                            ("first_repaint_ns", "latest_repaint_ns"), ("first_request_ns", "latest_request_ns"),
                            ("first_transaction_ns", "latest_transaction_ns"),
                            ("move_request_ns", "move_received_ns")):
            if not 0 <= v[first] <= v[last] <= begin:
                raise RuntimeError("availability timestamp order invalid")
        if max(v["latest_repaint_ns"], v["latest_transaction_ns"]) > v["latest_pub_ns"] or v["previous_completion_ns"] > begin or v["unpublished_repaint_ns"] > begin:
            raise RuntimeError("publication or completion timestamp invalid")
        if not 0 <= v["previous_completion_ns"] <= v["previous_release_ns"] <= v["previous_callback_done_ns"] <= begin:
            raise RuntimeError("previous callback retirement chronology invalid")
        if v["blocked_queue_ns"] and not 0 < v["blocked_queue_ns"] <= v["previous_completion_ns"] <= begin:
            raise RuntimeError("pending flip chronology invalid")
    return f"guard-availability-PASS sampled={sampled} inactive={inactive} blocked={count['blocked']} retained={len(actual)}"


ORIGIN_SITES = (
    'unknown',
    'auto_layout_window_toggle_floating',
    'auto_layout_desktop_layout_workspace_toggle',
    'auto_layout_window_layout_action',
    'capture_capture_discarded',
    'capture_session_capture',
    'cursor_destroyed',
    'cursor_refresh',
    'cursor_set_shape',
    'dialog_window_parent',
    'dialog_set_modal',
    'direct_input_capabilities',
    'direct_input_pointer',
    'drag_end_grab',
    'drag_start_drag',
    'kms_enable_output',
    'kms_show_first_frame',
    'kms_show_first_frame_2',
    'layer_gone',
    'lock_surface_gone',
    'lock_abandoned',
    'lock_release',
    'lock_lock_key',
    'lock_lock_local',
    'lock_desktop_request_cover',
    'lock_request_lock',
    'nested_frame_parent_tick',
    'nested_frame_parent_discarded',
    'nested_frame_gpu_ready',
    'nested_output_resize',
    'pointer_warp',
    'pointer_constraints_gone',
    'popup_popup_dismiss',
    'screenshot_desktop_capture_request',
    'seat_grab_move_to',
    'seat_grab_start_grab',
    'seat_grab_benchmark',
    'seat_input_move_icon',
    'seat_windows_seat_activate_window',
    'seat_windows_switch_to',
    'seat_windows_move_to',
    'server_serve',
    'shell_deadline',
    'shell_worker',
    'shell_idle',
    'shell_desktop_guard_changed',
    'shell_desktop_capture_picker_retire',
    'shell_windows_desktop_benchmark_glx',
    'subsurface_gone',
    'surface_unmap',
    'text_refresh_popup',
    'transaction_present',
    'transaction_tree_destroy',
    'window_window_minimize',
    'xwm_windows_detach',
    'xwm_windows_associate',
    'xwm_windows_publish_hints',
    'xwm_windows_apply_modal',
    'xwm_windows_observe_states',
    'xwm_windows_read_property',
    'xwm_windows_handle',
    'xwm_windows_handle_2',
    'xwm_windows_xwm_apply_snap',
    'window_rules_changed',
)

ORIGIN_DETAILS = (
    'panel',
    'desktop',
    'osd',
    'tooltip',
    'panel_preexisting',
    'panel_clock',
    'panel_workspace',
    'panel_recording',
    'panel_capture',
    'panel_windows',
    'panel_start',
    'panel_notices',
    'panel_power',
    'panel_emoji',
    'panel_calendar',
    'panel_volume',
    'panel_battery_shimmer',
    'panel_settings',
    'panel_geometry',
    'band_visual',
)

def origin_coverage(lines):
    def rows(prefix):
        return [fields(row) for row in lines if row.startswith(prefix)]

    def unique(prefix):
        found = rows(prefix)
        if len(found) != 1:
            raise RuntimeError(f"missing unique {prefix} evidence")
        return found[0]

    count = unique("clint-origin-coverage ")
    no_move, no_move_none = int(count["no_move_only"]), int(count["no_move_none"])
    sampled, none, mixed, calls = (int(count[k]) for k in ("sampled", "none", "mixed", "calls"))
    if (sampled != int(unique("clint-kms ")["completed"]) or int(count["conflicts"]) or
            not 0 <= none <= sampled or not 0 <= mixed <= sampled - none or calls < sampled - none + mixed):
        raise RuntimeError("repaint origin completion totals inconsistent")

    if not 0 <= no_move_none <= min(no_move, none) or no_move > sampled:
        raise RuntimeError("no-move-only provenance totals inconsistent")

    def counts(prefix, labels, name):
        actual = rows(prefix)
        if len(actual) != len(labels) or {int(row["id"]) for row in actual} != set(range(len(labels))):
            raise RuntimeError(f"incomplete {name} dictionary")
        values = {}
        for row in actual:
            index, completed = int(row["id"]), int(row["completed"])
            if (row[name] != labels[index] or not 0 <= completed <= sampled - none or
                    not 0 <= int(row["no_move_only"]) <= min(completed, no_move - no_move_none)):
                raise RuntimeError(f"invalid {name} dictionary or count")
            values[index] = completed
        return values

    site_counts = counts("clint-origin-count ", ORIGIN_SITES, "site")
    detail_counts = counts("clint-origin-detail ", ORIGIN_DETAILS, "detail")
    if not sampled - none + mixed <= sum(site_counts.values()) <= calls:
        raise RuntimeError("repaint origin mask counts inconsistent")
    out = unique("clint-kms-outliers ")
    guards = rows("clint-guard-outlier ")
    origins = rows("clint-origin-outlier ")
    if (int(out["retained"]) != int(out["outliers"]) or len(guards) != int(out["retained"]) or
            len(origins) != len(guards) or len({row["seq"] for row in origins}) != len(origins) or
            {row["seq"] for row in origins} != {row["seq"] for row in guards}):
        raise RuntimeError("missing, duplicate or omitted repaint origin outlier")
    by_seq = {row["seq"]: row for row in guards}
    for row in origins:
        guard = by_seq[row["seq"]]
        for prefix, timestamp in (("", "first_repaint_ns"), ("unpublished_", "unpublished_repaint_ns")):
            n, mask, detail = (int(row[prefix + key]) for key in ("calls", "mask", "detail"))
            first, latest = row[prefix + "first"], row[prefix + "latest"]
            if not 0 <= mask < (1 << len(ORIGIN_SITES)) or not 0 <= detail < (1 << len(ORIGIN_DETAILS)):
                raise RuntimeError("unknown origin or detail bit")
            if not n >= mask.bit_count() or bool(n) != bool(mask) or bool(n) != bool(int(guard[timestamp])):
                raise RuntimeError("origin batch does not match its repaint timestamp")
            if n:
                if first not in ORIGIN_SITES or latest not in ORIGIN_SITES or not mask & (1 << ORIGIN_SITES.index(first)) or not mask & (1 << ORIGIN_SITES.index(latest)):
                    raise RuntimeError("origin first/latest absent from mask")
            elif first != "unknown" or latest != "unknown" or detail:
                raise RuntimeError("empty origin batch has attribution")
            if not prefix:
                if any(mask & (1 << index) and not total for index, total in site_counts.items()) or any(detail & (1 << index) and not total for index, total in detail_counts.items()):
                    raise RuntimeError("outlier mask not represented in aggregate coverage")
        sources = [site for i, site in enumerate(ORIGIN_SITES) if int(row["mask"]) & (1 << i)]
        details = [name for i, name in enumerate(ORIGIN_DETAILS) if int(row["detail"]) & (1 << i)]
        print(f"repaint-origin-outlier seq={row['seq']} sources={','.join(sources) or 'none'} "
              f"details={','.join(details) or 'none'} first={row['first']} latest={row['latest']} "
              f"unpublished_calls={row['unpublished_calls']}", flush=True)
    return f"repaint-origin-PASS sampled={sampled} none={none} mixed={mixed} calls={calls} no_move_only={no_move} no_move_none={no_move_none} retained={len(origins)}"



def battery_coverage(lines, mode):
    """Check real hardware state and the actual decorative frame entitlement."""
    def unique(prefix):
        rows = [fields(row) for row in lines if row.startswith(prefix)]
        if len(rows) != 1:
            raise RuntimeError(f"missing unique {prefix} evidence")
        return rows[0]

    receipt = unique("clint-battery-policy ")
    updates, known, plugged, charging, full, dirty, armed = (
        int(receipt[key]) for key in ("updates", "known", "plugged", "charging", "full", "dirty", "armed"))
    if (receipt["mode"] != mode or mode not in ("legacy", "static") or
            not 0 < known == updates or plugged != known or charging not in (0, known) or full not in (0, known)):
        raise RuntimeError("battery comparison requires continuously known plugged-in state with stable charging/full status")
    detail_rows = [fields(row) for row in lines if row.startswith("clint-origin-detail ")]
    shimmer = [row for row in detail_rows if row["detail"] == "panel_battery_shimmer"]
    if len(shimmer) != 1:
        raise RuntimeError("battery decoration source accounting unavailable")
    completed, no_move = (int(shimmer[0][key]) for key in ("completed", "no_move_only"))
    if not 0 <= no_move <= completed <= dirty or min(dirty, armed) < 0:
        raise RuntimeError("battery decoration accounting inconsistent")
    if mode == "legacy" and not (dirty > 0 and armed > 0 and completed > 0 and no_move > 0):
        raise RuntimeError("legacy battery connection sweep did not exercise independent no-move repaint")
    if mode == "static" and any((dirty, armed, completed, no_move)):
        raise RuntimeError("static battery decoration still requested independent repaint or timer")
    target = unique("clint-kms-target ")
    kms = unique("clint-kms ")
    matched, later, earlier, abandoned, unclassified = (
        int(target[key]) for key in ("matched", "later", "earlier", "abandoned", "unclassified"))
    if matched <= 0 or min(later, earlier, abandoned, unclassified) < 0:
        raise RuntimeError("battery comparison presentation accounting unavailable")
    goal = later == earlier == abandoned == int(kms["abandoned"]) == 0
    return (f"battery-policy-PASS mode={mode} updates={updates} known={known} plugged={plugged} "
            f"charging={int(charging == known)} full={int(full == known)} dirty={dirty} armed={armed} "
            f"completed={completed} no_move_only={no_move} matched={matched} later={later} earlier={earlier} "
            f"abandoned={abandoned} unclassified={unclassified}"), goal


def battery_compare(reports):
    modes = ("battery-legacy", "battery-static")
    results = {}
    for mode in modes:
        rows = [fields(line) for line in reports[mode] if line.startswith("battery-policy-PASS ")]
        if len(rows) != 1 or rows[0]["mode"] != mode.removeprefix("battery-"):
            raise RuntimeError(f"{mode}: missing genuine battery policy receipt")
        results[mode] = rows[0]
    old, new = (results[mode] for mode in modes)
    if any(old[key] != new[key] for key in ("charging", "full")):
        raise RuntimeError("charging/full state differed across battery comparison")
    if int(old["completed"]) <= 0 or int(old["no_move_only"]) <= 0 or any(int(new[key]) for key in ("dirty", "armed", "completed", "no_move_only")):
        raise RuntimeError("battery comparison did not remove the proven decorative frame source")
    print(f"battery-comparison-PASS legacy_shimmer={old['completed']} static_shimmer=0 "
          f"legacy_no_move={old['no_move_only']} static_no_move=0 "
          f"legacy_late={old['later']} static_late={new['later']}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--head", required=True)
    parser.add_argument("--prefix", required=True, type=Path)
    parser.add_argument("--card", required=True)
    parser.add_argument("--reverse", action="store_true")
    comparison = parser.add_mutually_exclusive_group()
    comparison.add_argument("--adaptive-policy-comparison", action="store_true", help="Strict versus uncertainty-aware adaptive, omit fixed and immediate")
    comparison.add_argument("--guard-comparison", action="store_true", help="Compare uncertainty-aware 2ms and 4ms readiness slack")
    comparison.add_argument("--integrated-comparison", action="store_true", help="Immediate overlay versus adaptive-aware with combined repair and layer reuse")
    comparison.add_argument("--causal-comparison", action="store_true", help="Matched immediate, integrated adaptive baseline and diagnostic shadow-only adaptive")
    comparison.add_argument("--writer-floor-comparison", action="store_true", help="Immediate, integrated adaptive-aware, conservative writer floor; all causal diagnostics enabled")
    comparison.add_argument("--battery-comparison", action="store_true", help="Matched adaptive-aware native battery decoration legacy/static on known AC")
    comparison.add_argument("--origin-comparison", action="store_true", help="Matched integrated immediate/adaptive-aware with repaint provenance")
    comparison.add_argument("--availability-comparison", action="store_true", help="Matched integrated immediate/adaptive-aware guard and availability diagnostics")
    args = parser.parse_args()
    if args.battery_comparison:
        args.origin_comparison = True
    if args.origin_comparison:
        args.availability_comparison = True
    modes = (["battery-legacy", "battery-static"] if args.battery_comparison else ["immediate", "adaptive-aware"] if args.availability_comparison else ["immediate", "adaptive-aware", "writer-floor"] if args.writer_floor_comparison else ["immediate", "adaptive-aware", "adaptive-diagnostic"] if args.causal_comparison else ["legacy", "immediate", "adaptive-aware"] if args.integrated_comparison else ["adaptive-aware", "adaptive-guard4"] if args.guard_comparison else
             ["adaptive", "adaptive-aware"] if args.adaptive_policy_comparison else ["immediate", "fixed", "adaptive"])
    reports = {}
    failed = False
    for mode in reversed(modes) if args.reverse else modes:
        print(f"=== Overlay drag scheduling: {mode} ===", flush=True)
        command = [sys.executable, str(Path(__file__).with_name("hardware_smoke.py")),
                   "--head", args.head, "--prefix", str(args.prefix), "--card", args.card, "--supervised",
                   "--xwayland-gl", "--overlay-drag-benchmark", "legacy" if mode == "legacy" else "reuse", "--duration", "70"]
        if mode != "legacy":
            command += ["--overlay-drag-schedule", "adaptive-aware" if mode in ("adaptive-diagnostic", "writer-floor", "battery-legacy", "battery-static") else mode]
        if args.availability_comparison or (args.integrated_comparison and mode == "adaptive-aware") or ((args.causal_comparison or args.writer_floor_comparison) and mode != "immediate"):
            command.append("--integrated-repair")
        if args.availability_comparison or args.writer_floor_comparison or (args.causal_comparison and mode in ("immediate", "adaptive-diagnostic")):
            command.append("--causal-schedule")
        if args.availability_comparison:
            command.append("--availability-probe")
        if args.origin_comparison:
            command.append("--origin-probe")
        if args.battery_comparison:
            command += ["--battery-decoration", mode.removeprefix("battery-")]
        if mode == "writer-floor":
            command.append("--writer-floor")
        reports[mode] = []
        with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, errors="replace", bufsize=1) as child:
            for line in child.stdout:
                print(line, end="", flush=True)
                if line.startswith(("drag-ready ", "drag-phase=", "drag-compositor-cpu_s=", "clint-move-latency ", "drag-atomic-PASS ", "battery-policy-PASS ")):
                    reports[mode].append(line.rstrip("\n"))
            code = child.wait()
        if code:
            print(f"drag-schedule-mode-FAIL mode={mode} exit={code}", flush=True)
            failed = True
    try:
        compare(reports, not failed)
        if args.battery_comparison:
            battery_compare(reports)
    except (RuntimeError, ValueError, KeyError) as err:
        print(f"drag-schedule-comparison-FAIL: {err}", flush=True)
        return 1
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
