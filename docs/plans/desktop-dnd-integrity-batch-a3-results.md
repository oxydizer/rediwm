# Desktop DnD integrity — Batch A3 first live results

Operator run on 2026-12-04, QA runner commit `544f0740005304c44b0de4a80745e909136836b9`; private headless compositor, genuine separate Wayland URI-only drag producer. Run `python3 tests/desktop_dnd_batch_a.py --a3`.

**4/6 PASS.** Integrity unit tests 6/6, action/isolation tests 6/6, Python compilation and `git diff --check` PASS. Batch exit status 1, so **not qualified as a whole**.

| Source → destination | Action | Gesture | Outcome | Evidence |
|---|---|---|---|---|
| External → Files | copy-only | drop | PASS | `/tmp/rediwm-dnd-bv2wwe8t` |
| External → Files | move-only | drop | PASS (expected refusal) | `/tmp/rediwm-dnd-2rhg5nio` |
| External → Files | copy-only | Escape | PASS | `/tmp/rediwm-dnd-xhd0bts8` |
| External → Desktop | copy-only | drop | FAIL; implicit symlink | `/tmp/rediwm-dnd-yanahr8t` |
| External → Desktop | move-only | drop | FAIL; implicit symlink | `/tmp/rediwm-dnd-pk_j2p_t` |
| External → Desktop | copy-only | Escape | PASS | `/tmp/rediwm-dnd-arwzqakl` |

Batch directory: `/tmp/rediwm-dnd-batch-a3-ixdf1vvy` (individual logs `04.log` and `05.log` for failures).

**Direction verified:** runner case labels are counterintuitive: `desktop-copy` is external → Files (destination 600,400), while `files-copy` is external → Desktop (destination 1100,300). The two failures are external → Desktop. See [Batch A3 source audit](desktop-dnd-integrity-batch-a3-source-audit.md) for the production path, action-loss finding, specification conflict and harness defect. The retained evidence summary confirms the actual source and destination manifests and protocol traces; original `/tmp` logs remain operator-local.

## Retained evidence review

Both failed cases hit external window 2 at (190,350) and Desktop at (1100,300). Both preserved the original regular file (32 bytes, SHA256 88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168) and created an absolute symlink to it.

- Case 04: source-start, source-action 1, source-drop 1, sent-uri, source-finished. No qualifying copy job observed.
- Case 05: source-start, source-action 2, source-drop 2, sent-uri, source-finished. No new Files job during bounded observation; unchanged-filesystem assertion failed.

MOVE completion despite only creating a symlink is a potential data-loss hazard if an external producer removes its original after successful MOVE. No deletion occurred in this fixture, which deliberately never unlinks. Actual deletion by a third-party source has not been tested. Both failures are confirmed baseline outcomes, not calibration failures. The MOVE case is a confirmed production data-integrity blocker because MOVE completion is acknowledged after symlink creation. The COPY case conflicts with the current product design document, which explicitly specifies a symlink for copy drops onto empty Desktop, while QA requires an independent copy; keep it red pending an explicit contract decision. The producer harness also has an expected-action bug documented in the source audit. No production changes belong on the QA branch.
