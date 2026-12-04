# Desktop DnD integrity — Batch A3 first live results

Operator run on 2026-12-04, QA runner commit `544f0740005304c44b0de4a80745e909136836b9`; private headless compositor, genuine separate Wayland URI-only drag producer. Run `python3 tests/desktop_dnd_batch_a.py --a3`.

**4/6 PASS.** Integrity unit tests 6/6, action/isolation tests 6/6, Python compilation and `git diff --check` PASS. Batch exit status 1, so **not qualified as a whole**.

| Source → destination | Action | Gesture | Outcome | Evidence |
|---|---|---|---|---|
| External → Files | copy-only | drop | PASS | `/tmp/rediwm-dnd-bv2wwe8t` |
| External → Files | move-only | drop | PASS (expected refusal) | `/tmp/rediwm-dnd-2rhg5nio` |
| External → Files | copy-only | Escape | PASS | `/tmp/rediwm-dnd-xhd0bts8` |
| External → Desktop | copy-only | drop | FAIL; cause unclassified | `/tmp/rediwm-dnd-yanahr8t` |
| External → Desktop | move-only | drop | FAIL; cause unclassified | `/tmp/rediwm-dnd-pk_j2p_t` |
| External → Desktop | copy-only | Escape | PASS | `/tmp/rediwm-dnd-arwzqakl` |

Batch directory: `/tmp/rediwm-dnd-batch-a3-ixdf1vvy` (individual logs `04.log` and `05.log` for failures).

**Critical:** This table describes the intended direction, because the runner case labels reuse `desktop-copy` for external → Files and `files-copy` for external → Desktop. Verify `source_hit`, `target_hit`, Wayland trace and before/after manifests before classifying the two failures. No independent filesystem integrity evidence from cases 04/05 has yet been provided in chat. The receiver's ordinary URI-drop semantics and the independent source's `source-cancelled`/`source-drop`/`source-finished` events must be distinguished.

**Next:** inspect only `04.log`/`05.log`, `external.log`, `files.log`, `jobs.jsonl`, `before.json`, and `after.json` from both failing roots. If test-only harness bug, fix and re-run only cases 04/05; if production defect, retain as red regression, no production fixes in QA branch.
