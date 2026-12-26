#!/usr/bin/env python3
"""Device-free checks for the fixed grab harness and strict latency accounting."""
import socket
import subprocess
import threading
import unittest
from unittest.mock import Mock, patch

import hardware_overlay_drag as drag
from hardware_smoke import finish_scripted_session


class DragTests(unittest.TestCase):
    def test_background_damage_proof_requires_both_slots_and_no_gpu_timing(self):
        row = "clint-live-overlay background-damage full=2 partial=198 pixels=2000 extent_pixels=20000 slot0=99 slot1=99 proof0=7 proof1=7 failed=0"
        summary = "clint-live-overlay summary repainted=200 frames=400 completed=400 entered=1 restored=1"
        win = "clint-live-overlay move-window reused=198 completed=198 readbacks=13 readback_failed=0"
        self.assertIn("damage-PASS", drag.background_damage_coverage([row], summary, [win], [], True))
        for bad in (row.replace("proof1=7", "proof1=0"), row.replace("slot1=99", "slot1=0"), row.replace("failed=0", "failed=1")):
            with self.assertRaises(RuntimeError):
                drag.background_damage_coverage([bad], summary, [win], [], True)
        with self.assertRaises(RuntimeError):
            drag.background_damage_coverage([row], summary, [win], ["GPU evidence"], True)

    def test_damage_comparison_requires_separate_proof_and_matched_samples(self):
        from contextlib import redirect_stdout
        from io import StringIO
        import hardware_overlay_background_compare as compare
        scene = ["resize-background-PASS panels=12 blended_pixels=6220800 output=1920x1200",
                 "resize-background-stable: all 12 presented panels retained",
                 "drag-phase=changing-background requests=708 content_updates=708",
                 "drag-compositor-cpu_s=0.1",
                 "clint-move-latency ipc_mean_us=10000 ipc_p95_upper_us=20000"]
        baseline = scene + ["drag-window-PASS background_samples=360 gpu_ms=1200 background_ms=1190 window_ms=10"]
        damage = scene + ["drag-window-PASS background_samples=359 gpu_ms=120 background_ms=110 window_ms=10",
                          "drag-background-damage-PASS"]
        proof = scene + ["drag-background-damage-PASS"]
        # Exact receipt prefixes always include numeric fields.
        damage[-1] += " proof0=0 proof1=0"
        proof[-1] += " proof0=8 proof1=8"
        with redirect_stdout(StringIO()) as output:
            compare.compare_damage({"cached": baseline, "damage": damage, "damage-proof": proof})
        self.assertIn("damage-comparison-PASS", output.getvalue())
        with self.assertRaises(RuntimeError):
            compare.compare_damage({"cached": baseline, "damage": damage, "damage-proof": scene})
        with self.assertRaises(RuntimeError):
            compare.compare_damage({"cached": baseline, "damage": [line.replace("359", "100") for line in damage], "damage-proof": proof})

    def test_causal_classification_preserves_all_target_and_reason_counts(self):
        from hardware_overlay_schedule_compare import causal_coverage
        rows = [
            "clint-kms head=0 completed=12",
            "clint-kms-target eligible=10 abandoned=0 matched=9 later=1 earlier=0",
            "clint-kms-atomic position=8",
            "clint-kms-fence near=1 near_late=1",
            "clint-causal-coverage candidates=6 candidate_writers=1",
            "clint-causal-shadow class=position completed=8 classified=7 matched=7 later=0 earlier=0 signal_near=0 signal_near_late=0",
            "clint-causal-shadow class=writer completed=4 classified=3 matched=2 later=1 earlier=0 signal_near=1 signal_near_late=1",
            "clint-kms-outliers retained=1",
            "clint-causal-outlier seq=123 class=rendered",
        ] + [f"clint-causal-reason reason={reason} completed={count}"
             for reason, count in zip(("inactive", "no_hold", "risk", "late_arrival", "no_window", "timer", "elapsed", "error_timer"), (1, 0, 1, 2, 0, 8, 0, 0))]
        self.assertIn("shadow_only=1", causal_coverage(rows))
        for old, new in (("completed=12", "completed=13"), ("candidate_writers=1", "candidate_writers=7"), ("retained=1", "retained=2"), ("eligible=10", "eligible=9")):
            with self.assertRaises(RuntimeError):
                causal_coverage([row.replace(old, new) for row in rows])

    def test_writer_floor_requires_actual_raised_independent_margin_and_no_late_targets(self):
        from hardware_overlay_schedule_compare import writer_floor_coverage
        rows = ["clint-writer-floor decisions=1200 ambiguous=1200 raised=400 cold=10 uncertain=20 learned=370 max_us=9833",
                "clint-kms-target eligible=2163 unclassified=39 later=0 earlier=0 abandoned=0",
                "clint-kms abandoned=0"]
        self.assertIn("goal-PASS", writer_floor_coverage(rows))
        for old, new in (("ambiguous=1200", "ambiguous=1199"), ("learned=370", "learned=0"), ("later=0", "later=1"), ("earlier=0", "earlier=1"), ("abandoned=0", "abandoned=1")):
            with self.assertRaises(RuntimeError):
                writer_floor_coverage([row.replace(old, new) for row in rows])

    def test_guard_availability_reconciles_all_outlier_sequences_and_intervals(self):
        from hardware_overlay_schedule_compare import guard_coverage, GUARDS
        rows = ["clint-kms completed=10",
                "clint-kms-outliers outliers=1 retained=1",
                "clint-guard-coverage sampled=10 inactive=1 blocked=2 conflicts=0",
                "clint-causal-outlier seq=123 begin_ns=100",
                "clint-guard-outlier seq=123 sampled=1 eligible=0 mask=64 guard_ns=99 move_request_ns=1 move_received_ns=2 "
                "first_dirty_ns=50 latest_dirty_ns=80 first_pub_ns=50 latest_pub_ns=80 first_repaint_ns=45 latest_repaint_ns=70 "
                "first_transaction_ns=42 latest_transaction_ns=68 first_request_ns=0 latest_request_ns=0 unpublished_repaint_ns=90 blocked_queue_ns=40 previous_completion_ns=95 previous_release_ns=96 previous_callback_done_ns=97 previous_vblank_ns=94"]
        rows += [f"clint-guard-count guard={name} completed={int(name == 'stale_move')}" for name in GUARDS]
        self.assertIn("availability-PASS", guard_coverage(rows))
        for old, new in (("sampled=10", "sampled=9"), ("conflicts=0", "conflicts=1"),
                         ("outliers=1", "outliers=2"), ("eligible=0", "eligible=1"),
                         ("previous_completion_ns=95", "previous_completion_ns=30")):
            with self.assertRaises(RuntimeError):
                guard_coverage([row.replace(old, new) for row in rows])

    def test_origin_coverage_reconciles_actual_published_and_unpublished_sources(self):
        from hardware_overlay_schedule_compare import origin_coverage, ORIGIN_SITES, ORIGIN_DETAILS
        shell = ORIGIN_SITES.index("shell_deadline")
        clock = ORIGIN_DETAILS.index("panel_clock")
        rows = ["clint-kms completed=10",
                "clint-kms-outliers outliers=1 retained=1",
                "clint-origin-coverage sampled=10 none=1 mixed=1 calls=11 conflicts=0 no_move_only=1 no_move_none=0",
                "clint-guard-outlier seq=123 first_repaint_ns=20 unpublished_repaint_ns=30",
                f"clint-origin-outlier seq=123 calls=2 mask={1 << shell} first=shell_deadline latest=shell_deadline detail={1 << clock} "
                "unpublished_calls=1 unpublished_mask=1 unpublished_first=unknown unpublished_latest=unknown unpublished_detail=0"]
        rows += [f"clint-origin-count id={i} site={name} completed={9 if i == shell else 1 if i == 0 else 0} no_move_only={int(i == shell)}"
                 for i, name in enumerate(ORIGIN_SITES)]
        rows += [f"clint-origin-detail id={i} detail={name} completed={1 if i == clock else 0} no_move_only={int(i == clock)}"
                 for i, name in enumerate(ORIGIN_DETAILS)]
        self.assertIn("origin-PASS", origin_coverage(rows))
        for old, new in (("sampled=10", "sampled=9"), ("conflicts=0", "conflicts=1"),
                         ("first_repaint_ns=20", "first_repaint_ns=0"),
                         ("unpublished_repaint_ns=30", "unpublished_repaint_ns=0"),
                         ("latest=shell_deadline", "latest=unknown"),
                         ("retained=1", "retained=2")):
            with self.assertRaises(RuntimeError):
                origin_coverage([row.replace(old, new) for row in rows])


    def test_battery_comparison_requires_actual_ac_and_no_static_entitlement(self):
        from hardware_overlay_schedule_compare import battery_coverage, battery_compare
        from contextlib import redirect_stdout
        from io import StringIO
        legacy = ["clint-battery-policy mode=legacy updates=2 known=2 plugged=2 charging=2 full=0 dirty=50 armed=60",
                  "clint-origin-detail id=16 detail=panel_battery_shimmer completed=48 no_move_only=46",
                  "clint-kms-target matched=2150 later=1 earlier=0 abandoned=0 unclassified=40",
                  "clint-kms abandoned=0"]
        static = ["clint-battery-policy mode=static updates=1 known=1 plugged=1 charging=1 full=0 dirty=0 armed=0",
                  "clint-origin-detail id=16 detail=panel_battery_shimmer completed=0 no_move_only=0",
                  "clint-kms-target matched=2151 later=0 earlier=0 abandoned=0 unclassified=40",
                  "clint-kms abandoned=0"]
        old, old_goal = battery_coverage(legacy, "legacy")
        new, new_goal = battery_coverage(static, "static")
        self.assertFalse(old_goal)
        self.assertTrue(new_goal)
        with redirect_stdout(StringIO()) as output:
            battery_compare({"battery-legacy": [old], "battery-static": [new]})
        self.assertIn("battery-comparison-PASS", output.getvalue())
        for old_value, new_value in (("plugged=1", "plugged=0"), ("known=1", "known=0"), ("updates=1", "updates=2"), ("dirty=0", "dirty=1"), ("armed=0", "armed=1")):
            with self.assertRaises(RuntimeError):
                battery_coverage([row.replace(old_value, new_value) for row in static], "static")
        with self.assertRaises(RuntimeError):
            battery_coverage([row.replace("no_move_only=46", "no_move_only=0") for row in legacy], "legacy")
        with self.assertRaises(RuntimeError):
            battery_compare({"battery-legacy": [old], "battery-static": [new.replace("charging=1", "charging=0")]})
        self.assertFalse(battery_coverage([row.replace("later=0", "later=1") for row in static], "static")[1])

    def test_battery_comparison_launches_matched_adaptive_aware_modes(self):
        from contextlib import redirect_stdout
        from io import StringIO
        import hardware_overlay_schedule_compare as compare
        process = Mock()
        process.__enter__ = Mock(return_value=process)
        process.__exit__ = Mock(return_value=None)
        process.stdout = []
        process.wait.return_value = 0
        with patch("sys.argv", ["compare", "--head", "pin", "--prefix", "out", "--card", "/dev/dri/card1", "--battery-comparison"]), \
                patch.object(compare.subprocess, "Popen", return_value=process) as launch, \
                patch.object(compare, "compare") as report, patch.object(compare, "battery_compare"), redirect_stdout(StringIO()):
            self.assertEqual(compare.main(), 0)
        self.assertEqual(launch.call_count, 2)
        for mode, call in zip(("legacy", "static"), launch.call_args_list):
            command = call.args[0]
            self.assertEqual(command[command.index("--overlay-drag-schedule") + 1], "adaptive-aware")
            self.assertEqual(command[command.index("--battery-decoration") + 1], mode)
            for flag in ("--integrated-repair", "--causal-schedule", "--availability-probe", "--origin-probe"):
                self.assertIn(flag, command)
        report.assert_called_once()

    def test_availability_comparison_launches_two_identical_repair_profiles(self):
        from contextlib import redirect_stdout
        from io import StringIO
        import hardware_overlay_schedule_compare as compare
        process = Mock()
        process.__enter__ = Mock(return_value=process)
        process.__exit__ = Mock(return_value=None)
        process.stdout = []
        process.wait.return_value = 0
        with patch("sys.argv", ["compare", "--head", "pin", "--prefix", "out", "--card", "/dev/dri/card1", "--origin-comparison"]), \
                patch.object(compare.subprocess, "Popen", return_value=process) as launch, \
                patch.object(compare, "compare") as report, redirect_stdout(StringIO()):
            self.assertEqual(compare.main(), 0)
        self.assertEqual(launch.call_count, 2)
        for mode, call in zip(("immediate", "adaptive-aware"), launch.call_args_list):
            cmd = call.args[0]
            self.assertEqual(cmd[cmd.index("--overlay-drag-schedule") + 1], mode)
            self.assertIn("--integrated-repair", cmd)
            self.assertIn("--causal-schedule", cmd)
            self.assertIn("--availability-probe", cmd)
            self.assertIn("--origin-probe", cmd)
            self.assertNotIn("--writer-floor", cmd)
        report.assert_called_once()

    def test_connected_grab_protocol_draws_only_in_changing_phase(self):
        parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        with child:
            control = drag.DragControl(parent.detach())
            commands = []
            count = 8
            class Fixture:
                updates = []
                def paint(self, revision):
                    self.updates.append(revision)
            fixture = Fixture()
            control.fixture = fixture
            def server():
                for _ in range(count):
                    command = child.recv(64).decode()
                    commands.append(command)
                    if command.startswith("drag-begin") or command.startswith("drag-move"):
                        fields = command.split()
                        child.sendall(f"ok {fields[1]} {fields[2]} 320 240".encode())
                    else:
                        child.sendall(b"ok")
            thread = threading.Thread(target=server)
            thread.start()
            try:
                with patch.object(drag.time, "monotonic_ns", return_value=123):
                    control.begin("changing")
                    for i in range(6):
                        control.position(1, 32 + i, 32)
                    control.end()
                self.assertEqual(fixture.updates, [1])
                self.assertEqual(commands[0], "drag-begin 32 32")
                self.assertEqual(commands[-2], "drag-move 37 32 123")
                self.assertEqual(commands[-1], "drag-end")
            finally:
                control.close()
                thread.join(timeout=1)

    def test_latency_counts_balanced_and_no_photon_claim(self):
        def row(recording, requests, noop, coalesced, presented, invalid=0):
            return (f"clint-move-latency head=0 connector=128 recording={recording} requests={requests} "
                    f"noop={noop} coalesced={coalesced} invalid={invalid} abandoned=0 presented={presented} "
                    "mean_us=10000 ipc_mean_us=10040 ipc_p50_upper_us=12000 ipc_p95_upper_us=20000 ipc_p99_upper_us=22000")
        a, b = row(0, 100, 1, 1, 98), row(1, 0, 0, 0, 0)
        self.assertEqual(drag.drag_latency_summary(a + "\n" + b, 100), a)
        for bad in (row(0, 99, 1, 1, 97), row(0, 100, 1, 1, 97), row(0, 100, 1, 1, 97, 1)):
            with self.assertRaises(RuntimeError):
                drag.drag_latency_summary(bad + "\n" + b, 100)
        with self.assertRaises(RuntimeError):
            drag.drag_latency_summary(a + "\n" + row(1, 1, 1, 0, 0), 100)


    def test_promotion_coverage_refuses_ordinary_path(self):
        bad = "clint-live-overlay summary completed=2 rejected=2136 reused_completed=0"
        with self.assertRaisesRegex(RuntimeError, "insufficient promoted frames"):
            drag.promotion_coverage(bad, False)
        valid = "clint-live-overlay summary completed=2119 rejected=3 reused_completed=1733"
        self.assertIn("completed=2119", drag.promotion_coverage(valid, True))
        with self.assertRaisesRegex(RuntimeError, "insufficient position-only reuse"):
            drag.promotion_coverage(valid.replace("1733", "1"), True)
        reasons = ("clint-live-overlay rejections geometry=0 occluded=0 no_content=0 mode=0 "
                   "no_cursor=0 planes=0 cursor_bounds=0 allocation=0 window_render=0 cursor_buffer=3 "
                   "background=0 request=0 test_commit=0 commit=0")
        drag.check_rejections(valid, [reasons])
        with self.assertRaisesRegex(RuntimeError, "does not balance"):
            drag.check_rejections(valid, [reasons.replace("cursor_buffer=3", "cursor_buffer=2")])

    def test_resize_coverage_requires_changed_sizes_and_readbacks(self):
        valid = ("clint-live-overlay resize attempts=110 deferred=4 rejected=6 accepted=100 completed=100 "
                 "size_changes=35 current=80 waiting=20 max_gap_px=12 readbacks=3 readback_failed=0")
        self.assertIn("resize-PASS", drag.resize_coverage([valid]))
        for bad in (valid.replace("size_changes=35", "size_changes=1"),
                    valid.replace("completed=100", "completed=99"),
                    valid.replace("deferred=4", "deferred=5"),
                    valid.replace("readbacks=3", "readbacks=2"),
                    valid.replace("readback_failed=0", "readback_failed=1"),
                    valid.replace("current=80", "current=0").replace("waiting=20", "waiting=100")):
            with self.assertRaises(RuntimeError):
                drag.resize_coverage([bad])
        with self.assertRaises(RuntimeError):
            drag.resize_coverage([])

    def test_atomic_evidence_rejects_missing_writer_and_position_samples(self):
        row = ("clint-kms-atomic head=0 connector=1 position=1800 rendered=300 demote=3 "
               "position_evidence=1790 rendered_evidence=290 demote_evidence=3")
        target = "clint-kms-target head=0 connector=1 eligible=2105 matched=2104 later=1 earlier=0 abandoned=0 unclassified=5"
        self.assertIn("drag-atomic-PASS", drag.atomic_schedule_summary(row + "\n" + target))
        for bad in (row.replace("rendered_evidence=290", "rendered_evidence=0"),
                    row.replace("position_evidence=1790", "position_evidence=0"),
                    row.replace("rendered_evidence=290", "rendered_evidence=301")):
            with self.assertRaises(RuntimeError):
                drag.atomic_schedule_summary(bad + "\n" + target)
        with self.assertRaises(RuntimeError):
            drag.atomic_schedule_summary(row + "\n" + target.replace("matched=2104", "matched=2103"))

    def test_schedule_comparison_checks_same_geometry_and_phases(self):
        from contextlib import redirect_stdout
        from io import StringIO
        import hardware_overlay_schedule_compare as compare
        logs = [
            "drag-ready fixture=320x240 output=1920x1200 hz=59 path=240x120 pid=1",
            "drag-phase=static requests=708 content_updates=0 cpu_s=0.01",
            "drag-phase=changing requests=708 content_updates=118 cpu_s=0.02",
            "drag-phase=static-again requests=708 content_updates=0 cpu_s=0.01",
            "drag-compositor-cpu_s=0.04 elapsed_s=36.0",
            "clint-move-latency head=0 connector=1 recording=0 requests=2124 presented=2121 coalesced=0 ipc_mean_us=12000 ipc_p95_upper_us=20000 ipc_p99_upper_us=21000 ipc_max_us=23000",
            "drag-atomic-PASS matched=2100 later=0 unclassified=5",
        ]
        with redirect_stdout(StringIO()) as output:
            compare.compare(dict.fromkeys(("immediate", "fixed", "adaptive"), logs))
        self.assertIn("drag-schedule-comparison-PASS", output.getvalue())
        with redirect_stdout(StringIO()), self.assertRaises(RuntimeError):
            compare.compare({"immediate": logs, "adaptive": [line.replace("1920x1200", "1920x1080") for line in logs]})

    def test_uncertainty_policy_requires_bounded_escalation(self):
        good = "clint-adaptive-uncertainty observations=45 escalated=0 max_streak=2 max_window=6"
        self.assertEqual(drag.adaptive_uncertainty_summary([good]), good)
        for rows in ([], [good, good], [good.replace("max_streak=2", "max_streak=4")],
                     [good.replace("escalated=0", "escalated=1")]):
            with self.assertRaises(RuntimeError):
                drag.adaptive_uncertainty_summary(rows)

    def test_guard_comparison_requires_requested_readiness_slack(self):
        self.assertIn("guard_us=4000", drag.adaptive_guard_summary(["clint-adaptive-guard guard_us=4000"], 4000))
        with self.assertRaises(RuntimeError):
            drag.adaptive_guard_summary(["clint-adaptive-guard guard_us=2000"], 4000)

    def test_continuous_drag_background_coverage_requires_actual_primary_reuse(self):
        def pass_row(kind, count):
            return f"clint-resize-gpu-pass kind={kind} attempts={count} samples={count} dropped=0 total_ns={count*1000000} mean_us={1000 if count else 0} p95_upper_us={1000 if count else 0} max_us={1000 if count else 0}"
        def gpu(background):
            return ["clint-resize-gpu supported=1 stopped=1 invalid=0 disjoint=0",
                    pass_row("primary", 0), pass_row("window", 700), pass_row("background", background), pass_row("proof", 0)]
        summary = "clint-live-overlay summary repainted=700"
        full = "clint-live-overlay move-background repainted=700 reused=0 completed=0 readbacks=0 readback_failed=0"
        cached = "clint-live-overlay move-background repainted=10 reused=690 completed=690 readbacks=44 readback_failed=0"
        self.assertIn("background_samples=700", drag.move_background_coverage(summary, [full], gpu(700), False))
        self.assertIn("background_samples=10", drag.move_background_coverage(summary, [cached], gpu(10), True))
        for rows, evidence in (([full],gpu(10)), ([cached.replace("completed=690","completed=689")],gpu(10)),
                               ([cached],gpu(700)), ([cached.replace("readbacks=44","readbacks=0")],gpu(10))):
            with self.assertRaises(RuntimeError):
                drag.move_background_coverage(summary, rows, evidence, True)

    def test_reverse_reuse_requires_window_and_cursor_readback_and_real_background_work(self):
        def gpu(window):
            def row(kind, n):
                return f"clint-resize-gpu-pass kind={kind} attempts={n} samples={n} dropped=0 total_ns={n*1000000} mean_us={1000 if n else 0} p95_upper_us={1000 if n else 0} max_us={1000 if n else 0}"
            return ["clint-resize-gpu supported=1 stopped=1 invalid=0 disjoint=0",
                    row("window", window), row("background", 700), row("primary", 0), row("proof", 0)]
        summary = "clint-live-overlay summary repainted=700"
        full = "clint-live-overlay move-window repainted=700 reused=0 completed=0 readbacks=0 readback_failed=0 background_changed=690"
        held = "clint-live-overlay move-window repainted=10 reused=690 completed=690 readbacks=44 readback_failed=0 background_changed=690"
        self.assertIn("drag-window-PASS", drag.move_background_coverage(summary, [full], gpu(700), False, retain_window=True))
        self.assertIn("window_samples=10", drag.move_background_coverage(summary, [held], gpu(10), True, retain_window=True))
        for data, evidence in ((held, gpu(700)), (held.replace("readbacks=44", "readbacks=43"), gpu(10)),
                               (held.replace("background_changed=690", "background_changed=30"), gpu(10))):
            with self.assertRaises(RuntimeError):
                drag.move_background_coverage(summary, [data], evidence, True, retain_window=True)

    def test_background_comparison_rejects_different_rendered_work(self):
        from contextlib import redirect_stdout
        from io import StringIO
        import hardware_overlay_background_compare as compare
        common = [
            "resize-background-PASS panels=12 blended_pixels=6220800 output=1920x1200",
            "resize-background-stable: all 12 presented panels retained",
            "drag-phase=changing requests=708 content_updates=708 cpu_s=0.1",
            "drag-compositor-cpu_s=0.1 elapsed_s=12.0",
            "clint-move-latency head=0 connector=1 recording=0 requests=708 ipc_mean_us=12000 ipc_p95_upper_us=20000",
        ]
        full = common + ["drag-background-PASS window_samples=700 background_samples=700 reused=0 gpu_ms=2000"]
        cached = common + ["drag-background-PASS window_samples=695 background_samples=5 reused=690 gpu_ms=200"]
        with redirect_stdout(StringIO()) as output:
            compare.compare({"full": full, "cached": cached})
        self.assertIn("change_percent=-90.0", output.getvalue())
        with redirect_stdout(StringIO()), self.assertRaises(RuntimeError):
            compare.compare({"full": full, "cached": [line.replace("window_samples=695", "window_samples=420") for line in cached]})

    def test_session_drains_then_terminates_on_success(self):
        session = Mock()
        session.poll.return_value = None
        session.wait.side_effect = [subprocess.TimeoutExpired("timeout", 2), 0]
        self.assertEqual(finish_scripted_session(session, True), 0)
        session.terminate.assert_called_once()
        session.wait.assert_any_call(timeout=2)

    def test_session_failure_has_no_drain(self):
        session = Mock()
        session.poll.return_value = None
        session.wait.return_value = 124
        self.assertEqual(finish_scripted_session(session, False), 124)
        session.terminate.assert_called_once()
        session.wait.assert_called_once_with()

    def test_session_already_exited_is_not_signaled(self):
        session = Mock()
        session.poll.return_value = 42
        session.wait.return_value = 42
        self.assertEqual(finish_scripted_session(session, True), 42)
        session.terminate.assert_not_called()


if __name__ == "__main__":
    unittest.main()
