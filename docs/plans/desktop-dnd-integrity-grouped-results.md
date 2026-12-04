# Desktop DnD qualification: grouped outbound results

Recorded 2026-12-04. Production baseline reported by runner: `9fa42a3270ba1532679aabca3f3e7e6f926fedc1`. Operator ran private headless sessions under dbus-run-session. Local test-only changes from Codex and subsequent harness corrections were uncommitted when these results were recorded; the operator subsequently pushed them as `b1e07b9f`. Evidence paths refer to the operator's machine, not repository artifacts.

## Confirmed matrix

| Desktop → Files selection | Move | Ctrl-copy | Move evidence | Copy evidence |
|---|---|---|---|---|
| Two regular files | PASS | PASS | /tmp/rediwm-dnd-nl4_4gl2 | /tmp/rediwm-dnd-nmxh5wdr |
| Regular file + directory | PASS | PASS | /tmp/rediwm-dnd-tttbqmio | /tmp/rediwm-dnd-r07dyzmb |
| Regular file + valid symlink | PASS | PASS | /tmp/rediwm-dnd-yqeamsr5 | /tmp/rediwm-dnd-csryxp3a |
| Regular file + dangling symlink | FAIL | FAIL | /tmp/rediwm-dnd-bcx03f56 | /tmp/rediwm-dnd-pydx1tqh |

Six passes, two product failures. Successful cases satisfied the runner's two-source completed/retired job requirement and filesystem manifest assertions, including independent regular-file copies and unchanged symlink referents. Regular fixture SHA-256: 88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168 (32 bytes). Mixed directory payload SHA-256: 2220ffa9fabb5ab33c9028faf87c30eea14693c41f38c33ff2a55b4d4e950d1d (21 bytes).

## Confirmed partial-transfer defect

Both mixed dangling cases reported:

    Expected 2 sources and completed retirement. Observed id=1 source_count=1 state=completed retired=True

Move removed the regular source and created a matching regular destination; copy retained the regular source and created a matching regular destination. Both retained the original dangling symlink and omitted its destination. The completed job covered only one of the two selected sources. No data loss observed. High severity for transfer correctness; UI notification behavior was not independently established.

This corroborates the earlier dangling-link investigation: Files canonical resolution can return null for a dangling final symlink, and finishDrop skips unresolved source entries before submitting the job. The exact runtime resolver response was not captured. See desktop-dnd-dangling-symlink-defect.md.

Acceptance: both selected entries must be transferred with the requested action, preserve link text and referent integrity, and satisfy the unchanged two-source oracle. Any legitimate rejection must be explicit, not silently represented as complete selection success. Production fixes belong to the implementation workstream.

## Harness validation and excluded attempts

Codex's six sandbox attempts were blocked by unavailable DRM rendering. The first six operator unattended attempts were blocked before gestures by a Python variable collision: second (coordinates) was overwritten by a fixture Path, also breaking JSON serialization. Renaming the fixture variable to second_source fixed both exceptions. A subsequent unattended attempt (/tmp/rediwm-dnd-auqx297m) selected both icons but produced no Files drag offer or job; Firefox launched, consistent with an accidental double-click. Both sources remained intact. Interactive retry (/tmp/rediwm-dnd-nyt950mo) passed. A one-second grouped pre-drag delay then passed unattended with the original coordinates (1230,48), (1230,160), destination (600,400), followed by the remaining five cases above. Timing explanation is supported by the controlled retry, not a directly captured double-click event.

Six Python oracle tests and git diff --check passed locally before the batch. The outer shell loop's exit zero does not mean every case passed; individual case exit statuses and manifests determine outcomes. No production code changed. The operator subsequently committed and pushed the original harness changes (`b1e07b9f`); QA hardening commits are tracked separately on the same test branch.

## Remaining scope

Candidate inbound fix qualification; dangling-link fix requalification; modifier transitions; cancellation/rejection; special destinations; conflicts and partial failures; archive staging; external clients; disconnect and final builds/live QC. No release sign-off.
