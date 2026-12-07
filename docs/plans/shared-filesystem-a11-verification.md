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
