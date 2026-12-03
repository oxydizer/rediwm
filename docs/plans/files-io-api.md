# Files I/O API: external job submission

**Status:** Phase 0 (audit) done; nothing implemented. Audited against
upstream `master` at `0712a5475fb3e8e2bd53751e6fca7533cd013a21`
(2026-12-03). Source inspection only: no build or runtime check backs
anything below yet.

**Goal:** Desktop (and later other RediWM components) submit copy, move,
duplicate, trash and delete to the Files I/O service instead of running
their own transfers. One filesystem operation engine for the session.
Desktop drag and drop (`docs/plans/desktop-dnd.md`, branch
`feat/desktop-dnd`) is the first consumer and resumes once this lands.

## 1. What exists (audit)

Read with `files-io-service-architecture.md` §2–§6 and §12–§14,
`files-io-threading-and-ownership.md` §10–§11 and
`files-io-ipc-contract-deferred.md`.

**Service.** One Service and one Coordinator per Files process
(`files/main.zig` `run`), created before the first window and drained after
the last. Windows submit through `Handle.trySendOwned` into bounded command
rings; the coordinator owns the Manager, Runtime, ledger and executors;
state comes back as copied `JobRecord`s in the job table, read by cursor.

**Submission path today (window).** `app_transfers.submitTransfer` builds an
owned `TransferRequest` (`io_service_commands.zig`: mode, destination,
sources, `create_destination`, `resolve_destination`) with a `submit_tag`
and sends `submit_job`. The Service reserves a live slot and, for a window,
an outcome slot (`io_job_table` `reserveSubmit`). The coordinator's
`handleSubmit` (`io_coordinator.zig`) creates the record at once in
`planning` with `origin_window_id = routed.window_id`, then plans on a task
(`io_transfer_plan.zig`) and executes on the operation pool. Deletion,
trash and empty-trash are `.deletion` payloads (`io_coordinator_deletions.zig`).
Every admitted submit ends as a record (a `failed` one carries the
rejection), so the submitter learns the outcome through its `submit_tag`.

**Duplicate already exists.** A copy whose source lands on itself gets a
unique name from `ops.generateUniqueName` (`io_transfer_plan.zig`): "copy
into the source's own folder" is a duplicate. No new operation is needed.

**Endpoint (S6).** `io_endpoint.zig` serves
`$XDG_RUNTIME_DIR/files-io-<hash of WAYLAND_DISPLAY>.sock`: NDJSON,
version 1, the deferred contract's envelopes (`io_endpoint_wire.zig`).
Private directory checked, socket created under umask 0177, peer uid
checked on accept. Commands: `OpenWindow` (path, select, activation token,
`job_id`, torrent), `Subscribe` (snapshot, then changed records by cursor,
`io_endpoint_subscribers.zig`), `PauseJob`, `ResumeJob`, `CancelJob`,
`MoveTorrentToTrash`, `DeleteTorrentPermanently`. Limits: 8 connections,
16 KiB lines, 4096-byte paths, 4 external consumers, 16 queued external
controls, 1 MiB/30 s subscriber backpressure, 10 s idle timeout for
non-subscribers. **There is no submit command.** External controls are
routed with window id 0 (`io_service_external.zig`).

**Existing client in the compositor.** `src/transfers/client.zig` (shell
Transfers panel) connects on the compositor event loop, finds the socket by
inotify on the runtime directory, and subscribes.

**Lifetime.** With no window the process stays while
`Service.isWorkIdle()` is false (or a torrent is active); once idle it stops
serving, opens any launch accepted before that, then exits (`main.zig`
around the `windows.items.len == 0` branch). Closing the last window during
a transfer therefore does not stop it (headless drain). **There is no way to
start Files without a window:** `run` always opens one for `target_dir`.

**Jobs and clients.** Jobs are service-owned; `origin_window_id` is metadata,
not ownership (architecture §4). Any window may control any job. A window
closing never touches a job. An external subscriber disconnecting only
detaches its consumer slot.

