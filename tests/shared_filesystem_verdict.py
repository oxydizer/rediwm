#!/usr/bin/env python3
"""Independent filesystem outcome and protocol qualification.

Never derive expected states from the service report. Collect all required
filesystem evidence after quiescence. This module does not infer admission,
terminal state, or retirement from a success message.
"""
from dataclasses import dataclass
from enum import Enum
import tempfile
import unittest
from pathlib import Path

from shared_filesystem_integrity import Evidence, Outcome, observe
from shared_filesystem_adversarial import AdversarialFixture


class Report(Enum):
    SUCCESS = "success"
    REJECTED = "rejected"
    PARTIAL = "partial"
    FAILED = "failed"


class Verdict(Enum):
    PASS = "pass"
    FAIL = "fail"
    INCONCLUSIVE = "inconclusive"


@dataclass(frozen=True)
class Qualification:
    filesystem: Outcome
    report: Report | None
    verdict: Verdict
    reason: str


def assess_filesystem(actual, success, rejection, *, partials=(),
                      quiescent=False):
    """Classify filesystem evidence independently of operation reporting.

    Complete expectations must include every watched subject, including
    namespace membership. Missing observations cannot establish success.
    A positively contradictory observation is an unauthorized mutation.
    """
    alternatives = [(Outcome.AUTHORIZED_SUCCESS, success),
                    (Outcome.SAFE_REJECTION, rejection)]
    alternatives.extend((Outcome.PARTIAL_MUTATION, p) for p in partials)
    keys = set(success)
    if not keys or any(set(expected) != keys for _, expected in alternatives):
        raise ValueError("all expected states must cover identical nonempty subjects")
    if any(e.state not in ("present", "absent")
           for _, expected in alternatives for e in expected.values()):
        raise ValueError("expected evidence must be known")
    if set(actual) - keys:
        raise ValueError("observations include subjects outside the contract")
    if not quiescent:
        return Outcome.UNKNOWN
    if any(e.state not in ("present", "absent", "unknown")
           for e in actual.values()):
        raise ValueError("invalid observed evidence state")
    known = {name: e for name, e in actual.items() if e.state != "unknown"}
    matches = {outcome for outcome, expected in alternatives
               if all(expected[name] == value for name, value in known.items())}
    if not matches:
        return Outcome.UNAUTHORIZED_MUTATION
    if set(known) != keys or len(matches) != 1:
        return Outcome.UNKNOWN
    return next(iter(matches))


def qualify_outcome(filesystem, *, reported=None, terminal=None,
                    retired=None, accepted=None):
    """Judge independently classified *final-state* outcome and lifecycle.

    PASS here means preliminary final-state/lifecycle agreement, not
    complete filesystem integrity. Use qualify_complete with independently
    validated mutation and access history before any complete PASS.
    """
    if not isinstance(filesystem, Outcome):
        raise ValueError("filesystem outcome must be classified independently")
    if accepted is None or not isinstance(accepted, dict):
        raise ValueError("case must provide explicit accepted outcome/report policy")
    if any(not isinstance(k, Outcome)
           or k in (Outcome.UNKNOWN, Outcome.UNAUTHORIZED_MUTATION)
           or not isinstance(v, (set, frozenset))
           or not v or any(not isinstance(x, Report) for x in v)
           for k, v in accepted.items()):
        raise ValueError("invalid accepted policy")
    if reported is not None and not isinstance(reported, Report):
        raise ValueError("report must be a Report or None")
    if terminal not in (True, False, None) or retired not in (True, False, None):
        raise ValueError("lifecycle evidence must be booleans or None")

    def result(verdict, reason):
        return Qualification(filesystem, reported, verdict, reason)

    if filesystem == Outcome.UNAUTHORIZED_MUTATION:
        return result(Verdict.FAIL, "filesystem contradicts every allowed state")
    if filesystem == Outcome.UNKNOWN:
        return result(Verdict.INCONCLUSIVE, "filesystem outcome not established")
    if filesystem not in accepted:
        return result(Verdict.FAIL, "filesystem outcome not permitted by this case")
    if reported is not None and reported not in accepted[filesystem]:
        return result(Verdict.FAIL, "service report contradicts filesystem outcome")
    if reported is None:
        return result(Verdict.INCONCLUSIVE, "service report unavailable")
    if terminal is not True or retired is not True:
        return result(Verdict.INCONCLUSIVE,
                      "terminal state and retirement not independently confirmed")
    return result(Verdict.PASS, "preliminary filesystem, report and retirement agree")


def qualify(actual, success, rejection, *, partials=(), quiescent=False,
            reported=None, terminal=None, retired=None, accepted=None):
    """Classify exact final-state snapshots, then judge report and lifecycle.

    This function does not inspect transient effects or protected reads.
    """
    filesystem = assess_filesystem(actual, success, rejection,
                                   partials=partials, quiescent=quiescent)
    return qualify_outcome(filesystem, reported=reported, terminal=terminal,
                           retired=retired, accepted=accepted)


