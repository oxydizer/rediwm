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
