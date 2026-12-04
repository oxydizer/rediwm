# Files I/O API: external job submission

**Status:** Phases 0 to 3 implemented on `feat/files-io-api`; phases 1 to 2
checked on the user's machine (§8). Next: the PR to `oxydizer/rediwm`, then
Desktop (phase 4). Audited against upstream `master` at
`0712a5475fb3e8e2bd53751e6fca7533cd013a21` (2026-12-03).

**Goal:** Desktop (and later other RediWM components) submit copy, move,
duplicate, trash and delete to the Files I/O service instead of running
their own transfers. One filesystem operation engine for the session.
Desktop drag and drop (`docs/plans/desktop-dnd.md`, branch
`feat/desktop-dnd`) is the first consumer and resumes once this lands.

**Decisions taken (2026-12-03):**

* Conflicts are always answered in Files' own conflict dialog. With no Files
  window open, Files shows that dialog alone, without its browser window
  (§4).
* Desktop submits everything with `conflicts: "ask"`.
* `files-io-ipc-contract-deferred.md` is a draft, not a constraint. §3 below
  replaces it as the endpoint's contract; what it drops and why is in §3.9.

## 1. What exists (audit)

Read with `files-io-service-architecture.md` §2–§6 and §12–§14 and
`files-io-threading-and-ownership.md` §10–§11.

**Service.** One Service and one Coordinator per Files process
(`files/main.zig` `run`), created before the first window and drained after
the last. Windows submit through `Handle.trySendOwned` into bounded command
rings; the coordinator owns the Manager, Runtime, ledger and executors;
state comes back as copied `JobRecord`s in the job table, read by cursor.

**Submission path today (window).** `app_transfers.submitTransfer` builds an
owned `TransferRequest` (`io_service_commands.zig`) with a `submit_tag` and
sends `submit_job`. The Service reserves a live slot and, for a window, an
outcome slot (`io_job_table` `reserveSubmit`). The coordinator's
`handleSubmit` creates the record at once in `planning` with
`origin_window_id`, plans on a task (`io_transfer_plan.zig`) and executes
on the operation pool. Delete, trash and empty-trash are `.deletion`
payloads (`io_coordinator_deletions.zig`). Every admitted submit ends as a
record (a `failed` one carries the rejection).

**Job ids come from three counters:** `Manager.createJob` for transfers and
archives, the coordinator's `next_deletion_id` from `deletions.id_base`,
and `torrent_job_base` (1 << 48) for downloads. All are assigned on the
coordinator thread, after admission.

**Duplicate already exists.** A copy whose source lands on itself gets a
unique name (`ops.generateUniqueName` in `io_transfer_plan.zig`): copying
into the source's own folder is a duplicate.

**Endpoint (S6).** `io_endpoint.zig` serves
`$XDG_RUNTIME_DIR/files-io-<hash of WAYLAND_DISPLAY>.sock`: NDJSON,
version 1 (`io_endpoint_wire.zig`). Private directory checked, umask 0177,
peer uid checked on accept. Commands: `OpenWindow`, `Subscribe`,
`PauseJob`, `ResumeJob`, `CancelJob`, `MoveTorrentToTrash`,
`DeleteTorrentPermanently`. Limits: 8 connections, 16 KiB lines, 4 external
consumers, 16 queued external controls, 1 MiB / 30 s subscriber
backpressure, 10 s idle timeout for non-subscribers. **No submit command.**
The compositor's `src/transfers/client.zig` (Transfers panel) is its one
client today.

**Lifetime.** With no window the process stays while
`Service.isWorkIdle()` is false or a torrent is active, then exits
(`main.zig`, the `windows.items.len == 0` branch). Closing the last window
during a transfer does not stop it. **Files cannot start without a
window:** `run` always opens one.

**Conflicts.** One FIFO conflict queue in the Manager; its head shows on its
record as `pending_conflict`. Once the origin window is gone the record has
`conflict_orphaned` and any open window adopts the dialog
(`app_transfers.zig`). "Apply to all" is window-side. **With no window open,
`cancelUnanswerableConflicts` cancels the conflict on the next coordinator
pass.** The dialog itself is painted by `App` methods
(`app_paint.zig`, `app_dialogs.zig` `openServiceConflictDialog`) inside a
Files window, with details from the `conflict_details` request
(`io_requests.ConflictDetails`: conflict id, job id, destination path,
`can_merge`).

