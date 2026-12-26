#!/usr/bin/env python3
"""Executable acceptance oracle for a future axis-only adapter.

This does not import or execute libtouchpadphysics, libinput, Wayland or
Clint. It specifies event ownership and lifecycle invariants, not physics
or production behavior. No device, display or external library is opened.
"""
from dataclasses import dataclass
import math
import unittest


@dataclass(frozen=True)
class Lease:
    device: int
    device_epoch: int
    seat_epoch: int
    focus_epoch: int
    sequence: int


class ScrollContract:
    """An intentionally minimal model of the proposed seam.

    The hypothetical library only observes admitted axis deltas and returns
    coast samples. It cannot emit pointer/buttons/gestures. In the first
    experiment only a target with exclusive kinetic ownership is eligible.
    """
    def __init__(self, opted_in=False, adapter=False):
        self.opted_in = opted_in
        self.adapter = adapter
        self.seat_epoch = 1
        self.focus_epoch = 1
        self.device_epoch = {}
        self.live_devices = set()
        self.seat_active = True
        self.coast_deadline_ms = None
        self.last_tick_ms = None
        self.sequence = 0
        self.active = None
        self.axes = set()
        self.physical_axes = set()
        self.coasting = False
        self.draining = {}
        self.ordinary_axes = {}
        self.events = []
        self.adapter_samples = []

    def add(self, device):
        if device in self.live_devices:
            return
        self.device_epoch[device] = self.device_epoch.get(device, 0) + 1
        self.live_devices.add(device)

    def ordinary(self, device, family, payload):
        # Relative motion (including unaccelerated delta), button, wheel,
        # continuous scroll, touchscreen and gestures never enter the adapter.
        if self.seat_active and device in self.live_devices:
            self.events.append(("libinput", device, family, payload))

    def finger(self, device, deltas, *, ends=(), admitted=True, physical_pad=True,
               exclusive_target=False, now_ms=0):
        """Admitted axis data and explicit end markers from the source.

        Zero delta without an end is just data; source protocol conversion
        is outside this oracle. The test clock is monotonic milliseconds.
        """
        if not self.seat_active or device not in self.live_devices:
            return
        if not admitted:
            if self.active is not None and self.active.device == device:
                self.cancel()
            # No data or end from a suppressed frame is admitted.
            return
        if device in self.draining:
            # On cancellation mid-stream, retire this gesture. Do not
            # resume forwarding a tail after issuing cancellation stops.
            pending = self.draining[device]
            pending.update(axis for axis, value in deltas.items() if value != 0)
            pending.difference_update(ends)
            if not pending:
                del self.draining[device]
            return
        eligible = (self.opted_in and self.adapter and physical_pad and
                    exclusive_target and device not in self.ordinary_axes)
        if self.active is not None and (self.active.device != device or not eligible):
            previous = self.active.device
            self.cancel()
            if previous == device and device in self.draining:
                return self.finger(device, deltas, ends=ends, admitted=admitted,
                                   physical_pad=physical_pad, exclusive_target=exclusive_target,
                                   now_ms=now_ms)
        if not eligible:
            if deltas:
                self.ordinary(device, "finger", deltas)
            if ends:
                self.ordinary(device, "finger_end", tuple(ends))
            # First admitted nonzero sample selects ordinary ownership for
            # the whole gesture, even if config/target later enables adapter.
            held = self.ordinary_axes.get(device, set())
            held.update(axis for axis, value in deltas.items() if value != 0)
            held.difference_update(ends)
            if held:
                self.ordinary_axes[device] = held
            else:
                self.ordinary_axes.pop(device, None)
            return
        nonzero = {axis for axis, value in deltas.items() if value != 0}
        if self.coasting:
            # Duplicate end or zero data during coast is not a fresh gesture.
            if not nonzero:
                return
            self.cancel()
        if self.active is None:
            if not nonzero:
                # No owned gesture: no phantom terminal or demand.
                return
            self.sequence += 1
            self.active = Lease(device, self.device_epoch[device],
                                self.seat_epoch, self.focus_epoch, self.sequence)
        self.axes.update(nonzero)
        self.physical_axes.update(nonzero)
        self.physical_axes.difference_update(ends)
        # Active samples are dispatched once and observed by the adapter,
        # not delayed until a frame; no active echo from the library allowed.
        if nonzero:
            self.events.append(("active", self.active,
                                {axis: deltas[axis] for axis in nonzero}))
        self.adapter_samples.append((self.active, dict(deltas), tuple(ends)))
        if not self.physical_axes:
            self.coasting = True
            # Test-only hard bound, not upstream decay tuning.
            self.coast_deadline_ms = now_ms + 10000
            self.last_tick_ms = now_ms

    def coast(self, lease, deltas, *, ends=(), now_ms=0):
        if not self.coasting or lease != self.active:
            return
        if (now_ms < self.last_tick_ms or now_ms >= self.coast_deadline_ms or
                any(axis not in self.axes or not math.isfinite(value)
                    for axis, value in deltas.items()) or
                any(axis not in self.axes for axis in ends) or
                len(set(ends)) != len(ends) or (not deltas and not ends)):
            self.cancel()
            return
        self.last_tick_ms = now_ms
        nonzero = {axis: value for axis, value in deltas.items() if value != 0}
        if nonzero:
            self.events.append(("coast", lease, nonzero))
        # Process final samples before their explicit terminal marks.
        for axis in ends:
            self.events.append(("stop", lease, axis))
            self.axes.remove(axis)
        if not self.axes:
            self.cancel()

    def expire(self, now_ms):
        # Independent host deadline; a silent backend cannot retain demand.
        if self.coasting and now_ms >= self.coast_deadline_ms:
            self.cancel()

    def demand(self):
        return self.coasting

    def cancel(self):
        if self.active is not None:
            if self.physical_axes:
                self.draining[self.active.device] = set(self.physical_axes)
            for axis in sorted(self.axes):
                self.events.append(("stop", self.active, axis))
        self.active = None
        self.axes.clear()
        self.physical_axes.clear()
        self.coasting = False
        self.coast_deadline_ms = None
        self.last_tick_ms = None

    def focus_change(self):
        # Stops travel to the old focus while it is still valid.
        self.cancel()
        self.focus_epoch += 1

    def seat_pause(self):
        self.cancel()
        self.seat_active = False
        self.seat_epoch += 1
        self.draining.clear()
        self.ordinary_axes.clear()

    def seat_resume(self):
        self.seat_active = True

    def device_removed(self, device):
        if self.active is not None and self.active.device == device:
            self.cancel()
        self.draining.pop(device, None)
        self.ordinary_axes.pop(device, None)
        self.live_devices.discard(device)
        self.device_epoch[device] = self.device_epoch.get(device, 0) + 1

    def backend_lost(self):
        self.cancel()
        self.adapter = False


