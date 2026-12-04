# Desktop DnD qualification: extended outbound matrix

Baseline: `6668596aabc66201849649bf78e1fa3a8e132d99`. Operator ran the isolated headless harness under `dbus-run-session`. Harness changes are confined to tests and documentation.

| Direction | Fixture | Operation | Result | Evidence |
|---|---|---|---|---|
| Desktop → Files | Regular file | Move | PASS | `/tmp/rediwm-dnd-ucophza3` |
| Desktop → Files | Regular file | Ctrl-copy | PASS, inode oracle | `/tmp/rediwm-dnd-akv578ru` |
| Desktop → Files | Directory with nested regular file and dangling symlink | Ctrl-copy | PASS | `/tmp/rediwm-dnd-t5d117zz` |
| Files → Desktop | Regular file | Move | FAIL: unintended symlink | `/tmp/rediwm-dnd-eprjhev4` |
| Files → Desktop | Regular file | Ctrl-copy | FAIL: unintended symlink | `/tmp/rediwm-dnd-qgt2mgem` |

`python3 tests/desktop_dnd_integrity.py`: 5 tests, OK. The directory case checked recursive type, byte hashes, symlink targets, source retention, and distinct regular-file inode identities. Reported SHA-256 for nested file: `7fd3d9d90fbd40d6bbead58ef90b07a5ec0720fef92ceb35a593e8681eed9aa9`. No observed ordinary-file data loss.

At that checkpoint, directory move, standalone link transfers, multi-selection and the other follow-on cases were pending. The operator confirmed the source at (1230,48) and the Files destination at (600,400).

## Handoff D matrix

The prior results below use retained evidence. The six new attempts ran from detached checkpoint `9fa42a3270ba1532679aabca3f3e7e6f926fedc1`, using the existing baseline binaries. Each command was `dbus-run-session -- python3 tests/desktop_dnd_qualification.py CASE --fixture FIXTURE`, with the case and fixture from the table.

| Case | Fixture | Exit | Result | Evidence directory |
|---|---|---:|---|---|
| desktop-move | multi-directory | 1 | Blocked at startup | `/tmp/rediwm-dnd-ub3fvbih` |
| desktop-copy | multi-directory | 1 | Blocked at startup | `/tmp/rediwm-dnd-4l30y7e1` |
| desktop-move | multi-symlink | 1 | Blocked at startup | `/tmp/rediwm-dnd-b_88jvhu` |
| desktop-copy | multi-symlink | 1 | Blocked at startup | `/tmp/rediwm-dnd-t7ebu7lr` |
| desktop-move | multi-dangling | 1 | Blocked at startup | `/tmp/rediwm-dnd-cn64y0nb` |
| desktop-copy | multi-dangling | 1 | Blocked at startup | `/tmp/rediwm-dnd-_a9yab6s` |

The sandbox has no `/dev/dri`. In each run, `runtime/compositor.log` reports that wlroots could not obtain a DRM FD for GLES2. Trying with `WLR_RENDERER_ALLOW_SOFTWARE=1` also exited 1 (`/tmp/rediwm-dnd-ynquais_`). A Pixman startup probe exited 1 because RediWM requires GLES2 (`/tmp/rediwm-dnd-y6oeczdc`). The compositor never accepted pointer input in these attempts. At the time of these sandbox runs, the mixed dangling outcome was unknown. Later operator runs on a GPU-capable host confirmed the mixed partial-transfer defect; see `desktop-dnd-integrity-grouped-results.md`.

| Direction and fixture | Move | Ctrl-copy |
|---|---|---|
| Desktop → Files, regular file | Pass `ucophza3` | Pass `akv578ru` |
| Desktop → Files, directory with nested dangling link | Pass `6qco_7qd` | Pass `t5d117zz` |
| Desktop → Files, genuine symlink | Pass `0s5lqbo_` | Pass `60ntg4qy` |
| Desktop → Files, standalone dangling symlink | Fail `eb883_n5` | Fail `pdebzc6l` |
| Desktop → Files, two regular files | Pass `nl4_4gl2` | Pass `nmxh5wdr` |
| Files → Desktop, regular file | Fail `eprjhev4` | Fail `qgt2mgem` |

