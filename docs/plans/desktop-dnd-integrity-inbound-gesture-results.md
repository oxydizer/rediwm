# Files → Desktop: modifier transition and Escape qualification

Recorded 2026-12-04. Live operator qualification using the test-only runner at `9a644a30eb8f58e645fd5ce4cc51b9843d2996e4`. Each case used `dbus-run-session`, a private headless compositor and Files service, disposable source/destination folders, and calibrated source (518,264) and Desktop drop target (1100,300). Both hit tests identified the expected surfaces in each session.

| Gesture | Expected | Observed | Result | Evidence |
|---|---|---|---|---|
| `files-copy --gesture ctrl-press` | Copy after Ctrl press during drag, no subsequent movement | Source regular file retained; destination **symlink to source**; no qualifying Files job | **FAIL** | `/tmp/rediwm-dnd-t8bbo7fg` |
| `files-move --gesture ctrl-release` | Move after Ctrl release during drag, no subsequent movement | Source regular file retained; destination **symlink to source**; no qualifying Files job | **FAIL** | `/tmp/rediwm-dnd-80ebl0yb` |
| `files-move --gesture escape` | Cancel; unchanged source and empty Desktop destination | Source preserved, destination absent; Files source cancellation oracle and bounded no-job observation satisfied | **PASS** | `/tmp/rediwm-dnd-er7e86g5` |

All three source files were identical regular 32-byte fixtures, SHA-256 `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`. The failed destinations were real symlinks as determined by `lstat`-based manifest, each targeting the disposable source path. Both failing cases exited status 1 after the runner timed out waiting for an expected transfer job and explicitly asserted the implicit-link defect. The Escape case exited status 0.

Operator checks: `git diff --check`, Python compilation, `desktop_dnd_integrity.py` 6/6 and `desktop_dnd_action_tests.py` 6/6 all PASS.

## Interpretation and boundaries

- Two failures independently reconfirm the previously observed **Files → Desktop implicit-symlink** defect; the source remains present and readable. The output supports no observed ordinary-source deletion.
- This is a baseline qualification, not production-fix validation. A future candidate must yield independent copy after Ctrl press and actual move after Ctrl release, with the correct transfer job and negotiated Wayland action, and **no implicit symlink**.
- Escape cancellation passes on this baseline; it is not blocked by the ordinary drop defect.
- Escape's negative job observation is bounded to five seconds. The protocol cancellation and filesystem assertions strengthen but do not make that bound unlimited.
- The shell wrapper returned exit code 0 for the *block* while correctly printing case-specific exit codes 1, 1 and 0. Record per-case results, not the wrapper's aggregate status.
- Inbound leave/re-entry against a separate rejecting destination remains unqualified. No production files were modified.