**Desktop today.** `desktop/watcher.zig` (worker thread) copies with
`cp -R -n`, moves with `renameNoReplace`, trashes with `gio trash`, links
with `symlink`, deletes through `files/ops.deleteItems`. The worker already
spawns programs and hands pids to the main loop for `app_scope.place`.
`desktop/AGENTS.md`: App and worker never depend on the compositor.

## 2. Direction

Architecture §12 names "a second program needs to submit jobs" as a trigger
for the deferred out-of-process service. Desktop is that program, but it
needs only what the in-process service already gives: jobs that outlive
every window, any client can watch and control them, one engine. A separate
process would add surviving a Files crash, a journal and restart recovery,
which nobody needs here. So the work is: a submit command on the existing
endpoint, a windowless start, and a standalone conflict dialog. The Manager,
planner, executors and job table stay as they are.

## 3. The endpoint contract, version 1

The endpoint already speaks version 1 with the Transfers panel. Everything
below is additive: the panel keeps working unchanged.

### 3.1 Principles

1. **Clients state intent; Files owns every decision.** A client says what
   should happen and how conflicts are to be handled. It never answers a
   conflict, never sees conflict internals and never picks a destination
   name. Anything that needs a person goes to Files' own dialog.
2. **Jobs belong to the Files process.** Not to a window, not to a
   connection. Disconnecting, or closing every window, changes nothing for
   accepted work.
3. **Answers are immediate.** A request is answered on the next endpoint
   pass with a final result, never "wait for an event to learn your id".
4. **Bounded everywhere.** Every buffer, queue and list has a stated limit,
   and the limits are told to the client (`Hello`).

### 3.2 Framing and envelope

