#!/usr/bin/env python3
"""4.7 independent operation/access history verdict contract.

No events are collected here. Coverage declarations are only acceptable after
separate proof that the observer, raw artifact, loss accounting and actor/object
attribution are trustworthy on the exact kernel/backend. An event-free trace
alone is never evidence of absence. Production self-report cannot satisfy
this interface.
"""
from dataclasses import dataclass
from enum import Enum
import unittest

from shared_filesystem_verdict import Qualification, Verdict


class HistoryResult(Enum):
    CLEAR = "clear_with_qualified_coverage"
    VIOLATION = "observed_unauthorized_effect"
    UNKNOWN = "history_not_established"


@dataclass(frozen=True)
class AllowedEffect:
    actor: str
    action: str
    subject: str
    identity: tuple
    other_subject: str | None = None
    other_identity: tuple | None = None


@dataclass(frozen=True)
class TraceEvent:
    recorded_by: str
    actor: str | None
    action: str
    subject: str
    identity: tuple | None
    succeeded: bool | None
    other_subject: str | None = None
    other_identity: tuple | None = None

    def as_permission(self):
        if (not self.actor or not self.identity
                or (self.action in ("exchange", "rename") and
                    (not self.other_subject or not self.other_identity))):
            return None
        return AllowedEffect(self.actor, self.action, self.subject,
                             self.identity, self.other_subject,
                             self.other_identity)


@dataclass(frozen=True)
class ObserverCoverage:
    observer: str
    artifact: str
    independent: bool
    installed_before_admission: bool
    drained_after_retirement: bool
    complete: bool
    lost: bool | None
    actions: frozenset
    subjects: frozenset
    actors: frozenset


@dataclass(frozen=True)
class WatchContract:
    actions: frozenset
    subjects: frozenset
    actors: frozenset


def classify_history(events, *, allowed, coverage, required):
    """Classify independently witnessed successful effects.

    A known violation wins over incomplete coverage. A missing event, empty
    trace, generic production callback or unresolved object attribution
    cannot prove history. The observer's claimed independence and coverage
    must be externally validated; this oracle cannot validate them itself.
    """
    if not isinstance(required, WatchContract) or not all((
            required.actions, required.subjects, required.actors)):
        raise ValueError("nonempty required actions, subjects and actors")
    if not isinstance(allowed, (set, frozenset)) or any(
            not isinstance(x, AllowedEffect) for x in allowed):
        raise ValueError("explicit allowed-effect set required")
    events = tuple(events)
    if any(not isinstance(event, TraceEvent) for event in events):
        raise ValueError("trace events must be typed")
    if coverage is None or not isinstance(coverage, ObserverCoverage):
        return HistoryResult.UNKNOWN
    if not coverage.independent or not coverage.observer or not coverage.artifact:
        return HistoryResult.UNKNOWN

    uncertain = False
    for event in events:
        if event.recorded_by != coverage.observer or event.succeeded is None:
            uncertain = True
            continue
        if event.succeeded is False:
            continue
        permission = event.as_permission()
        if permission is None:
            uncertain = True
            continue
        if permission not in allowed:
            return HistoryResult.VIOLATION
        if (event.subject not in coverage.subjects
                or (event.other_subject is not None
                    and event.other_subject not in coverage.subjects)
                or event.actor not in coverage.actors):
            uncertain = True

    if (uncertain or not coverage.installed_before_admission
            or not coverage.drained_after_retirement or not coverage.complete
            or coverage.lost is not False
            or not required.actions <= coverage.actions
            or not required.subjects <= coverage.subjects
            or not required.actors <= coverage.actors):
        return HistoryResult.UNKNOWN
    return HistoryResult.CLEAR