**Conflicts.** The Manager keeps one FIFO conflict queue; the head shows on
its record as `pending_conflict`. When the origin window is gone the record
gets `conflict_orphaned` and any open window adopts the dialog
(`app_transfers.zig`). "Apply to all" is window-side (`app_transfers.zig`
keeps the job's answer and replies to later conflicts itself). **When no
window is open, `cancelUnanswerableConflicts` cancels the job's conflict on
the next coordinator pass** (`io_coordinator.zig`,
`io_coordinator_lifecycle.zig`). `OpenWindow` with a `job_id` raises the
origin window, or opens a new one at `path`.

**Desktop today.** `desktop/watcher.zig` (worker thread) runs copy as
`cp -R -n`, move as `renameNoReplace`, trash as `gio trash`, link as
`symlink`, delete through `files/ops.deleteItems`. The worker already spawns
programs and hands pids to the main loop for `app_scope.place`
(`Worker.takeStarted`). `desktop/AGENTS.md`: App and worker never depend on
the compositor.

## 2. Decision: extend the S6 endpoint, do not revive the separate process

Architecture §12 lists "a second program needs to submit jobs" as a trigger
for the deferred out-of-process service. Desktop is that program, but what
it needs is already given by the in-process service plus the endpoint:
jobs outlive every window (headless drain), any client can watch and
control them, and the Files process is the one engine. What the separate
process would add (surviving a Files crash, a journal, restart recovery) is
not a Desktop requirement. So: **one new endpoint command, `SubmitJob`, a
way to start Files headless, and a job-level conflict policy.** The
Manager, executors, planner and job table are reused unchanged.
Architecture §12 and §13 get a paragraph saying so when this lands.

## 3. The API

### 3.1 `SubmitJob`

```json
{"version":1,"id":"7","command":"SubmitJob","params":{
  "operation":"copy",
  "sources":["/home/u/Desktop/a.png","/home/u/Desktop/b"],
  "destination":"/home/u/Pictures",
  "conflicts":"ask"}}
```

| `operation` | Maps to | `destination` |
| --- | --- | --- |
| `copy` | `TransferRequest{ .mode = .copy }` | required, a directory |
| `move` | `TransferRequest{ .mode = .move }` | required, a directory |
| `duplicate` | `copy` into the sources' common parent | absent; all sources share one parent, else `INVALID_ARGUMENT` |
| `trash` | `DeletionRequest{ .kind = .trash }` | absent |
| `delete` | `DeletionRequest{ .kind = .delete }` | absent |

`conflicts`: `ask` (default), `skip`, `rename` (keep both), `cancel`. Not
for `trash`/`delete`, which have no conflicts. `replace` and `merge` are
deliberately not offered as a standing policy: overwriting must be a
decision on a dialog that shows both sides.

Validation in the wire parser, before anything reaches the Service: every
path absolute, without NUL, at most `max_path`; at least one source; at
most `max_submit_sources`; no duplicates; `destination` not a source.
Filesystem checks (existence, folder into itself, permissions, symlinks)
stay where they are, in the planner: the endpoint never stats a path.

**Answer.** `{"result":{"job_id":N}}` once the record exists, or the error.
The record is created at accept (`handleSubmit`), so the endpoint finds it
through its consumer cursor by `submit_tag` within a pass; a submit
rejected by the planner later still leaves a `failed` record the client
sees by subscribing. Rejections at admission map to `RESOURCE_LIMIT`
(`TooManyJobs`, queue full) or `SERVICE_BUSY` (draining). The submitter
watches progress, completion and errors with the existing `Subscribe`; no
new event types.

### 3.2 Routing and ownership

* `SubmitJob` makes the connection an external consumer (as `Subscribe`
  does, one slot covers both) and routes its submits with the consumer's
  id as the window id, so `origin_window_id` names the client. That id is
  never a window, so its conflicts are orphaned from the start, which is
  what lets any Files window answer them.
* External consumers keep `has_outcomes = false`: a submit reserves only a
  live slot. The client keeps its own copy of the final record, as the
  shell panel does.
* A new bounded ring for external submits beside `external_controls`
  (`external_submit_capacity`, e.g. 8), drained like the window rings so
  an external client cannot starve windows or the reverse. Owned payloads
  as for windows.
* Disconnecting detaches the consumer and nothing else: accepted jobs run
  on. Commands already queued are processed (as for a closed window).
* No new resource classes: transfers and deletions hand nothing out of the
  service.

### 3.3 Conflicts without a Files window

The job carries its policy (`Job.conflict_policy` on the coordinator side,
set from the submit; windows keep sending `ask`, so nothing changes for
them):

* `skip`, `rename`, `cancel`: the coordinator answers the head conflict
  itself through the same `resolve_conflict` path a window uses, before
  `cancelUnanswerableConflicts` runs. This also lets "Apply to all" move
  from the window into the job later (not part of this work).
* `ask`: the conflict needs a person. If a Files window is open it adopts
  the orphaned conflict as today. **If none is, the Files process opens one
  itself** on the destination with the job (the `OpenWindow{ job_id }`
  path, run by `main.zig` instead of the endpoint), and
  `cancelUnanswerableConflicts` skips `ask` jobs of external origin while
  the process is not draining. The dialog stays in Files (architecture
  §13). Draining still cancels them, so the process can always end.

Opening a window unasked is a UI decision; see §6, question 1.

### 3.4 Starting Files for a submit

`rediwm-files --service`: claims the endpoint like any launch (handing
over to a running process is a no-op, it just exits) and then runs with no
window. The no-window exit rule gains one condition: stay while any
endpoint connection holds an external consumer slot, and for
`service_start_grace_ms` (10 s, the endpoint's idle timeout) after a
`--service` start, so the submitter has time to connect. After that the
usual rule (work idle and no torrent) applies.

### 3.5 Authorisation and limits

* Same uid, private runtime directory, umask 0177: unchanged.
* **`SubmitJob` refuses sandboxed peers** (`INVALID_REQUEST`,
  "Not allowed"), fail closed: a peer that exited or cannot be seen is
  refused, as the compositor IPC does. `detectSandbox` in `ipc/server.zig`
  moves to a shared module (e.g. `platform` or `system_monitor`) so both
  use one check. Pause, resume, cancel and subscribe stay open to the
  shell as today.
* Lines: today 16 KiB, which a Desktop multi-selection exceeds. Raise the
  limit for requests to 256 KiB with the line buffer grown on demand up to
  it (not a fixed 256 KiB per connection), and cap `max_submit_sources` at
  1024. A longer selection is the client's to split into several jobs.
* At most `external_submit_capacity` submits queued at once, and the live
  table's 64 jobs as for windows.

### 3.6 Clients

* A small shared client module (`src/files_link/`, not compositor code):
  connect, `SubmitJob`, `Subscribe` and filter own job ids, bounded
  buffers, non-blocking. `transfers/client.zig` keeps its own event-loop
  glue and uses the module's wire helpers.
* Desktop uses it from its worker thread, which keeps `desktop/AGENTS.md`'s
  rule (no compositor dependency) and already spawns programs: when the
  socket is missing it spawns `rediwm-files --service` and hands the pid
  to `app_scope.place` like any launch, then connects.
* Desktop's own `cp -R -n`, `gio trash` and move code go once Desktop
  submits; `link` stays (a symlink is not a transfer) and `delete` already
  uses the Files helper.

## 4. Phases

Each phase is one PR from `feat/files-io-api`, checked on the user's
machine before the next.

1. **Submit.** Wire parsing and validation (`SubmitJob`, all five
   operations, `conflicts`), the external submit ring, routing with the
   consumer id, the `job_id` answer, sandbox refusal and limits. Tests:
   wire tests in `io_endpoint_tests.zig`; Service tests for routing,
   reservation and the ring; an endpoint test submitting a copy with no
   window registered.
2. **Lifetime and conflicts.** `--service` start and the exit rule;
   coordinator-side `skip`/`rename`/`cancel`; `ask` opening a window with
   no window open; draining still cancelling. Tests: coordinator tests for
   each policy, headless `ask`; a `tests/files_io_api.py` integration run
   (headless session, `REDIWM_FILES_DEVICES=0`, scratch XDG dirs) that
   starts Files with `--service`, submits, closes the client mid-copy,
   opens and closes a window mid-copy, and checks the filesystem.
3. **Hardening.** Malformed, oversized and many-source requests,
   connection floods, two clients submitting at once, cross-filesystem
   move (tmpfs to the test dir), duplicate naming and no-overwrite,
   cancellation with partial results, and the existing Files suites.
   Architecture §12/§13 and Files `AGENTS.md` updated. Then the PR to
   `oxydizer/rediwm`.
4. **Desktop.** `files_link` in the Desktop worker; Ctrl+drag duplicate,
   folder and Home drops, Trash through the service (desktop-dnd plan
   phases 4–6 continue from there).

## 5. Validation (to fill in as phases land)

Required each phase: `git diff --check`, `zig build test-files`,
`zig build test`, `zig build`, `zig build -Doptimize=ReleaseSafe`, plus the
integration tests touched. Record actual results here, and compare
failures against a worktree of the base commit before calling them
regressions.

| Phase | Checks run | Result |
| --- | --- | --- |
| 0 (this plan) | `git diff --check` | clean; docs only, nothing built |

## 6. Open questions for the user

1. **`ask` with no window open:** is it right that Files opens a window on
   the job by itself? The alternative is that Desktop shows the conflict
   (it would need the conflict details request over the endpoint and a
   `ResolveConflict` command), which is more API for a second dialog.
2. **Default policy for Desktop drops:** `ask` everywhere, or `rename` for
   Ctrl+drag duplicate (where a conflict cannot happen anyway) and `ask`
   for drops onto folders?
3. **Third-party move semantics** (a client that deletes after a `move`
   drop) stay with the desktop-dnd plan; this API does not change them.
