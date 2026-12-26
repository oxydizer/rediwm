#!/usr/bin/env python3
"""Device-free checks for the deterministic workload and private IPC client."""
import socket
import threading
import unittest
from unittest.mock import patch

import hardware_workload as workload


class WorkloadTests(unittest.TestCase):
    def test_path_repeats_at_exact_sample_boundaries(self):
        path = list(workload.points(8, 60, 240, 120))
        self.assertEqual(len(path), 480)
        self.assertEqual(path[:240], path[240:])
        self.assertEqual([path[index] for index in (0, 60, 120, 180)],
                         [(32, 32), (272, 32), (272, 152), (32, 152)])
        self.assertTrue(all(32 <= x <= 272 and 32 <= y <= 152 for x, y in path))

    def test_absolute_schedule_has_no_accumulated_sleep_drift(self):
        class Clock:
            elapsed = 0.0
            def now(self):
                return self.elapsed
            def sleep(self, delay):
                self.elapsed += delay
        class X11:
            positions = []
            def position(self, _, x, y):
                self.positions.append((x, y))
                clock.elapsed += 0.003  # Simulated IPC overhead per request.
            def box(self, _):
                return (*self.positions[-1], 320, 240)
        class Gears:
            def poll(self):
                return None
        clock, x11 = Clock(), X11()
        with patch.object(workload.time, "monotonic", clock.now), patch.object(workload.time, "sleep", clock.sleep):
            workload.move_phase(x11, 1, 8, 60, 240, 120, Gears())
        self.assertEqual(x11.positions, list(workload.points(8, 60, 240, 120)))
        self.assertAlmostEqual(clock.elapsed, 8.0, places=5)

    def test_wlroots_trace_counts_gaps_not_native_targets(self):
        phases = "\n".join(f"workload-move seconds=8 start_ns={i*100} end_ns={i*100+90}" for i in range(3))
        lines = "\n".join(f"info(frame_trace): P out=eDP-1 cseq={idx} presented=1 when={when} now={when} vseq={seq} refresh=16666667 flags=1" for idx,(when,seq) in enumerate(((10,1),(20,2),(110,10),(120,12),(210,20),(220,21))))
        result = workload.wlroots_trace_summary(lines, phases)
        self.assertEqual([row["presentations"] for row in result], [2,2,2])
        self.assertEqual([row["sequence_gaps"] for row in result], [0,1,0])

    def test_move_latency_accounting(self):
        def row(recording, requests, presented, coalesced=0, invalid=0):
            return (f"clint-move-latency head=0 connector=128 recording={recording} "
                    f"requests={requests} noop=0 coalesced={coalesced} invalid={invalid} abandoned=0 "
                    f"presented={presented} mean_us=9000 p50_upper_us=9000 p95_upper_us=16000 "
                    "p99_upper_us=17000 max_us=17100 publish_mean_us=100 publish_p95_upper_us=250 "
                    "ipc_mean_us=9200 ipc_p50_upper_us=9250 ipc_p95_upper_us=16250 ipc_p99_upper_us=17250 ipc_max_us=17300")
        before = row(0, 960, 958, 2)
        during = row(1, 1920, 1920)
        self.assertEqual(workload.move_latency_summary(before + "\n" + during), [before, during])
        for bad in (row(1, 1919, 1919), row(1, 1920, 1919, invalid=1),
                    row(1, 1920, 1919), row(0, 1920, 1920)):
            with self.assertRaises(RuntimeError):
                workload.move_latency_summary(before + "\n" + bad)

    def test_phase_sweep_has_balanced_coverage(self):
        lines = []
        totals = []
        for recording in (0, 1):
            totals.append(dict(head=0, connector=128, recording=recording,
                               requests=81, noop=1, presented=80, ipc_mean_us=10000))
            lines.append(f"clint-move-stage head=0 connector=128 recording={recording} samples=80 before_queue_mean_us=4000 queued_mean_us=6000")
            for bin_index in range(9):
                count = 10 if bin_index < 8 else 0
                lines.append(f"clint-move-phase head=0 connector=128 recording={recording} bin={bin_index} arrivals={count} busy={count} presented={count}")
        self.assertEqual(len(workload.move_phase_summary("\n".join(lines), totals)), 20)
        broken = [line.replace("bin=1 arrivals=10", "bin=0 arrivals=10") for line in lines]
        with self.assertRaises(RuntimeError):
            workload.move_phase_summary("\n".join(broken), totals)
        broken = [line.replace("before_queue_mean_us=4000", "before_queue_mean_us=1000") for line in lines]
        with self.assertRaises(RuntimeError):
            workload.move_phase_summary("\n".join(broken), totals)

    def test_capture_cadence_balances_deliveries(self):
        row = ("recorder-cadence grid=1 requests=954 ready=952 pool_busy=0 skipped_slots=0 "
               "late_mean_us=200 late_max_ms=4 gaps=951 gap_mean_us=33000 gap_max_ms=50 "
               "short_gaps=5 long_gaps=4 invalid_time=0")
        self.assertEqual(workload.capture_cadence_summary(row, True, ["native GPU capture delivered=953"]), row)
        with self.assertRaises(RuntimeError):
            workload.capture_cadence_summary(row, False, ["native GPU capture delivered=953"])
        with self.assertRaises(RuntimeError):
            workload.capture_cadence_summary(row, True, ["native GPU capture delivered=950"])

    def test_late_schedule_timer_accounting(self):
        idle = "clint-late-schedule arms=0 fires=0 cancelled=0 errors=0 max_delay_ms=0 margin_ms=0 backed_off=0"
        active = "clint-late-schedule arms=1000 fires=998 cancelled=2 errors=0 max_delay_ms=8 margin_ms=0 backed_off=0"
        self.assertEqual(workload.late_schedule_summary([idle], True), idle)
        self.assertEqual(workload.late_schedule_summary([active], False), active)
        fixed = active.replace("max_delay_ms=8 margin_ms=0", "max_delay_ms=11 margin_ms=5")
        self.assertEqual(workload.late_schedule_summary([fixed], False, 5), fixed)
        with self.assertRaises(RuntimeError):
            workload.late_schedule_summary([fixed.replace("backed_off=0", "backed_off=1")], False, 5)
        with self.assertRaises(RuntimeError):
            workload.late_schedule_summary([active], True)
        with self.assertRaises(RuntimeError):
            workload.late_schedule_summary([idle], False)
        with self.assertRaises(RuntimeError):
            workload.late_schedule_summary([active.replace("cancelled=2", "cancelled=1")], False)

    def test_adaptive_reserve_evidence_and_idle_accounting(self):
        idle = "clint-adaptive-reserve samples=0 healthy=0 risk_events=0 widened=0 tightened=0 epochs=0 min_us=0 max_us=0 final_us=0"
        active = "clint-adaptive-reserve samples=500 healthy=498 risk_events=2 widened=1 tightened=4 epochs=1 min_us=3000 max_us=10000 final_us=5000"
        self.assertEqual(workload.adaptive_reserve_summary([idle], True), idle)
        self.assertEqual(workload.adaptive_reserve_summary([active], False), active)
        for invalid in (active.replace("tightened=4", "tightened=5"),
                        active.replace("widened=1", "widened=3"),
                        active.replace("final_us=5000", "final_us=10001"),
                        active.replace("epochs=1", "epochs=2")):
            with self.assertRaises(RuntimeError):
                workload.adaptive_reserve_summary([invalid], False)
        with self.assertRaises(RuntimeError):
            workload.adaptive_reserve_summary([active], True)

    def test_ipc_packet_is_fixed_and_failed_command_is_not_success(self):
        parent, child = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        with child:
            control = workload.Control(parent.detach())
            seen = []
            def server():
                seen.append(child.recv(64))
                child.sendall(b"blocked")
            thread = threading.Thread(target=server)
            thread.start()
            try:
                with self.assertRaisesRegex(RuntimeError, "blocked"):
                    control.expect("record-start")
            finally:
                control.socket.close()
                thread.join(timeout=1)
            self.assertEqual(seen, [b"record-start"])


if __name__ == "__main__":
    unittest.main()
