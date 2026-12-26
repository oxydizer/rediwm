#!/usr/bin/env python3
import unittest
from contextlib import redirect_stdout
from io import StringIO
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch
from pathlib import Path

from hardware_amd_validation import Check, Trace, pairs, replay_directory, summarize
from hardware_amd_validation_compare import compare, compare_padded


def trace(events):
    return f"# entries-in-buffer/entries-written: {len(events)}/{len(events)}   #P: 4\n" + "\n".join(events)


def event(kind, time, state="0000000000123456", pid=1234, result=0, legacy=0, async_update=0, allow_modeset=0):
    detail = (f"state={state} allow_modeset={allow_modeset} legacy_cursor_update={legacy} async_update={async_update}"
              if kind == "begin" else f"state={state} res={result} async_update={async_update} allow_modeset={allow_modeset}")
    return f"rediwm-native-{pid} [002] .... {time}: amdgpu_dm_atomic_check_{kind}: {detail}"


class Validation(unittest.TestCase):
    def test_pairs_match_hash_and_pid_not_adjacent_events(self):
        events = [event("begin", "12.100003"), event("finish", "12.100040")]
        self.assertEqual(pairs(trace(events), 1234), ([Check(12100003000, 12100040000, 0, True)], 0))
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
        # Linux v7.3.11 can return successfully on legacy cursor updates
        # without emitting a finish tracepoint. The two missing receipts
        # here are outside measure and do not replace any selected check.
        outside = events + [event("begin", "12.501000", legacy=1, allow_modeset=1),
                            event("begin", "12.501500", legacy=1, allow_modeset=1),
                            event("begin", "12.502000", state="abcdef"),
                            event("finish", "12.502030", state="abcdef")]
        replay = summarize(session, work, trace(outside), "trace", "position", 500)
        self.assertIn("outside_legacy_unpaired=2", replay)
        self.assertIn("driver_samples=500", replay)
        self.assertIn("driver_p50_us=37.000", replay)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events + [event("begin", "12.501000")]), "trace", "position", 500)
        # A missing legacy check in even one measured ioctl must fail.
        inside = [event("begin", "12.000002", legacy=1)] + events
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(inside), "trace", "position", 500)
        # Even a paired legacy or async check must not qualify a real
        # non-ALLOW_MODESET position/resize atomic ioctl.
        wrong_class = [event("begin", "12.000003", legacy=1), events[1]] + events[2:]
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(wrong_class), "trace", "position", 500)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(outside).replace("1004/1004", "1004/1005"), "trace", "position", 500)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events[:-2]), "trace", "position", 500)
        with self.assertRaises(RuntimeError):
            summarize(session.replace("result=0", "result=-1", 1), work, trace(events), "trace", "position", 500)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events), "trace", "position", 700)
        with self.assertRaises(RuntimeError):
            summarize(session, work, trace(events).replace("res=0", "res=-1", 1), "trace", "position", 500)

    def test_plane_dimensions_classified_and_grouped_by_actual_ioctl(self):
        receipts, events = [], []
        for i in range(500):
            start = 12_000_000_000 + i * 1_000_000
            klass = int(i < 3)
            receipts.append(f"clint-validation-ioctl kind=resize begin_ns={start} end_ns={start+50_000} result=0 plane_changed={klass}")
            stamp = lambda n: f"{n//1_000_000_000}.{n%1_000_000_000//1000:06d}"
            events.extend([event("begin", stamp(start+3000)), event("finish", stamp(start+40000))])
        session = "\n".join(receipts)
        result = summarize(session, "amd-validation-ready pid=1234", trace(events), "trace", "resize", 500)
        self.assertIn("plane_changed_samples=3 plane_same_samples=497", result)
        self.assertIn("driver_same_p50_us=37.000", result)
        self.assertIn("driver_changed_p50_us=37.000", result)
        with self.assertRaises(RuntimeError):
            summarize(session.replace(" plane_changed=1", "", 1), "amd-validation-ready pid=1234", trace(events), "trace", "resize", 500)

    def test_padded_compare_requires_same_bucket_and_matching_plane_counts(self):
        traces = {}
        for kind, changed, same in (("capacity", 720, 0), ("padded", 3, 717)):
            traces[kind] = [f"amd-validation-PASS mode=resize evidence=driver expected=720 samples=720 driver_samples=720 driver_p50_us=30 driver_p95_us=40 driver_max_us=50 driver_same_p50_us=5 driver_same_p95_us=7 driver_same_max_us=8 plane_changed_samples={changed} plane_same_samples={same}",
                            "clint-kms head=0 connector=128 refresh_mhz=60001",
                            "resize-workload output=1920x1200",
                            "resize-compositor-cpu_s=0.2 elapsed_s=12.2",
                            "resize-client-metrics requests=720 matched=720 unmatched=0 unmatched_client=0",
                            f"resize-padded-PASS mode={kind} plane_changed={changed} plane_same={same} proof_us=30"]
        with redirect_stdout(StringIO()) as out:
            compare_padded(traces, False)
        self.assertIn("amd-padded-comparison-PASS", out.getvalue())
        traces["padded"][-1] = traces["padded"][-1].replace("plane_changed=3", "plane_changed=4")
        with self.assertRaises(RuntimeError):
            compare_padded(traces, False)

    def test_replay_archive_uses_original_workload_with_no_privileged_calls(self):
        receipts, events = [], []
        for i in range(708):
            start = 12_000_000_000 + i * 1_000_000
            receipts.append(f"clint-validation-ioctl kind=position begin_ns={start} end_ns={start+50_000} result=0")
            stamp = lambda n: f"{n//1_000_000_000}.{n%1_000_000_000//1000:06d}"
            events.extend([event("begin", stamp(start+3000)), event("finish", stamp(start+40000))])
        events.extend([event("begin", "13.002000", legacy=1), event("begin", "13.003000", legacy=1)])
        receipts.append("clint-live-overlay summary entered=1 frames=710 exited=1 rejected=0 completed=710 restored=1 repainted=2 reused=708 reused_completed=708 reuse_rejected=0 readbacks=1 readback_failed=0")
        with TemporaryDirectory() as directory, patch("hardware_amd_validation.privileged") as run:
            root = Path(directory)
            (root / "state/rediwm-native").mkdir(parents=True)
            (root / "state/rediwm-native/session.log").write_text("\n".join(receipts))
            (root / "hardware.log").write_text("Workload: overlay-drag-reuse\n")
            (root / "workload.log").write_text("amd-validation-ready pid=1234\ndrag-PASS: fixed move phases and clean releases\n")
            (root / "amd-validation.trace").write_text(trace(events))
            replay = replay_directory(root, "position")
            self.assertIn("driver_samples=708", replay)
            self.assertIn("outside_legacy_unpaired=2", replay)
            with self.assertRaises(RuntimeError):
                replay_directory(root, "resize")
            run.assert_not_called()

    def test_trace_setup_uses_only_private_instance_paths(self):
        tracer = Trace(1234)
        def privileged(program, *args, **_kwargs):
            path = args[-1]
            response = ""
            if str(path).endswith("trace_clock"):
                response = "[mono] global"
            elif str(path).endswith("format"):
                response = ("field:int common_pid; field:void *state; field:int res; field:bool async_update; "
                            "field:bool allow_modeset; field:bool legacy_cursor_update; "
                            "print fmt: state=%p res=%d async_update=%d allow_modeset=%d legacy_cursor_update=%d ")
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