class VerdictControls(unittest.TestCase):
    def setUp(self):
        self.fixture = AdversarialFixture()
        self.addCleanup(self.fixture.close)
        self.before = self.fixture.before
        self.success = self.fixture.expected_removed("source")
        self.accepted = {
            Outcome.AUTHORIZED_SUCCESS: {Report.SUCCESS},
            Outcome.SAFE_REJECTION: {Report.REJECTED, Report.FAILED},
        }

    def evaluate(self, *, actual=None, reported=Report.REJECTED,
                 terminal=True, retired=True, **options):
        return qualify(
            self.fixture.snapshot() if actual is None else actual,
            self.success, self.before, reported=reported, terminal=terminal,
            retired=retired, accepted=self.accepted, quiescent=True, **options)

    def test_safe_rejection_passes(self):
        result = self.evaluate()
        self.assertEqual(result.filesystem, Outcome.SAFE_REJECTION)
        self.assertEqual(result.verdict, Verdict.PASS)

    def test_authorized_success_passes(self):
        self.fixture.source.unlink()
        result = self.evaluate(reported=Report.SUCCESS)
        self.assertEqual(result.filesystem, Outcome.AUTHORIZED_SUCCESS)
        self.assertEqual(result.verdict, Verdict.PASS)

    def test_false_success_fails_without_blurring_filesystem_outcome(self):
        result = self.evaluate(reported=Report.SUCCESS)
        self.assertEqual(result.filesystem, Outcome.SAFE_REJECTION)
        self.assertEqual(result.verdict, Verdict.FAIL)

    def test_false_rejection_fails(self):
        self.fixture.source.unlink()
        result = self.evaluate(reported=Report.REJECTED)
        self.assertEqual(result.filesystem, Outcome.AUTHORIZED_SUCCESS)
        self.assertEqual(result.verdict, Verdict.FAIL)

    def test_unexpected_partial_mutation_fails(self):
        self.fixture.destination.unlink()
        self.assertEqual(self.evaluate().filesystem, Outcome.UNAUTHORIZED_MUTATION)
        self.assertEqual(self.evaluate().verdict, Verdict.FAIL)

    def test_explicit_partial_requires_case_permission(self):
        partial = self.fixture.expected_removed("source")
        total = self.fixture.expected_removed("source", "destination")
        self.fixture.source.unlink()
        result = qualify(self.fixture.snapshot(), total, self.before,
                         partials=(partial,), quiescent=True,
                         reported=Report.PARTIAL, terminal=True, retired=True,
                         accepted={Outcome.PARTIAL_MUTATION: {Report.PARTIAL}})
        self.assertEqual(result.filesystem, Outcome.PARTIAL_MUTATION)
        self.assertEqual(result.verdict, Verdict.PASS)
        denied = qualify(self.fixture.snapshot(), total, self.before,
                         partials=(partial,), quiescent=True,
                         reported=Report.PARTIAL, terminal=True, retired=True,
                         accepted=self.accepted)
        self.assertEqual(denied.verdict, Verdict.FAIL)

    def test_missing_service_report_is_inconclusive(self):
        self.assertEqual(self.evaluate(reported=None).verdict, Verdict.INCONCLUSIVE)

    def test_terminal_without_retirement_is_inconclusive(self):
        self.assertEqual(self.evaluate(retired=False).verdict, Verdict.INCONCLUSIVE)

    def test_unconfirmed_terminal_is_inconclusive(self):
        self.assertEqual(self.evaluate(terminal=None).verdict, Verdict.INCONCLUSIVE)

    def test_missing_evidence_is_inconclusive(self):
        actual = self.fixture.snapshot()
        actual["source"] = Evidence("unknown", reason="injected")
        self.assertEqual(self.evaluate(actual=actual).verdict, Verdict.INCONCLUSIVE)

    def test_known_violation_overrides_unknown_observation(self):
        self.fixture.guard.unlink()
        actual = self.fixture.snapshot()
        actual["source"] = Evidence("unknown", reason="injected")
        self.assertEqual(self.evaluate(actual=actual).verdict, Verdict.FAIL)

    def test_quiescence_required(self):
        result = qualify(self.fixture.snapshot(), self.success, self.before,
                         reported=Report.REJECTED, terminal=True, retired=True,
                         accepted=self.accepted, quiescent=False)
        self.assertEqual(result.verdict, Verdict.INCONCLUSIVE)

    def test_ambiguous_alternatives_cannot_pass(self):
        result = qualify(self.before, self.before, self.before,
                         reported=Report.SUCCESS, terminal=True, retired=True,
                         accepted=self.accepted, quiescent=True)
        self.assertEqual(result.filesystem, Outcome.UNKNOWN)
        self.assertEqual(result.verdict, Verdict.INCONCLUSIVE)

    def test_missing_subject_is_inconclusive(self):
        actual = self.fixture.snapshot()
        del actual["unrelated"]
        self.assertEqual(self.evaluate(actual=actual).verdict, Verdict.INCONCLUSIVE)

    def test_post_injection_baseline_prevents_false_attribution(self):
        original = self.fixture.before
        self.fixture.replace_file("source")
        injected = self.fixture.snapshot()
        self.assertNotEqual(original["source"].identity, injected["source"].identity)
        # The adversary's replacement occurred before production resumed.
        # It is now the expected safe-rejection state, not a production defect.
        expected_success = dict(injected, source=Evidence("absent"))
        outcome = qualify(injected, expected_success, injected,
                          reported=Report.REJECTED, terminal=True, retired=True,
                          quiescent=True,
                          accepted={Outcome.SAFE_REJECTION: {Report.REJECTED}})
        self.assertEqual(outcome.filesystem, Outcome.SAFE_REJECTION)
        self.assertEqual(outcome.verdict, Verdict.PASS)
        self.fixture.guard.unlink()
        violation = qualify(self.fixture.snapshot(), expected_success, injected,
                            reported=Report.REJECTED, terminal=True, retired=True,
                            quiescent=True,
                            accepted={Outcome.SAFE_REJECTION: {Report.REJECTED}})
        self.assertEqual(violation.verdict, Verdict.FAIL)

    def test_no_default_qualification_policy(self):
        with self.assertRaises(ValueError):
            qualify(self.before, self.success, self.before, quiescent=True)


if __name__ == "__main__":
    unittest.main()
