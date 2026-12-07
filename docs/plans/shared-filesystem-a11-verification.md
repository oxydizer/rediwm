# A11 independent cross-device merge verification

MOD owns the production patch; QA owns independent evidence. Baseline 4bc8c28da62bb0c512e87a7095a94e1dc37052e3; patched revision must be pinned at execution. No reproduction claimed.

## Fixture
Use disposable directories on two writable mounts with distinct st_dev and independently observed mount IDs. No privileged mount changes. Create source/tree/nested/collision.txt with AAAA and destination/tree/nested/collision.txt with BBBB. Set identical exact mtime and verify equal size and unequal SHA-256 before submission. Protect unrelated sentinel files on both mounts. Submit recursive move with directory merge, not a direct leaf rename. Confirm graph reachability and conflict decisions. Capture evidence before admission and after retirement.

## Cases
- A11-01: collision before response: conflict observed, source preserved.
- A11-02: skip: original source and destination preserved.
- A11-03: cancel at conflict: original source and destination preserved.
- A11-04: explicit replace: destination contains source bytes and source retired.
- A11-05: absent destination: normal move succeeds.
- A11-06: ordinary non-destructive copy: existing quick-check behavior retained.
- A11-07: identical content and metadata: destructive copy still requires conflict decision.
- A11-08: nested collision through recursive discovery.
- A11-09: unavailable mount capability: inconclusive, never PASS.

## Evidence and execution
Independent fixture and digest oracle in tests/shared_filesystem_a11.py. Reuse existing isolated service interface after inspection. Require exact build, case, conflict action, terminal report and retirement evidence; no production callback alone proves data integrity. Baseline and patched runs use same contract and fresh fixtures. Do not infer reproduction from synthetic controls. Missing capability, unreachable graph or missing retirement is inconclusive. Known source loss with wrong destination bytes is a failure even if reported success. Verify protected sentinels. Narrow final-state regression only, not complete access/mutation history or general authorization qualification.

Coordinate consolidated local commands with MOD after runner review. No production changes, dependencies, privileged operations or merge.

## Executable qualification sequence (MOD-0009)

1. Inspect build/tests.zig and Files test root; integrate an identical QA-only Zig driver into disposable baseline and patched worktrees, never the production patch. Record exact source and driver digests and build commands.
2. Python creates fresh private roots on distinct st_dev and fdinfo mount IDs, verifies exact mtime/size and unequal digests (identical-content control excepted), records complete namespace membership and unrelated sentinels. No privileged mounts. Capability absence is inconclusive.
3. Driver uses Manager, real discovery Executor and Runtime. Register directory root and production initial cross-device create/detach/discovery configuration; separately exercise rename fallback where supported. Never manually register discovered child copy/detach operations. Bounded dispatch/drain loop, distinguish directory merge from leaf conflict using exact paths and kinds.
4. Observe leaf conflict before responding; preserve both operands at a quiescent conflict checkpoint where possible. Execute skip, cancel, replace, absent destination, identical collision and ordinary copy controls in fresh fixtures. Do not assume a baseline failure without execution.
5. Drain workers, record terminal state, require retireTerminalJob success and executor shutdown. Timeout, missing evidence, unsupported capability or incomplete retirement cannot PASS. Preserve independent evidence before cleanup.
6. Python compares leaf digests, identity, device, unrelated sentinels and complete expected namespace membership; allow legitimate directory metadata changes, not unrelated changes. Explicitly separate narrow final-state verdict from operation-history and durability qualification.
7. Run identical driver on baseline 4bc8c28da62bb0c512e87a7095a94e1dc37052e3 and MOD's final pinned patch in Debug and ReleaseSafe. Record exact revisions, fixture capability, exit statuses, lifecycle evidence and per-case verdict. MOD consolidates owner test request; QA independently interprets results. No merge or general Stage 2 authorization.

Implementation order: build integration, driver, fixture/namespace oracle, lifecycle mapping, reproducible runner, source review, coordinated test batch. Build integration and exact report mapping remain unresolved; no native qualification yet.
