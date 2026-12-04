# Defect: standalone dangling symlinks silently dropped by Files

Status: reproduced for standalone links and mixed selections (move and Ctrl-copy). The resolver behavior is verified; the exact live canonical reply was not captured. Production fix pending.
Qualification harness revision: 6668596a. Scope: independent Handoff D QA; no production changes.

## Reproduction

Run in the private headless qualification session:

```sh
dbus-run-session -- python3 tests/desktop_dnd_qualification.py desktop-move --fixture dangling
dbus-run-session -- python3 tests/desktop_dnd_qualification.py desktop-copy --fixture dangling
```

Confirm screenshot and use source (1230,48), destination (600,400). Fixture is a symlink to a nonexistent absolute path inside the disposable session.

## Evidence

| Case | Result | Retained evidence |
|---|---|---|
| Directory move, nested dangling link | PASS | /tmp/rediwm-dnd-6qco_7qd |
| Genuine symlink move | PASS | /tmp/rediwm-dnd-0s5lqbo_ |
| Genuine symlink copy | PASS | /tmp/rediwm-dnd-60ntg4qy |
| Standalone dangling symlink move | FAIL | /tmp/rediwm-dnd-eb883_n5 |
| Standalone dangling symlink copy | FAIL | /tmp/rediwm-dnd-pdebzc6l |

Both failing sessions offered text/uri-list and application/x-rediwm-file-transfer, negotiated the expected action (move=2, copy=1), received drop, requested URI data, and finished/destroyed the offer. The observer log contained only the subscription acknowledgement and empty initial snapshot (sequence 0). Both source links remained intact; destination directories remained empty. No observed data loss. The protocol trace does not establish the decoded URI payload or canonical response.

## Resolver and drop filtering

In src/files/client_dnd.zig, receiveDrop decodes URI paths and requests canonical resolution of destination, sources and source parents. In src/files/app_requests.zig, finishDrop skips a source when entries[1 + i].path is null:

```zig
const resolved = entries[1 + i].path orelse continue;
```

If no sources survive, it returns without submitting a transfer:

```zig
if (kept.items.len == 0) return;
```

At `9fa42a32`, `src/files/io_requests.zig:350` calls libc `realpath` on each complete path and returns a null path when it fails. A direct libc probe on both retained dangling source paths returned `ENOENT` while `lstat` and `readlink` still showed the original link and target text. The same probe on the retained genuine links resolved to their referents. The source trace from `src/files/client_dnd.zig:200–212` through `finishDrop` explains the standalone no-job observation. The private Files observer does not record the live canonical reply.

The initial mixed runs in the sandbox stopped at renderer initialization and could not establish a result. Subsequent live operator tests confirmed partial completion: both file + dangling-symlink move and Ctrl-copy submitted a completed and retired job with `source_count: 1` for two selected entries. The regular file was correctly transferred, while the dangling symlink stayed at the source and never appeared at the destination. Evidence: `/tmp/rediwm-dnd-bcx03f56` (move) and `/tmp/rediwm-dnd-pydx1tqh` (copy). No data loss observed. See `desktop-dnd-integrity-grouped-results.md` for the full six-pass/two-fail matrix.

## Required behavior and acceptance

- Preserve the symlink object and exact link text, including dangling and relative links; never require the referent to exist.
- Native move removes only the source link after successful transfer; copy preserves it. Neither creates, changes or deletes a referent.
- Retain canonical destination and parent containment checks, directory self-drop prevention and conflict handling. Do not simply bypass safety checks.
- Mixed selection of regular files and dangling links must not silently omit an item; failures must be reported.
- Both existing failing cases must pass unchanged with a matching completed and retired Files job and filesystem oracle.
- Requalify genuine symlinks, nested dangling links, regular files, directories, mixed selections and directory containment cases.
- Add focused resolver/receiver regression tests and run relevant Files and compositor suites on the candidate.

Production implementation belongs to the designated fix workstream. Keep the independent qualification branch test/documentation-only.
