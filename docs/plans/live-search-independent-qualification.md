# Live Search independent release qualification

PR #205; implementation branch feat/files-live-search-reconciliation.
Reference Debug evidence: 3bc4545a6a730b154a4cf230f686650c241e70a4,
1072 passed, 6 skipped, zero failures (owner report). Not final qualification.

## Fixture and observation

Use a disposable private directory, with two search roots A and B.
Under A create alpha/needle-one.txt, alpha/other.txt, alphabet/needle-two.txt,
and needle-root.txt. Under B create needle-independent.txt.
Search for needle using the ordinary recursive search UI. Compare full relative
paths, not just displayed basenames or counts. Keep a second search open on B.
Wait for search completion and subsequent update convergence, with a recorded
timeout. A timeout is not a pass. Record exact revision, build mode, query,
operation, expected and observed paths, and selection. Do not restart the
search to obtain a passing result.

## Functional acceptance

Each case starts with the initial fixture unless stated otherwise.

| ID | Ordinary operation | Expected A results (relative paths) |
| --- | --- | --- |
| LS-Q01 | Initial search | alpha/needle-one.txt; alphabet/needle-two.txt; needle-root.txt |
| LS-Q02 | Create alpha/needle-new.txt | Initial set plus alpha/needle-new.txt |
| LS-Q03 | Delete alpha/needle-one.txt | alphabet/needle-two.txt; needle-root.txt |
| LS-Q04 | Rename alpha/other.txt to alpha/needle-new.txt | Initial set plus alpha/needle-new.txt |
| LS-Q05 | Rename needle-root.txt to plain.txt | alpha/needle-one.txt; alphabet/needle-two.txt |
| LS-Q06 | Rename alpha to renamed | renamed/needle-one.txt; alphabet/needle-two.txt; needle-root.txt |
| LS-Q07 | Move alpha outside A | alphabet/needle-two.txt; needle-root.txt |
| LS-Q08 | Copy alpha to a new folder copied | Initial set plus copied/needle-one.txt |
| LS-Q09 | Change query to other | alpha/other.txt |
| LS-Q10 | Select alphabet/needle-two.txt, then delete alpha/needle-one.txt | LS-Q03 result set; surviving selection remains alphabet/needle-two.txt |
| LS-Q11 | Close search during traversal, reopen and search again | Initial set once; no obsolete rows |
| LS-Q12 | Create B/needle-new.txt while both searches are open | A unchanged; B contains needle-independent.txt and needle-new.txt |

Every result must occur exactly once. B remains unchanged except LS-Q12.
Use Files operations first; external filesystem changes are a separate
capability characterization, not assumed supported by the same notification
contract. Record whether the search was completed or still traversing.
For selection cases inspect the actual selected path, not merely selection count.

## Automation and release gates

Independent fixture/oracle tests validate expected sets and duplicate detection.
Actual UI or service observations are necessary for integration qualification;
oracle-only tests cannot qualify production behavior. Review existing
tests/files_drag.py and application test support before choosing integration
mechanism. No production instrumentation or new dependency required by this plan.

Run Debug, ReleaseSafe and production build against the final reconciled
candidate; record exact HEAD, skipped tests and reasons. Include existing
search engine, scheduler, session, worker, validation and projection suites.
Performance and resource limits require separate measured evidence.
Existing shared filesystem and conflict-policy dependencies are not waived.
A11 remains separate from this matrix. No merge authorization.