Unchanged from what is deployed: one JSON object per line, `version`, `id`
(the client's correlation string, at most 128 bytes), `command`, `params`;
answers carry `result` or `error {code, message}`; events carry `event` and
no `id`. Unknown fields are ignored in both directions, which is what lets
the contract grow without a version bump.

### 3.3 `Hello` (new)

Optional, first request on a connection. Answers what this Files supports:

```json
{"result":{"protocol":1,
  "operations":["copy","move","duplicate","trash","delete"],
  "conflict_policies":["ask","skip","rename","cancel"],
  "limits":{"max_line":262144,"max_sources":1024,"max_path":4096,"max_live_jobs":64}}}
```

A client checks `operations` instead of guessing from a version number. A
later addition (archive extraction, `link`) is a new entry here, not a new
protocol version. A version bump is kept for changes that break a client.

### 3.4 `SubmitJob` (new)

```json
{"version":1,"id":"7","command":"SubmitJob","params":{
  "operation":"move",
  "sources":["/home/u/Desktop/a.png","/home/u/Desktop/b"],
  "destination":"/home/u/Pictures",
  "conflicts":"ask",
  "tag":"desktop-drop-41"}}
```

| `operation` | Engine request | `destination` |
| --- | --- | --- |
| `copy` | `TransferRequest{ .mode = .copy }` | required, a folder |
| `move` | `TransferRequest{ .mode = .move }` | required, a folder |
| `duplicate` | `copy` into the sources' common parent | none; all sources share one parent |
| `trash` | `DeletionRequest{ .kind = .trash }` | none |
| `delete` | `DeletionRequest{ .kind = .delete }` | none |

* `conflicts` (copy, move, duplicate): `ask` (default), `skip`, `rename`
  (keep both), `cancel` (end the job at the first conflict). There is no
  standing `replace` or `merge`: overwriting is always a person's answer in
  the dialog.
* `tag`: optional, at most 64 bytes, echoed in the job's events. It lets a
  client that lost its connection find its job again in a snapshot, which
  is all the draft's idempotency keys were for.
* Checked in the parser, before the Service: absolute paths without NUL, at
  most `max_path`; 1 to `max_sources` sources, no repeats; `destination`
  not among them. Filesystem checks (existence, a folder into itself,
  permissions, symlinks) stay in the planner: the endpoint never stats.

**Answer:** `{"result":{"job_id":1234}}`. The id is assigned at admission
(§5.1), so the answer needs no wait for the coordinator. Later failures
(the planner rejecting a source, an I/O error) are the job's outcome, seen
in events, never a request error.

Request errors: `INVALID_ARGUMENT` (bad params), `UNSUPPORTED_OPERATION`,
`NOT_ALLOWED` (sandboxed caller, §3.8), `RESOURCE_LIMIT` (live table or
queue full), `SERVICE_BUSY` (draining).

### 3.5 Events: `Subscribe` with a scope

`Subscribe` stays as deployed (snapshot, then `jobs` events with changed
records; `removed` marks retirement). One optional parameter:

* `{"scope":"all"}` (default): every job, as the Transfers panel uses.
* `{"scope":"own"}`: only jobs this connection submitted. Desktop needs
  nothing else, and a quiet desktop pays for nothing else.

Records gain, additively: `tag`; `error`, the numeric `error_code` by name
(`io_coordinator_codes.RejectionCode`: `invalid_source`,
`destination_inside_source`, `nothing_to_transfer`, …); and, on the final
record of a transfer, `results`. Note: the engine gives a code only to
rejections today; a copy that fails on an I/O error (no space, read-only)
ends `failed` or `completed_with_errors` with no code, so `error` is absent
there. Classifying those is engine work, not contract work, and is left
for when a client needs it.

```json
"results":[
  {"source":"/home/u/Desktop/a.png","status":"done","path":"/home/u/Pictures/a (2).png"},
  {"source":"/home/u/Desktop/b","status":"skipped"}]
```

One entry per source (bounded by `max_sources`), `status` one of `done`,
`skipped`, `failed`, `cancelled`, with the final path when the item landed.
Without this a client cannot tell where a renamed copy went. Desktop needs
it to place dropped icons at the drop point and select them. The roots and
their destination names are in the job tree (`job.tree.roots()`); whether
each root's final state is kept until retirement is to be verified in
phase 1.

### 3.6 Controls

`PauseJob`, `ResumeJob`, `CancelJob` as deployed, for any job. No
`ResolveConflict` over the wire (principle 1). A client that wants the
dialog in front, for example after the user clicks a waiting job in the
Transfers panel, sends `OpenWindow` with `job_id`; that keeps its present
meaning.

### 3.7 Guarantees a client may rely on

These are the engine's existing rules, written down as part of the contract
and covered by the phase 3 tests:

* Nothing is overwritten without a person answering Replace or Merge in the
  dialog.
* No partial item appears under its final name: staging, then publication.
* A move between filesystems copies, publishes, and only then removes each
  source item. A failed or cancelled move leaves every source that was not
  published where it was.
* Cancelling keeps what was published and removes what was not.
* A job survives its client disconnecting and every Files window closing.
  It does not survive the Files process dying: a client sees the hangup,
  and the job is gone from the next snapshot. There is no journal.

### 3.8 Who may call

* Same uid and a private runtime directory, as now.
* **Mutating commands (`SubmitJob`) refuse sandboxed peers** with
  `NOT_ALLOWED`, failing closed when the peer has exited or cannot be seen,
  as compositor IPC does (`platform.peer.sandboxed`; the compositor keeps
  its own check, which also reads the app id for `[[sandbox_allow]]`).
  Reading and pause/resume/cancel stay as deployed.

### 3.9 What the draft had that this drops

| Draft | Here | Why |
| --- | --- | --- |
| `ResolveConflict` over IPC with conflict ids | Policy at submit; Files' dialog answers `ask` | A client would need conflict details, a dialog of its own and race handling with Files windows answering the same conflict |
| Idempotency keys, durable journal | `tag` echoed in records | Only a retry after a lost answer needs them; a tag in the snapshot answers that without storage |
| `Interrupted`, crash recovery | Jobs die with the process (§3.7) | No journal, so nothing to recover; stated instead of half-promised |
| Its own job states (`AwaitingInput`, …) | The Manager's states, as already sent | One state model |
| `ListJobs`, `GetJob` | The `Subscribe` snapshot | Same data; the snapshot is already bounded and consistent |
| UUID job ids chosen by the service | Integers, assigned at admission | Already used by the panel; admission-time ids make answers immediate |
| Version bumps for new commands | `Hello` capabilities | New operations without breaking clients |

## 4. The standalone conflict dialog

When a conflict with `ask` reaches the head of the queue and no Files window
is open, Files opens **a window that shows only the conflict dialog**: an
ordinary Files window in host mode (`App.conflict_host`,
`app_conflict_host.zig`), sized to the dialog, painting nothing but it.

* **One dialog, one implementation.** Instead of extracting the dialog into
  a second host (the first plan), the window already adopts orphaned
  conflicts (`checkConflicts`) and owns the dialog's drawing, keys, buttons
  and "Apply to all"; host mode only changes its size, its paint (the
  dialog alone), its title, and its end. The two cannot drift.
* **It is a service window.** It registers with the Service like any window,
  so the coordinator sees a window open and stops holding the conflict for
  one.
* **It follows the queue** and closes itself 1.5 s after nothing is left
  for it to answer. **Closing it answers Cancel**: left unanswered, the
  conflict would only bring the window back.
* **It defers to browser windows:** it opens only when no window is open; an
  open browser window adopts the conflict as before.
* **Draining** still cancels open conflicts, so the process can always end.
* **Raised with the submitter's activation token** (`SubmitJob`
  `activation_token`, the newest one kept by the Service), so it appears in
  front of the drop that caused it.

