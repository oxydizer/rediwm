#!/usr/bin/env python3
"""Pure checks for the physical idle harness's counter gate."""
import unittest
from hardware_idle import FIELDS, COUNTERS, parse_snapshot, delta, violations, check_transition


def sample(**values):
    result = dict.fromkeys(FIELDS, 0)
    result.update(pid=42, layout_revision=7, completed=3, queued=3, modesets=1)
    result.update(values)
    return result


class IdleGate(unittest.TestCase):
    def test_parse(self):
        original = sample(shell_updates=2, menu=1)
        wire = "ok " + " ".join(str(original[k]) for k in FIELDS)
        self.assertEqual(parse_snapshot(wire), original)
        for malformed in ("unavailable", wire + " 1", wire.replace("42", "-42")):
            with self.assertRaises(RuntimeError):
                parse_snapshot(malformed)

    def test_zero_render_allows_nonvisual_worker_events(self):
        before = sample()
        after = sample(shell_workers=4, shell_updates=4)
        changed = delta(before, after, 0)
        self.assertEqual(changed["shell_workers"], 4)
        self.assertFalse(violations(changed))

    def test_each_render_or_animation_violation_is_detected(self):
        before = sample()
        for key in ("repaints", "renders", "damaged", "publishes", "requests",
                    "attempts", "kept", "failed", "queued", "completed",
                    "modesets", "short_arms", "shell_timers", "shell_changes"):
            after = dict(before)
            after[key] += 1
            self.assertEqual(violations(delta(before, after, 0)), {key: 1})

    def test_reset_or_wrong_state_fails(self):
        before = sample()
        for after in (sample(pid=43), sample(layout_revision=8), sample(menu=1),
                      sample(queued=2)):
            with self.assertRaises(RuntimeError):
                delta(before, after, 0)

    def test_calendar_must_be_actually_presented(self):
        before = sample()
        check_transition(before, sample(menu=1, completed=4, queued=4), 1)
        for after in (sample(menu=1), sample(menu=0, completed=4),
                      sample(menu=1, completed=4, pending=1)):
            with self.assertRaises(RuntimeError):
                check_transition(before, after, 1)


if __name__ == "__main__":
    unittest.main()
