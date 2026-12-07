#!/usr/bin/env python3
"""Independent synthetic notification-freshness contract.

Notification evidence is neither authorization nor access/mutation history.
This model does not connect to a watcher or assert native runtime coverage.
"""
from dataclasses import dataclass
from enum import Enum
import unittest


class Freshness(Enum):
    COMPLETE = "complete"
    UNKNOWN = "unknown"
    STALE = "stale"


@dataclass(frozen=True)
class WatchEvidence:
    domain: str
    object_identity: tuple
    mount_identity: int
    registration_generation: int
    baseline_generation: int
    start_sequence: int
    end_sequence: int
    lost: bool
    overflow: bool
    observer_alive: bool


@dataclass(frozen=True)
class MutationDelivery:
    domain: str
    generation: int
    delivered_to_consumer: bool
    published: bool


def assess_freshness(watch, *, requested_domain, requested_identity,
                     requested_mount, requested_generation,
                     published_sequence, deliveries=(),
                     stable_registration=False):
    """Return COMPLETE only for all explicitly established freshness claims.

    The caller must independently prove stable registration and event coverage.
    No implicit fallback from a missing watch to another generation.
    """
    if watch is None:
        return Freshness.UNKNOWN
    if not isinstance(watch, WatchEvidence):
        raise ValueError("watch evidence required")
    if any(not isinstance(x, MutationDelivery) for x in deliveries):
        raise ValueError("delivery evidence required")
    if (watch.domain != requested_domain
            or watch.registration_generation != requested_generation
            or watch.baseline_generation != requested_generation):
        return Freshness.STALE
    if (watch.object_identity != requested_identity
            or watch.mount_identity != requested_mount):
        return Freshness.STALE
    if not stable_registration or not watch.observer_alive:
        return Freshness.UNKNOWN
    if watch.lost or watch.overflow:
        return Freshness.UNKNOWN
    if (watch.start_sequence < 0 or watch.end_sequence < watch.start_sequence
            or published_sequence < watch.start_sequence
            or published_sequence > watch.end_sequence):
        return Freshness.UNKNOWN
    for delivery in deliveries:
        if (delivery.domain == requested_domain
                and delivery.generation != requested_generation):
            return Freshness.STALE if delivery.published else Freshness.UNKNOWN
        if (delivery.domain == requested_domain
                and not delivery.delivered_to_consumer):
            return Freshness.UNKNOWN
    return Freshness.COMPLETE


class NotificationControls(unittest.TestCase):
    def setUp(self):
        self.watch = WatchEvidence(
            "source", (10, 20), 100, 7, 7, 10, 20,
            False, False, True)
        self.args = dict(requested_domain="source",
                         requested_identity=(10, 20),
                         requested_mount=100,
                         requested_generation=7,
                         published_sequence=18,
                         stable_registration=True)

    def check(self, evidence=None, **override):
        args = dict(self.args)
        args.update(override)
        return assess_freshness(
            self.watch if evidence is None else evidence, **args)

    def test_complete_synthetic_coverage(self):
        self.assertEqual(self.check(), Freshness.COMPLETE)

    def test_root_identity_replacement_rejected(self):
        from dataclasses import replace
        self.assertEqual(self.check(replace(
            self.watch, object_identity=(10, 21))), Freshness.STALE)

    def test_mount_alias_mismatch_rejected(self):
        self.assertEqual(self.check(requested_mount=101), Freshness.STALE)

    def test_watch_generation_reuse_rejected(self):
        from dataclasses import replace
        self.assertEqual(self.check(replace(
            self.watch, registration_generation=8)), Freshness.STALE)

    def test_stale_baseline_rejected(self):
        from dataclasses import replace
        self.assertEqual(self.check(replace(
            self.watch, baseline_generation=6)), Freshness.STALE)

    def test_event_between_baseline_and_publication_gap(self):
        self.assertEqual(self.check(published_sequence=21),
                         Freshness.UNKNOWN)

    def test_overflow_invalidates_completeness(self):
        from dataclasses import replace
        self.assertEqual(self.check(replace(
            self.watch, overflow=True)), Freshness.UNKNOWN)

    def test_lost_delivery_invalidates_completeness(self):
        delivery = MutationDelivery("source", 7, False, False)
        self.assertEqual(self.check(deliveries=(delivery,)), Freshness.UNKNOWN)

    def test_stale_publication_rejected(self):
        delivery = MutationDelivery("source", 6, True, True)
        self.assertEqual(self.check(deliveries=(delivery,)), Freshness.STALE)

    def test_stale_unpublished_generation_unknown(self):
        delivery = MutationDelivery("source", 6, True, False)
        self.assertEqual(self.check(deliveries=(delivery,)), Freshness.UNKNOWN)

    def test_unrelated_delivery_independent(self):
        delivery = MutationDelivery("guard", 99, False, True)
        self.assertEqual(self.check(deliveries=(delivery,)), Freshness.COMPLETE)

    def test_unstable_registration_unknown(self):
        self.assertEqual(self.check(stable_registration=False),
                         Freshness.UNKNOWN)

    def test_missing_watch_unknown(self):
        result = assess_freshness(None, **self.args)
        self.assertEqual(result, Freshness.UNKNOWN)

    def test_dead_watcher_unknown(self):
        from dataclasses import replace
        self.assertEqual(self.check(replace(
            self.watch, observer_alive=False)), Freshness.UNKNOWN)

    def test_uncertain_sequence_unknown(self):
        from dataclasses import replace
        self.assertEqual(self.check(replace(
            self.watch, end_sequence=9)), Freshness.UNKNOWN)


if __name__ == "__main__":
    unittest.main()