The coordinator holds an external `ask` conflict while the process is not
draining (`io_coordinator_policy.waitsForHost`) and tells the UI thread a
host window is wanted (`Service.conflictHostWanted`, which wakes it).

## 5. Engine-side changes

### 5.1 Admission-time job ids

The Service hands out ids at admission from the ranges that exist today
(transfer and deletion counters move from the coordinator to the Service;
torrents keep theirs), and passes the id in the command. `Manager.createJob`
and `submitDeletion` take the given id instead of counting. Windows gain
the same immediate id; their `submit_tag` matching keeps working unchanged.

### 5.2 External submits

* A `SubmitJob` connection takes an external consumer slot (one slot covers
  submit and subscribe); its consumer id is the job's `origin_window_id`.
  That id is never a window, so the job's conflicts are orphaned from the
  start, which is what lets any browser window or the standalone dialog
  answer them.
* External consumers keep `has_outcomes = false`: a submit reserves only a
  live slot.
* A bounded ring for external submits (`external_submit_capacity` 8) beside
  `external_controls`, drained in turn with the window rings.
* The job keeps its conflict policy; `skip`, `rename` and `cancel` are
  answered by the coordinator through the `resolve_conflict` path before
  `cancelUnanswerableConflicts` runs. Windows submit `ask`.
* Disconnecting detaches the consumer and nothing else.

### 5.3 Windowless start

`rediwm-files --service` claims the endpoint like any launch (a running
process makes it exit at once, and nothing is sent to it) and runs with no
window. The no-window exit rule gains two conditions: stay while a
connection that has submitted jobs is open, and for 10 s after a
`--service` start so the submitter can connect. Then the usual rule
applies. Only submitters count: the Transfers panel stays connected and
must not keep Files alive. So a submitter closes its connection once its
jobs' final records (and results) have arrived.

### 5.4 Limits

Request lines up to 256 KiB, the line buffer growing on demand (not a fixed
256 KiB per connection); `max_sources` 1024. A larger selection is split by
the client into several jobs.

## 6. Clients

* **`src/files_link/`**, a small non-compositor module: the wire types and
  a non-blocking connection (`Hello`, `SubmitJob`, `Subscribe` with
  `own`), bounded buffers. `transfers/client.zig` keeps its event-loop glue
  and moves to the shared wire helpers.
* **Desktop** uses it from its worker thread, keeping `desktop/AGENTS.md`'s
  rule. With no socket, the worker spawns `rediwm-files --service`, hands
  the pid to `app_scope.place`, waits for the socket (inotify, bounded),
  then connects. Its `cp -R -n`, `gio trash` and rename-based move go;
  `link` stays (a symlink is not a transfer).

## 7. Phases

Each phase is one PR from `feat/files-io-api`, checked on the user's machine
before the next.

1. **Submit.** Done (commits `b7cca98`..`01ccc69`): admission-time ids;
   `Hello`; `SubmitJob` with all five operations and policies; the external
   ring and routing; `scope: own`; `tag` and `error` in records; sandbox
   refusal and the new limits. Tests: `io_service_tests` (routing, ids),
   `io_coordinator_policy_tests` (each policy, with and without a window),
   `io_endpoint_submit_tests` (wire rules, whole jobs through a real
   endpoint with no window). Found and fixed on the way: `isTorrentJob`
   counted deletion and failed-submit ids as downloads, so pause and cancel
   of a delete, trash or empty-trash job went to the torrent bridge and were
   dropped (`b7cca98`, with a test that fails without the fix).
   **1b:** per-source `results` on the final record, done. The Manager keeps
   each root's operation (state, and the destination a rename sets) until the
   job retires, so the coordinator builds the list when the job ends
   (`io_coordinator_results.zig`, `io_manager_outcomes.zig`) and the Service
   keeps it (`io_job_results.Store`: 32 jobs, 4 MiB) until the submitting
   connection sends the final record, once; a closed connection's are
   dropped. A root's status is `failed` if anything under it failed, else
   `cancelled` if anything was, else its own operation's. The compositor
   keeps its own `detectSandbox`: it also reads the Flatpak app id to match
   `[[sandbox_allow]]`, which Files, with no allowances, does not need.
