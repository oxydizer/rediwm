# Desktop DnD independent QA: modifier, cancellation and re-entry

Recorded 2026-12-04. Live operator qualification of the test-only branch at `1c3c09be2615273f7ea4159efae47cf7f603a13a` using the existing baseline compositor/Files binaries in private headless sessions under `dbus-run-session`.

## Results

| Desktop → Files gesture | Expected | Result | Retained evidence |
|---|---|---|---|
| `desktop-copy --gesture ctrl-press` | Ctrl pressed during active drag, no subsequent pointer motion: copy | PASS | `/tmp/rediwm-dnd-70afii9d` |
| `desktop-move --gesture ctrl-release` | Ctrl released during active drag, no subsequent pointer motion: move | PASS | `/tmp/rediwm-dnd-qpx6g4he` |
| `desktop-move --gesture escape` | Cancel, no Files transfer | PASS | `/tmp/rediwm-dnd-a6qmb64u` |
| `desktop-move --gesture leave-release --outside 1100 300` | Leave Files, release outside, no Files transfer | PASS | `/tmp/rediwm-dnd-9iaow_au` |
| `desktop-move --gesture reenter --outside 1100 300` | Leave Files, re-enter and move once | PASS | `/tmp/rediwm-dnd-cy4bfvmy` |

Coordinates: source `(1230,48)`, Files empty destination `(600,400)`, outside Desktop `(1100,300)`. Operator output confirmed source hit Desktop and destination hit window ID 1 in each session. All five runner cases exited 0. In both copy/move cases source and destination hashes matched the original SHA-256 `88e4a45bd2ea9013a6a34ffb7cbb5d84c661917bf27809e00b5c818221ab2168`, with source retained for copy and absent for move. Escape and outside release retained the original source and left Files destination empty. Re-entry removed source and created identical destination file. The runner also required the negotiated Wayland action, one completed/retired Files job for positive transfers, and no observed new job / Files drop plus unchanged manifests for negative transfers.

The operator also ran `python3 -m py_compile tests/desktop_dnd_qualification.py`, `python3 tests/desktop_dnd_integrity.py` (6/6 PASS), `python3 tests/desktop_dnd_action_tests.py` (6/6 PASS), and `git diff --check`, all PASS.

## Scope and limitations

- No production modifications, candidate rebuild, or master merge. This is independent positive qualification of existing binaries; run metadata retains executable hashes and checkout information.
- Negative cases use a five-second bounded Files job observation; they do not prove the absence of any possible delayed activity after that window.
- Leaving Files and releasing over Desktop verifies withdrawal from Files; it does not qualify rejection by an incompatible external client.
- Ctrl transition is tested at Files target with no post-transition pointer movement. Modifier transitions in Files → Desktop inbound remain pending.
- The earlier implicit-link and dangling-symlink partial-transfer defects remain open pending production fixes and subsequent candidate requalification.