The evidence suffixes expand to `/tmp/rediwm-dnd-SUFFIX`. Handoff D independently reread the two grouped regular-file job logs and verified action 2 for move and 1 for copy, one completed and retired two-source job per run, exact destination entries and hashes, source removal for move, and source preservation with distinct inodes for copy. The move run's `before.png` and `selection.png` show the two icon centers at (1230,48) and (1230,160), and the selected icons before the drop. Files content at (600,400) was empty. The mixed fixtures were subsequently operator-calibrated and exercised live; see `desktop-dnd-integrity-grouped-results.md`.

The earlier outbound runs without a confirmed source hit or drag threshold remain inconclusive harness runs. Live validation is still pending for Ctrl transitions, Escape, rejection and desktop re-entry, Home and folder targets, single and grouped Trash with and without Ctrl, internal repositioning and duplication, all conflict decisions, partial and cross-filesystem transfers, archive staging, external applications, and service unavailability or disconnection. Grouped inbound qualification and comparison against the candidate also remain pending.

A candidate startup probe used the existing binaries in the `fix/desktop-inbound-dnd` worktree at `4847be40`, with the Handoff D runner loaded at `9fa42a32`. It selected `files-move --fixture file` and exited 1 during compositor initialization, with the same DRM error in `/tmp/rediwm-dnd-o2llo2cg/runtime/compositor.log`. The candidate worktree received no edits or rebuild. The status of its inbound transfer is unknown.

The existing unit tests for Desktop drop action selection, grouped Ctrl-drag positioning and archive drag staging passed in the aggregate run. Those assertions exercise internal behavior. Live filesystem, negotiation and staging cleanup outcomes still require the isolated renderer.

## Runner usage and validation

Run without coordinate flags for interactive screenshot calibration. After confirming the source icons and empty Files content in the same fixture and layout, pass those logical coordinates to repeat the case unattended. The command below uses the points confirmed for the two-regular-file fixture.

```sh
dbus-run-session -- python3 tests/desktop_dnd_qualification.py desktop-copy \
  --fixture multi-file --start 1230 48 --second 1230 160 --end 600 400
```

The flags retain IPC hit checks and screenshot capture. The IPC hit result identifies the Desktop surface and Files window, so review `before.png` and `selection.png` when first using unattended coordinates on a layout or fixture. The runner records the command, checkout paths and revisions, stage and exit status in `run.json` and writes `before.json` and `after.json` using the filesystem manifest. With `--bin-dir` it uses both executables from the specified build directory. The observer still requires completion and retirement for the exact job kind, destination and source count. On timeout it also reports jobs with the expected kind and destination that carried fewer sources.

The updated runner's mixed-link CLI startup check exited 1 at `/tmp/rediwm-dnd-cgwkac5l`. Both saved manifests agreed and showed the regular file and dangling link still present with an empty destination. An updated `--bin-dir` startup check against the candidate exited 1 at `/tmp/rediwm-dnd-5x2tnln4`. The retained logs at `nl4_4gl2`, `nmxh5wdr`, `eprjhev4` and `qgt2mgem` were used to check the new Wayland action assertion.

| Validation | Result |
|---|---|
| `python3 tests/desktop_dnd_integrity.py` | Pass, 6 tests |
| `zig build test-files` | Pass, 911 passed and 5 skipped |
| `zig build test` | Exit 1 on clean `9fa42a32`, with 16 failures in Files Git tests. Log at `/tmp/rediwm-dnd-handoff-test.log` |
| `zig build` | Pass |
| `zig build -Doptimize=ReleaseSafe` | Pass |
| `git diff --check` | Pass |

Attaching the detached checkout to `test/desktop-dnd-integrity` failed because the sandbox mounts the shared Git metadata read-only. Automatic approval policy rejected the request to run the branch switch with write access. That was the sandbox checkpoint status; the operator subsequently committed and pushed the harness as `b1e07b9f`. Hardening continues on `test/desktop-dnd-integrity`, not master.

## Later live grouped qualification (2026-12-04)

After fixing the runner's `second` variable shadowing and adding a one-second pre-drag delay, the operator completed all eight grouped Desktop → Files cases: two regular files, regular file + directory, and regular file + valid symlink passed both move and Ctrl-copy; regular file + dangling symlink failed both actions with a completed, retired one-source job instead of the requested two-source transfer. The initial no-job unattended attempt and sandbox DRM-blocked attempts remain excluded from those results. Exact evidence directories and integrity assertions: `desktop-dnd-integrity-grouped-results.md`. This section supersedes earlier 'pending' descriptions; it does not establish candidate fix qualification.