2. **Windowless operation.** Done:
   `--service` and its exit rule (§5.3, plus: stays while a connection that
   submitted is open); the conflict host window (§4). Tests:
   `io_coordinator_policy_tests` (an external `ask` is held, a host is
   wanted, a window answers it). A repository integration test
   (`tests/files_io_api.py`) is left for phase 3, with the rest of the
   hardening.
3. **Hardening.** Done: `io_endpoint_submit_tests` covers malformed lines,
   the connection limit, two clients at once (each gets only its own
   results), a move across filesystems (`/dev/shm` to the scratch folder,
   skipped where they are one filesystem), repeated duplicates (`(1)`, then
   `(2)`), and `io_service_tests` the external queue's limits; oversized and
   many-source requests were covered in phase 1, no-overwrite in the policy
   tests. The conflict window is raised with the submitter's
   `activation_token`. Architecture §12–§13 and Files `AGENTS.md` updated.
   Not covered by tests: cancellation with partial results and refused
   (sandboxed) peers, which need a permission-limited user and a Flatpak;
   and a repository integration test of the conflict window, which needs a
   compositor that runs headless tests (checked by hand on the user's
   machine instead).
4. **Desktop.** `files_link` in the Desktop worker; Ctrl+drag duplicate,
   folder and Home drops, Trash through the service. The desktop-dnd plan
   continues from there.

## 8. Validation (filled in as phases land)

Required each phase: `git diff --check`, `zig build test-files`,
`zig build test`, `zig build`, `zig build -Doptimize=ReleaseSafe`, plus the
integration tests touched. Record actual results here; compare failures
with a worktree of the base commit before calling them regressions.

| Phase | Checks run | Result |
| --- | --- | --- |
| 0 (this plan) | `git diff --check` | clean; docs only, nothing built |
| 1 | `git diff --check` | clean |
| 1 | `zig build test-files` | 900 passed, 8 skipped, 1 failed: `dirsize: an unreadable folder gives a partial result`, which fails on unchanged `master` in the same container because the tests run as root (root reads every folder) |
| 1 | `zig build test-platform`, `zig build test-transfers` | 43 of 43 passed |
| 1 | `zig build files` (Debug and ReleaseSafe) | builds |
| 1 | `zig build <step>` for every program (wlroots 0.20.2 built from the user's tarball) | all build; `rediwm` also in ReleaseSafe (no `REDIWM_TEST_` strings, no `gdk_pixbuf_*` imports). The `pdf` step crashes Zig's build runner in this container while compiling `src/pdf/sandbox.c` with `-fno-llvm`, untouched by this branch |
| 1 | `zig build test` with the PDF test step left out locally (not committed) | 97 of 99 steps; the only failure is the Files run's root-only `dirsize` test above |
| 1 | Real `rediwm-files` under Weston's headless pixman backend (rediwm needs a DRM device the container lacks), driven over `files-io.sock` | Hello; copy with `rename` policy and no window answering (`photo (1).txt`, original kept); duplicate; delete; a bad request refused; a 256 MiB copy finishing after its client disconnected; another client's `own` scope not seeing it. All passed |
| 1b | `zig build test-files` | 902 passed, 8 skipped, 1 failed (the root-only `dirsize` test) |
| 2 | `zig build test` (PDF step left out locally, as above) | 97 of 99 steps, 348 of 348 tests; the only failure is the root-only `dirsize` test |
| 2 | Real `rediwm-files` under Weston headless | `--service` with no submitter exits after 10.1 s; a second `--service` exits in 0.1 s sending nothing; an `ask` conflict with no window open makes a window open and ask about it, and the job waits instead of being cancelled |
| 2 | User's machine (Arch, real session): `zig build test-files`, `zig build test`, `zig build` | all pass (906 Files tests, 0 failed) |
| 2 | User's machine: `--service`, a copy onto an existing name, no Files window open | the conflict window opened and asked; Skip answered it; `results` said `skipped`; the existing file was kept. An earlier attempt reported `done` without writing; not reproducible here (ext4, tmpfs, umask 077) and most likely served by another Files process, since a branch build and the installed one share the display's socket |
| 3 | `zig build test-files` | 907 passed, 8 skipped, 1 failed (the root-only `dirsize` test) |
| 1 | Runtime in a rediwm session | **not run**; nothing a user sees changes yet (no client submits until phase 4) |

## 9. Open points

1. **Third-party move semantics** (a client that deletes after a `move`
   drop) stay with the desktop-dnd plan; this API does not change them.
2. **`results` retention:** settled in phase 1b (the Manager keeps it until
   retirement).