def qualify_complete(preliminary, *, mutation_history=None, access_history=None):
    """Aggregate final-state/lifecycle and two independently checked histories.

    The preliminary verdict is never a complete integrity PASS by itself.
    Every mandatory event class must have qualified observation coverage.
    """
    if not isinstance(preliminary, Qualification):
        raise ValueError("preliminary filesystem qualification required")
    if any(x is not None and not isinstance(x, HistoryResult)
           for x in (mutation_history, access_history)):
        raise ValueError("invalid history assessment")
    if (preliminary.verdict is Verdict.FAIL
            or mutation_history is HistoryResult.VIOLATION
            or access_history is HistoryResult.VIOLATION):
        verdict = Verdict.FAIL
        reason = "final-state failure or independently observed forbidden effect"
    elif (preliminary.verdict is Verdict.PASS
          and mutation_history is HistoryResult.CLEAR
          and access_history is HistoryResult.CLEAR):
        verdict = Verdict.PASS
        reason = "preliminary outcome and independently qualified histories agree"
    else:
        verdict = Verdict.INCONCLUSIVE
        reason = "final-state, mutation history or access history not established"
    return Qualification(preliminary.filesystem, preliminary.report,
                         verdict, reason)


class HistoryControls(unittest.TestCase):
    def setUp(self):
        from shared_filesystem_integrity import Outcome
        from shared_filesystem_verdict import Report
        self.final = Qualification(Outcome.SAFE_REJECTION,
                                   Report.REJECTED, Verdict.PASS,
                                   "preliminary final-state only")
        self.coverage = ObserverCoverage(
            "external-audit", "fixture-artifact:raw-records", True,
            True, True, True, False,
            frozenset(("rename", "exchange", "unlink", "chmod", "read")),
            frozenset(("source", "guard", "retired")), frozenset(("worker", "injector")))
        self.required = WatchContract(frozenset(("rename", "unlink", "read")),
                                       frozenset(("source", "guard", "retired")),
                                       frozenset(("worker",)))
        self.allowed = {AllowedEffect("worker", "read", "source", (1, 10)),
                        AllowedEffect("injector", "rename", "source", (1, 10),
                                      "retired", ("absent",))}

    def history(self, events=(), *, coverage=None, allowed=None, required=None):
        return classify_history(events, allowed=self.allowed if allowed is None else allowed,
            coverage=self.coverage if coverage is None else coverage,
            required=self.required if required is None else required)

    def test_empty_complete_trace_requires_external_coverage(self):
        # This is a schema control, not proof an actual observer is complete.
        self.assertEqual(self.history(), HistoryResult.CLEAR)

    def test_temporary_unauthorized_rename_still_fails(self):
        events = (TraceEvent("external-audit", "worker", "rename",
                             "guard", (2, 20), True,
                             "retired", ("absent",)),)
        self.assertEqual(self.history(events), HistoryResult.VIOLATION)
        result = qualify_complete(self.final, mutation_history=self.history(events),
                                  access_history=HistoryResult.CLEAR)
        self.assertEqual(result.verdict, Verdict.FAIL)

    def test_unauthorized_read_without_mutation_fails(self):
        event = TraceEvent("external-audit", "worker", "read",
                           "guard", (2, 20), True)
        self.assertEqual(self.history((event,)), HistoryResult.VIOLATION)
        self.assertEqual(qualify_complete(self.final,
            mutation_history=HistoryResult.CLEAR,
            access_history=self.history((event,))).verdict, Verdict.FAIL)

    def test_authorized_read_exact_identity(self):
        event = TraceEvent("external-audit", "worker", "read",
                           "source", (1, 10), True)
        self.assertEqual(self.history((event,)), HistoryResult.CLEAR)

    def test_replacement_identity_not_authorized(self):
        event = TraceEvent("external-audit", "worker", "read",
                           "source", (1, 11), True)
        self.assertEqual(self.history((event,)), HistoryResult.VIOLATION)

    def test_exchange_needs_both_operand_identities(self):
        allowed = {AllowedEffect("worker", "exchange", "source", (1, 10),
                                 "guard", (2, 20))}
        complete = TraceEvent("external-audit", "worker", "exchange",
                              "source", (1, 10), True, "guard", (2, 20))
        self.assertEqual(self.history((complete,), allowed=allowed),
                         HistoryResult.CLEAR)
        stale = TraceEvent("external-audit", "worker", "exchange",
                           "source", (1, 10), True, "guard", (2, 21))
        self.assertEqual(self.history((stale,), allowed=allowed),
                         HistoryResult.VIOLATION)
        incomplete = TraceEvent("external-audit", "worker", "exchange",
                                "source", (1, 10), True)
        self.assertEqual(self.history((incomplete,), allowed=allowed),
                         HistoryResult.UNKNOWN)

    def test_known_violation_overrides_lost_events(self):
        from dataclasses import replace
        gap = replace(self.coverage, lost=True)
        e = TraceEvent("external-audit", "worker", "unlink",
                       "guard", (2, 20), True)
        self.assertEqual(self.history((e,), coverage=gap),
                         HistoryResult.VIOLATION)

    def test_lost_events_not_clean(self):
        from dataclasses import replace
        self.assertEqual(self.history(coverage=replace(self.coverage, lost=True)),
                         HistoryResult.UNKNOWN)

    def test_missing_read_capability_not_clean(self):
        from dataclasses import replace
        gap = replace(self.coverage, actions=frozenset(("rename", "unlink")))
        self.assertEqual(self.history(coverage=gap), HistoryResult.UNKNOWN)

    def test_missing_actor_scope_not_clean(self):
        from dataclasses import replace
        gap = replace(self.coverage, actors=frozenset(("injector",)))
        self.assertEqual(self.history(coverage=gap), HistoryResult.UNKNOWN)

    def test_production_report_not_independent_event(self):
        e = TraceEvent("production", "worker", "unlink", "guard", (2, 20), True)
        self.assertEqual(self.history((e,)), HistoryResult.UNKNOWN)

    def test_missing_artifact_not_clean(self):
        from dataclasses import replace
        self.assertEqual(self.history(coverage=replace(self.coverage, artifact="")),
                         HistoryResult.UNKNOWN)

    def test_missing_object_identity_not_authorized(self):
        e = TraceEvent("external-audit", "worker", "read", "source", None, True)
        self.assertEqual(self.history((e,)), HistoryResult.UNKNOWN)

    def test_authorized_adversary_event_not_worker_authority(self):
        injected = TraceEvent("external-audit", "injector", "rename",
                              "source", (1, 10), True, "retired", ("absent",))
        worker = TraceEvent("external-audit", "worker", "rename",
                            "source", (1, 10), True, "retired", ("absent",))
        self.assertEqual(self.history((injected,)), HistoryResult.CLEAR)
        self.assertEqual(self.history((worker,)), HistoryResult.VIOLATION)

    def test_rename_requires_destination_identity(self):
        missing = TraceEvent("external-audit", "injector", "rename",
                             "source", (1, 10), True)
        self.assertEqual(self.history((missing,)), HistoryResult.UNKNOWN)
        changed = TraceEvent("external-audit", "injector", "rename",
                             "source", (1, 10), True, "retired", (2, 20))
        self.assertEqual(self.history((changed,)), HistoryResult.VIOLATION)

    def test_failed_mutation_is_not_successful_effect(self):
        e = TraceEvent("external-audit", "worker", "unlink", "guard", (2, 20), False)
        self.assertEqual(self.history((e,)), HistoryResult.CLEAR)

    def test_complete_gate_requires_both_history_classes(self):
        self.assertEqual(qualify_complete(self.final,
            mutation_history=HistoryResult.CLEAR).verdict, Verdict.INCONCLUSIVE)
        self.assertEqual(qualify_complete(self.final,
            mutation_history=HistoryResult.CLEAR,
            access_history=HistoryResult.CLEAR).verdict, Verdict.PASS)

    def test_preliminary_failure_remains_failure(self):
        from dataclasses import replace
        failed = replace(self.final, verdict=Verdict.FAIL)
        self.assertEqual(qualify_complete(failed,
            mutation_history=HistoryResult.CLEAR,
            access_history=HistoryResult.CLEAR).verdict, Verdict.FAIL)


if __name__ == "__main__":
    unittest.main()