class ContractTests(unittest.TestCase):
    def setup_model(self, enabled=True, available=True):
        model = ScrollContract(enabled, available)
        model.add(7)
        return model

    def begin(self, model, device=7):
        model.finger(device, {"v": 4, "h": 2}, exclusive_target=True)
        return model.active

    def fling(self, model):
        lease = self.begin(model)
        model.finger(7, {}, ends=("v", "h"), exclusive_target=True)
        self.assertTrue(model.coasting)
        return lease

    def test_default_and_missing_backend_preserve_libinput(self):
        for enabled, available in ((False, True), (True, False), (False, False)):
            model = self.setup_model(enabled, available)
            self.begin(model)
            self.assertEqual(model.events, [("libinput", 7, "finger", {"v": 4, "h": 2})])
            self.assertEqual(model.adapter_samples, [])

    def test_unknown_client_or_nonphysical_device_never_coasts(self):
        model = self.setup_model()
        model.finger(7, {"v": 2}, exclusive_target=False)
        model.finger(7, {"v": 3}, physical_pad=False, exclusive_target=True)
        self.assertEqual([event[0] for event in model.events], ["libinput", "libinput"])

    def test_immediate_nonaxis_routes_unchanged(self):
        model = self.setup_model()
        payloads = (("motion", (2.5, -1.0, 3.0, -2.0)), ("button", (272, True)),
                    ("button", (272, False)), ("wheel", (120, 1)),
                    ("continuous", (0, 2)), ("gesture", "swipe"), ("touch", (5, 3)))
        for family, payload in payloads:
            model.ordinary(7, family, payload)
        self.assertEqual(model.events, [("libinput", 7, f, p) for f, p in payloads])
        self.assertEqual(model.adapter_samples, [])

    def test_dwt_no_axis_admission(self):
        model = self.setup_model()
        model.finger(7, {"v": 3}, admitted=False, exclusive_target=True)
        self.assertEqual(model.events, [])
        self.assertEqual(model.adapter_samples, [])

    def test_active_one_delivery_no_early_coast(self):
        model = self.setup_model()
        lease = self.begin(model)
        model.coast(lease, {"v": 1})
        self.assertEqual(len(model.events), 1)
        self.assertEqual(len(model.adapter_samples), 1)

    def test_focus_stops_old_lease_before_change(self):
        model = self.setup_model()
        old = self.fling(model)
        model.coast(old, {"v": 1})
        model.focus_change()
        model.coast(old, {"v": 2})
        self.assertEqual(model.events[-2:], [("stop", old, "h"), ("stop", old, "v")])
        new = self.fling(model)
        self.assertNotEqual(old, new)
        model.coast(old, {"v": 1})
        self.assertNotEqual(model.events[-1][0], "coast")

    def test_modifier_reset_lock_and_unmap_retire_once(self):
        for _cause in ("Ctrl", "Alt", "Super", "lock", "unmap", "reset"):
            model = self.setup_model()
            old = self.fling(model)
            model.cancel()
            model.cancel()
            model.coast(old, {"v": 1})
            self.assertEqual(model.events[-2:], [("stop", old, "h"), ("stop", old, "v")])
            self.assertEqual(len(model.events), 3)

    def test_seat_pause_and_device_replacement_fence_stale_tick(self):
        model = self.setup_model()
        old = self.fling(model)
        model.seat_pause()
        model.device_removed(7)
        model.add(7)
        model.seat_resume()
        new = self.fling(model)
        self.assertNotEqual(old, new)
        model.coast(old, {"v": 5})
        self.assertEqual(model.events[-1][0], "active")

    def test_ordinary_gesture_cannot_change_owner_midstream(self):
        model = self.setup_model(enabled=False)
        model.finger(7, {"v": 3, "h": 2}, exclusive_target=True)
        model.opted_in = True
        model.finger(7, {"v": 2}, exclusive_target=True)
        model.finger(7, {}, ends=("v",), exclusive_target=True)
        model.finger(7, {"h": 3}, exclusive_target=True)
        model.finger(7, {}, ends=("h",), exclusive_target=True)
        self.assertTrue(all(e[0] == "libinput" for e in model.events))
        self.assertEqual(model.adapter_samples, [])
        self.assertIsNotNone(self.begin(model))

    def test_adapter_dwt_suppression_retires_active_lease(self):
        model = self.setup_model()
        old = self.begin(model)
        model.finger(7, {"v": 1}, admitted=False, exclusive_target=True)
        self.assertEqual(model.events[-2:], [("stop", old, "h"), ("stop", old, "v")])
        model.coast(old, {"h": 5})
        model.finger(7, {"v": 1}, exclusive_target=True)
        self.assertIsNone(model.active)
        model.finger(7, {}, ends=("v", "h"), exclusive_target=True)
        self.assertNotEqual(old, self.begin(model))

    def test_removed_device_blocks_until_explicit_replacement(self):
        model = self.setup_model()
        old = self.fling(model)
        model.device_removed(7)
        before = list(model.events)
        self.begin(model)
        model.ordinary(7, "motion", (1, 2))
        model.coast(old, {"v": 1})
        self.assertEqual(model.events, before)
        self.assertIsNone(model.active)
        model.add(7)
        new = self.fling(model)
        self.assertNotEqual(old.device_epoch, new.device_epoch)

    def test_paused_seat_blocks_until_explicit_resume(self):
        model = self.setup_model()
        old = self.fling(model)
        model.seat_pause()
        before = list(model.events)
        self.begin(model)
        model.ordinary(7, "motion", (1, 2))
        model.coast(old, {"v": 1})
        self.assertEqual(model.events, before)
        self.assertIsNone(model.active)
        model.seat_resume()
        new = self.fling(model)
        self.assertNotEqual(old.seat_epoch, new.seat_epoch)

    def test_natural_completion_independent_axis_stops_once(self):
        model = self.setup_model()
        old = self.begin(model)
        model.finger(7, {"v": 0, "h": 0}, exclusive_target=True)
        self.assertFalse(model.demand())
        model.finger(7, {}, ends=("v",), exclusive_target=True)
        self.assertFalse(model.demand())
        model.finger(7, {}, ends=("h",), exclusive_target=True, now_ms=100)
        self.assertTrue(model.demand())
        model.coast(old, {"v": 1}, ends=("v",), now_ms=101)
        self.assertTrue(model.demand())
        model.coast(old, {"h": 1}, ends=("h",), now_ms=102)
        self.assertFalse(model.demand())
        before = list(model.events)
        model.coast(old, {"h": 1}, now_ms=103)
        model.coast(old, {}, ends=("h",), now_ms=104)
        model.expire(10100)
        self.assertEqual(model.events, before)
        self.assertEqual([e for e in before if e[0] == "stop"],
                         [("stop", old, "v"), ("stop", old, "h")])

    def test_bounded_coast_expires_without_backend_callback(self):
        model = self.setup_model()
        old = self.fling(model)
        model.expire(9999)
        self.assertTrue(model.demand())
        model.expire(10000)
        self.assertFalse(model.demand())
        before = list(model.events)
        model.coast(old, {"v": 1}, now_ms=10001)
        self.assertEqual(model.events, before)
        self.assertEqual(before[-2:], [("stop", old, "h"), ("stop", old, "v")])

    def test_new_device_retires_previous_fling(self):
        model = self.setup_model()
        old = self.fling(model)
        model.add(8)
        new = self.begin(model, 8)
        self.assertEqual(model.events[-3:-1], [("stop", old, "h"), ("stop", old, "v")])
        self.assertNotEqual(old, new)

    def test_backend_failure_does_not_forward_partial_tail(self):
        model = self.setup_model()
        old = self.begin(model)
        model.backend_lost()
        model.finger(7, {"v": 4}, exclusive_target=True)
        model.finger(7, {}, ends=("v",), exclusive_target=True)
        model.finger(7, {}, ends=("h",), exclusive_target=True)
        self.assertEqual(model.events[-2:], [("stop", old, "h"), ("stop", old, "v")])
        model.finger(7, {"v": 6}, exclusive_target=True)
        self.assertEqual(model.events[-1], ("libinput", 7, "finger", {"v": 6}))

    def test_capability_loss_midgesture_does_not_duplicate_tail(self):
        model = self.setup_model()
        old = self.begin(model)
        model.finger(7, {"v": 3}, exclusive_target=False)
        model.finger(7, {}, ends=("v", "h"), exclusive_target=False)
        self.assertEqual(model.events[-2:], [("stop", old, "h"), ("stop", old, "v")])
        model.finger(7, {"v": 2}, exclusive_target=False)
        self.assertEqual(model.events[-1], ("libinput", 7, "finger", {"v": 2}))

    def test_independent_axis_stops_and_focus_tail(self):
        model = self.setup_model()
        old = self.begin(model)
        model.finger(7, {}, ends=("v",), exclusive_target=True)
        self.assertFalse(model.coasting)
        model.coast(old, {"h": 1})
        model.focus_change()
        model.finger(7, {"h": 3}, exclusive_target=True)
        self.assertIsNone(model.active)
        model.finger(7, {}, ends=("h",), exclusive_target=True)
        new = self.begin(model)
        self.assertNotEqual(old, new)

    def test_bad_coast_sample_fails_closed(self):
        for sample in ({"v": float("nan")}, {"v": float("inf")}, {"unknown": 1}, {}):
            model = self.setup_model()
            old = self.fling(model)
            model.coast(old, sample)
            self.assertEqual(model.events[-2:], [("stop", old, "h"), ("stop", old, "v")])
            self.assertFalse(model.coasting)

    def test_no_input_or_coast_means_no_adapter_demand(self):
        model = self.setup_model()
        self.assertIsNone(model.active)
        old = self.fling(model)
        model.cancel()
        model.coast(old, {"v": 1})
        self.assertIsNone(model.active)
        self.assertFalse(model.coasting)


if __name__ == "__main__":
    unittest.main(verbosity=2)
