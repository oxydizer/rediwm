# Shared filesystem safety

Status: Stage 0 — audit and baseline qualification pending.

Master baseline: 4f056053e3f9c5fff859990f8ee75ffa547d774a
Independent QA source: f0d0e1de6cffd0e2713609e5ac02f30a2c356fa5 (test/desktop-dnd-integrity).

The five Desktop DnD test sources are imported unchanged from the QA revision. The existing master IPC helper retains its renderer support and gains the QA optional base_env argument for isolated launches. No production source changes are included.

QA inventory: https://github.com/oxydizer/rediwm/blob/f0d0e1de6cffd0e2713609e5ac02f30a2c356fa5/docs/plans/shared-filesystem-safety-stage0-qa-inventory.md

Historical QA results are not qualification of this baseline. Preserve assertions and record failures, skips and inconclusive cases separately. Do not weaken the independent oracle. QA retains ownership of its test development.

Initial local checks:
- python3 tests/desktop_dnd_integrity.py
- python3 tests/desktop_dnd_action_tests.py
- zig build test-files
- zig build test
- zig build

Live DnD cases require calibrated gestures and the QA evidence protocol. Record exact candidate SHA, binaries, environment, commands, manifests and logs before interpreting results.

Stage 0 will audit existing safety mechanisms before selecting implementation language or API. Mutation freshness and containment remain separate. No production implementation is authorized by this baseline commit.
