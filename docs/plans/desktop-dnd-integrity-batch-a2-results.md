# Desktop DnD integrity — Batch A2 live results

Date: 2026-12-04. QA branch `test/desktop-dnd-integrity`; runner revision `0f677e7425ee6a4ba5aa588a9dd097629ff5adfe`. These are operator-supplied results from a private headless compositor and one disposable fixture per test. No production code changes.

**Result: 8/8 PASS.** Python integrity tests: 6/6 PASS; parser/isolation tests: 6/6 PASS; `py_compile` and `git diff --check` succeeded. The eight-case batch returned exit status 0.

| Source | Gesture | Receiver | Outcome | Evidence |
|---|---|---|---|---|
| Desktop | default move | move-only | PASS | `/tmp/rediwm-dnd-f218erru` |
| Desktop | default move | ask-only | PASS | `/tmp/rediwm-dnd-63zw0imm` |
| Desktop | Ctrl-copy | move-only | PASS | `/tmp/rediwm-dnd-0qg3rtb7` |
| Desktop | Ctrl-copy | ask-only | PASS | `/tmp/rediwm-dnd-c1prksyw` |
| Files | default move | move-only | PASS | `/tmp/rediwm-dnd-jvncos2i` |
| Files | default move | ask-only | PASS | `/tmp/rediwm-dnd-_hus3c48` |
| Files | Ctrl-copy | move-only | PASS | `/tmp/rediwm-dnd-r3l2pduw` |
| Files | Ctrl-copy | ask-only | PASS | `/tmp/rediwm-dnd-hj8hm0wh` |

Batch index `/tmp/rediwm-dnd-batch-a2-esvv0yn8/results.json`, with `01.log`–`08.log` and per-case manifests, Wayland traces, observer events, and executable identities.

## Qualification boundaries

- Move-only target advertises action MOVE and reads the offered URI; the test fixture does not move or unlink a source file. PASS establishes that the expected protocol action, URI delivery and source preservation assertions held; not a full external target filesystem move.
- ASK-only mode has no overlap with the source's advertised COPY/MOVE capabilities; the harness asserts rejection/leave, source preservation, unchanged private destinations and no Files job within a bounded observation window.
- The operator summary does not reproduce individual wire traces or inode manifests; detailed artifacts remain in the recorded evidence directories.
- External **source** → Files/Desktop (true third-party drag producer) remains unimplemented and unqualified. The move-only client is a **receiver**, not a source.
- Known Files → Desktop implicit-link regressions and Desktop → Files dangling-symlink regressions remain open; these successful external receiver cases do not supersede them.
