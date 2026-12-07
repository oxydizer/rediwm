# QA Increment 4.7 — independent operation/access history observation feasibility

Date: 2026-12-07
Owner: test/shared-filesystem-integrity
Status: feasibility assessment and acceptance gates; **no observer implemented or qualified**.
Related: docs/plans/shared-filesystem-qa-foundation-audit.md
QA schema: tests/shared_filesystem_history.py

## Required proof

Final-state snapshots and producer status are necessary but not sufficient.
The observer must independently detect successful unauthorized transient
rename/exchange/unlink/creation/chmod/other metadata changes, plus protected
reads, directory enumeration and symlink-target access even when no mutation
persists. Every observation must bind the actor, both rename/exchange operands,
affected object identity, namespace authority and outcome to an original
independent authorization contract.

The first observation must precede the earliest protected access/effect;
the last must cover recovery, cleanup and retirement. An injection performed
by QA has separate authority and actor provenance. Preserve raw ordering and
correlation across producers, especially worker subprocesses and async jobs.
A final clean tree cannot fill a missing interval. Do not infer successful
access solely from syscall entry or an outcome solely from a boundary hook.

The complete-integrity API `qualify_complete` requires final-state/lifecycle
PASS and independently assessed mutation *and* access history. Its synthetic
`ObserverCoverage` and `TraceEvent` tests validate fail-closed policy
combination, not the truth of an actual kernel monitor's coverage declarations.
Until installation, privilege, loss, actor/identity attribution and operation
semantics have independent evidence, both histories remain UNKNOWN.

## Linux candidate observation mechanisms

| Mechanism | Potential evidence | Inherent gaps / qualification costs | Current QA status |
|---|---|---|---|
| inotify | Directory/name notifications, move cookies, modifications and close activity | Watches are not recursive; queues can overflow, events can coalesce; no reliable actor or original incarnation identity. Read/access or mmap-derived activity is not complete. A watched name may move. Cannot prove absence of transient unauthorized effects or accesses on its own. | Supplemental namespace corroboration only; not independently qualified. |
| fanotify | Filesystem/mount marks, access/open and permission events, process IDs and file-handle reporting for supported modes | Coverage varies by kernel, mark class and filesystem. Overflow, mount aliases, permission-event configuration/privilege and unsupported operations remain. Permission interception can block or perturb the race; notification events are not a comprehensive syscall-effect oracle. | Candidate secondary access witness; not selected, privileged and native qualification pending. |
| Linux Audit | Configured syscall audit, actor/process fields, PATH/SYSCALL records and explicit kernel lost/backlog counters | Global privileged configuration may affect host policy; filters and watched subtrees can miss mounted/moved aliases or syscalls not selected. Syscall pathname arguments do not prove the final object identity under a race. Syscall success and object effect need correlation. | Candidate primary actor/syscall history in an isolated disposable VM only; not deployed. |
| eBPF / perf tracepoints | Syscall entry/exit and selected VFS/LSM tracepoints with process attribution and optional kernel object evidence | Privilege and kernel-version constraints, ring-buffer loss, unstable internal hooks, tracer code audit, memory/CPU overhead and risk of missing kernel paths; syscall-level paths alone are insufficient identity proof. | Candidate focused experimental witness; no production dependency and no qualified probes. |
| ptrace/strace | Per-process syscall arguments/results including descendants where properly attached | Stop/resume changes scheduling and may eliminate the race; misses untraced actors and does not by itself prove the object identity acted upon. | Debug reproduction only; not race-preserving qualification. |

References for mechanism limits and capabilities:
- https://man7.org/linux/man-pages/man7/inotify.7.html
- https://man7.org/linux/man-pages/man7/fanotify.7.html
- https://manpages.debian.org/unstable/auditd/auditctl.8.en.html
- https://ubuntu.com/server/docs/how-to/security/auditd/
- https://github.com/torvalds/linux/blob/master/Documentation/admin-guide/perf-security.rst

These references establish candidate capabilities, not empirical qualification
of this project, a particular kernel, or any event completeness claim.

## FreeBSD

Native FreeBSD capability and privilege audit is open. Linux inotify,
fanotify, Audit and eBPF outcomes cannot be extrapolated. Candidate native
facility selection and coverage require separate source review and runtime
tests, including rename/link/unlink fallback and rollback semantics.
Report unavailable rather than assuming a Linux equivalent.

## Required observer trials (QA-owned, disposable isolation)

1. **Provenance and scope**: exact OS/kernel/fs/mount/namespace, build and
   observer hashes, enabled filters, creator privileges, actor lifetime,
   selected operation and expected object identities. Never change host
   system audit/trace policy or read the user's real files.
2. **Positive capture controls**: independent successful read, readdir,
   readlink, create, rename, exchange, unlink, chmod and publication/rollback
   on fixture objects, including source and destination identity before and
   after the effect. Demonstrate correct actor and outcome.
3. **Negative controls**: blocked attempts, no-op/failed rename, an unrelated
   adversary, a replacement with identical payload, a hard-link alias and a
   replaced parent path. An observer must not elevate an attempt to a
   successful unauthorized effect.
4. **Loss and scope recovery**: deliberately exceed supported queues in an
   isolated fixture, test filter/watched-object relocation, restart the
   observer and verify reliable independent loss indicators. Silent loss is
   disqualifying; any loss during an actual run makes it inconclusive.
5. **Mutation history**: temporary unauthorized quarantine move followed by
   restoration, exchange then reverse exchange, unauthorized chmod restored,
   and source delete then recovery. The oracle must fail despite matching
   final snapshots.
6. **Access without mutation**: successful read/readdir/readlink against a
   substituted unrelated object. Verify object identity, success, actor,
   pathname scope and observation coverage, including absence of namespace
   events. Unknown identity must not be promoted to safe rejection.
7. **Timing/interference**: compare uninstrumented and instrumented runs for
   scheduling, worker throughput and contested race boundaries. Avoid
   mandatory permission interposition, additional production pins/locks or
   extra serialization. A tracing setup that prevents the race cannot
   qualify that race.
8. **Bounded completion**: explicit observer start/ready and stop/drain,
   bounded queue/memory/time, no untrusted sleeps as proof, event-order
   uncertainty retained, immutable raw record hashes, counter snapshots
   before/after, and a complete provenance manifest.

## Gate for consuming a trace

`ObserverCoverage(independent=True, complete=True, lost=False)` is a
*declaration*, not a proof. A qualified adapter must independently validate:
the observer actually ran with exact configured scope across the complete
interval; the raw artifacts match; process and object identities are
interpretable under mount aliases and namespace relocation; all mandatory
access and mutation categories are recorded; and no queue, filter, restart
or sampling loss occurred. A witness to one known forbidden effect can fail
a case even when other coverage is incomplete. No qualified witness to a
forbidden effect plus incomplete coverage is **INCONCLUSIVE**, never PASS.

Do not add production synchronization adapters, required tracing packages,
privilege escalation or mandatory dependencies. Hooks, if later approved,
mark execution boundaries only. Native capability probes and missing
observation guarantees must be reported explicitly. Nothing here authorizes
a production merge or a release safety conclusion.
