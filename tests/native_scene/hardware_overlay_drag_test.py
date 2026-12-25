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
