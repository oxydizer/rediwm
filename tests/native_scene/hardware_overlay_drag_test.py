#!/usr/bin/env python3
"""Device-free checks for the fixed grab harness and strict latency accounting."""
import socket
import threading
import unittest
from unittest.mock import patch

import hardware_overlay_drag as drag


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


if __name__ == "__main__":
    unittest.main()
