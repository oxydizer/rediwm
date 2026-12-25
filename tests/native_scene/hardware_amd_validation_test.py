#!/usr/bin/env python3
import unittest
from contextlib import redirect_stdout
from io import StringIO
from unittest.mock import Mock, patch
from pathlib import Path

from hardware_amd_validation import Trace, pairs, summarize
from hardware_amd_validation_compare import compare


def trace(events):
    return f"# entries-in-buffer/entries-written: {len(events)}/{len(events)}   #P: 4\n" + "\n".join(events)


def event(kind, time, state="0000000000123456", pid=1234, result=0):
    detail = f"state={state} allow_modeset=0" if kind == "begin" else f"state={state} res={result} async_update=0 allow_modeset=0"
    return f"rediwm-native-{pid} [002] .... {time}: amdgpu_dm_atomic_check_{kind}: {detail}"


class Validation(unittest.TestCase):
    def test_pairs_match_hash_and_pid_not_adjacent_events(self):
        events = [event("begin", "12.100003"), event("finish", "12.100040")]
        self.assertEqual(pairs(trace(events), 1234), [(12100003000, 12100040000, 0)])
        for broken in (
            events[:1], events + events[:1], events[:1] + [event("finish", "12.100040", state="0000000000123457")],
            events[:1] + [event("finish", "12.100040", pid=1235)],
            [event("begin", "12.100003", state="(ptrval)"), events[1]],
            events[:1] + [event("finish", "12.100002")],
        ):
            with self.assertRaises(RuntimeError):
                pairs(trace(broken), 1234)
        with self.assertRaises(RuntimeError):
            pairs(trace(events).replace("2/2", "2/3"), 1234)

    def test_brackets_and_driver_checks(self):
        receipts, events = [], []
        for i in range(500):
            start = 12_000_000_000 + i * 1_000_000
            receipts.append(f"clint-validation-ioctl kind=position begin_ns={start} end_ns={start+50_000} result=0")
            stamp = lambda n: f"{n//1_000_000_000}.{n%1_000_000_000//1000:06d}"
            events.extend([event("begin", stamp(start+3000)), event("finish", stamp(start+40000))])
        session = "\n".join(receipts)
        work = "amd-validation-ready pid=1234"
        self.assertIn("driver_p50_us=37.000", summarize(session, work, trace(events), "trace", "position", 500))
        self.assertIn("evidence=ioctl-only", summarize(session, work, "", "ioctl", "position", 500))
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events[:-2]), "trace", "position", 500)
        with self.assertRaises(RuntimeError):
            summarize(session.replace("result=0", "result=-1", 1), work, trace(events), "trace", "position", 500)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events), "trace", "position", 700)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events).replace("res=0", "res=-1", 1), "trace", "position", 500)

    def test_trace_setup_uses_only_private_instance_paths(self):
        tracer = Trace(1234)
        def privileged(program, *args, **_kwargs):
            path = args[-1]
            response = ""
            if str(path).endswith("trace_clock"):
                response = "[mono] global"
            elif str(path).endswith("format"):
                response = "field:int common_pid; field:void *state; field:int res; print fmt: state=%p res=%d "
            elif str(path).endswith("filter"):
                response = "common_pid == 1234"
            return Mock(returncode=0, stdout=response)
        with patch("hardware_amd_validation.privileged", side_effect=privileged) as run:
            tracer.start()
            path = tracer.instance
            tracer.close()
            for call in run.call_args_list:
                if call.args[0] == "test":
                    continue
                target = call.args[-1]
                self.assertTrue(target == path or path in target.parents)
            self.assertTrue(any(call.kwargs.get("data") == "common_pid == 1234\n" for call in run.call_args_list))
            self.assertTrue(any(call.kwargs.get("data") == "mono\n" for call in run.call_args_list))

    def test_cleanup_uses_only_owned_trace_instance(self):
        tracer = Trace(1234)
        tracer.instance = Path("/sys/kernel/tracing/instances/clint-validation-fixture")
        with patch("hardware_amd_validation.privileged") as run:
            tracer.close()
            self.assertEqual([str(call.args[1]) for call in run.call_args_list],
                             ["/sys/kernel/tracing/instances/clint-validation-fixture/tracing_on",
                              "/sys/kernel/tracing/instances/clint-validation-fixture"])
            self.assertIsNone(tracer.instance)

    def test_comparison_rejects_mixed_evidence_or_outputs(self):
        traces = {}
        for kind, count in (("position", 708), ("resize", 720)):
            traces[kind] = [f"amd-validation-PASS mode={kind} evidence=driver expected={count} samples={count} driver_samples={count} driver_p50_us=30 driver_p95_us=40 driver_max_us=50",
                            "clint-kms head=0 connector=128 refresh_mhz=60001",
                            "drag-ready output=1920x1200" if kind == "position" else "resize-workload output=1920x1200"]
        with redirect_stdout(StringIO()) as out:
            compare(traces, False)
        self.assertIn("amd-validation-comparison-PASS", out.getvalue())
        with self.assertRaises(RuntimeError):
            compare(traces, True)
        traces["resize"][2] = "resize-workload output=1920x1080"
        with self.assertRaises(RuntimeError):
            compare(traces, False)


if __name__ == "__main__":
    unittest.main()
