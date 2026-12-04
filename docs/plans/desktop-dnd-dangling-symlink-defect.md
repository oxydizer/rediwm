# Defect: standalone dangling symlinks silently dropped by Files

Status: reproduced; root cause candidate identified; production fix pending.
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

## Suspected code path

In src/files/client_dnd.zig, receiveDrop decodes URI paths and requests canonical resolution of destination, sources and source parents. In src/files/app_requests.zig, finishDrop skips a source when entries[1 + i].path is null:

```zig
const resolved = entries[1 + i].path orelse continue;
```

If no sources survive, it returns without submitting a transfer:

```zig
if (kept.items.len == 0) return;
```

A canonical resolver that follows the final symlink and fails on a missing referent would explain the observations. Verify resolver implementation and actual response before declaring root cause. Also inspect URI decoding and request failure handling. A Wayland finish is not proof of filesystem success.

## Required behavior and acceptance

- Preserve the symlink object and exact link text, including dangling and relative links; never require the referent to exist.
- Native move removes only the source link after successful transfer; copy preserves it. Neither creates, changes or deletes a referent.
- Retain canonical destination and parent containment checks, directory self-drop prevention and conflict handling. Do not simply bypass safety checks.
- Mixed selection of regular files and dangling links must not silently omit an item; failures must be reported.
- Both existing failing cases must pass unchanged with a matching completed and retired Files job and filesystem oracle.
- Requalify genuine symlinks, nested dangling links, regular files, directories, mixed selections and directory containment cases.
- Add focused resolver/receiver regression tests and run relevant Files and compositor suites on the candidate.

Production implementation belongs to the designated fix workstream. Keep the independent qualification branch test/documentation-only.
