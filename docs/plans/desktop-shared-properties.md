# Shared Desktop Properties

Status: Desktop Properties implementation merged in PR #186 at 5010e08f3c79d43385164d48a9b50ef2810e9d5f. Phases 3.1–3.4 are integrated; Phase 3.5 hardening and the full Phase 4 release qualification remain in progress on `hardening/desktop-properties`.
Base: master at 5010e08f3c79d43385164d48a9b50ef2810e9d5f.
Reference: fix/desktop-inbound-dnd:docs/plans/desktop-files-integration.md.

## Scope and invariants

Desktop hosts Files' actual properties.State and properties_card rendering. Preserve separate Trash Properties, existing opening policy, DnD, deletion and Open With. Keep hardening scoped to shared Properties lifecycle, ownership, tests and documentation.

## Phase 1 — dependency audit

Read root, Desktop and Files AGENTS.md. Trace Files app_dialogs, app_requests, folder-size scheduling, service request ownership, properties.State and permission targets. Trace Desktop worker, wake fd, prompt geometry, paint, pointer, keyboard, dismissal and destruction. Verify build module dependencies. Record the precise host contract before wiring it.

## Phase 2 — asynchronous host adapter

Introduce a dedicated desktop/app_properties.zig adapter. Snapshot selected ordinary paths independently of icon refresh; exclude virtual Home/Trash from ordinary selection unless existing semantics explicitly support them. Use State.init or initSelection off the compositor thread. Reuse existing metadata and permission helpers, including pinned inode identity, no-follow semantics, mixed permission bits and result reporting. Audit existing worker/request infrastructure before choosing transport; do not introduce another Files service. Reuse folder-size machinery with matching partial/exact semantics. Own request paths, descriptors, preview pixels and result allocations independently of dialog lifetime. Correlate replies with generation and operation identity; discard and release stale replies. Cancellation and destruction must not join a scanning thread on the compositor. Wake main only through a valid lifetime-managed endpoint. Add regression tests for stale replies, replacement inodes, pending permission requests and shutdown.

## Phase 2a — executor ownership and retirement (approved 2026-12-04)

### Audit and decision

The external Files socket endpoint exposes transfer jobs, not internal Properties requests. Desktop Transfers is not a metadata executor. Reuse files/io_requests.zig create, execute and Reply.destroy for metadata and permission work; retain only Desktop-specific generation, preview and presentation ownership in app_properties.zig. Replace redundant ownership code from the initial adapter. Preserve existing pinned-inode permission semantics and result reporting. Do not add a second Files service or expand IPC.

### Ownership and dispatch

- Introduce desktop/properties_executor.zig: one lazily started, heap-allocated executor per Desktop instance, independent of the watcher and dialog. It owns its thread, bounded request/reply storage, synchronization and eventfd. It must not borrow App, Desktop, Worker, icon arrays or dialog state. Verify allocator and std.Io lifetime and thread safety before use.
- App owns the visible properties.State and generation/operation IDs. Requests own paths and duplicated permission descriptors via shared request machinery. Preview pixels are independently owned. Transfer successful reply state exactly once; destroy stale or abandoned replies.
- Metadata and permission work runs off the compositor thread. Reuse dirsize.Pool for asynchronous totals, with independently owned jobs and nonblocking retirement. Preserve partial/exact totals and cancellation. Never hold queue locks during filesystem calls or joins.
- Bound outstanding requests and replies; supersede obsolete queued metadata, cancel obsolete size jobs, allow one outstanding permission operation per dialog, and reject overload visibly without waiting. Reserve completion capacity before accepting mutations; accepted permission work must not be silently discarded. A running syscall may not be cancellable. Report failures even if the originating dialog is closed; never apply a stale reply to a newer dialog.
- Give the executor its own eventfd. Register a compositor event source only while the host is alive; remove it before retirement. Keep the fd valid until all producers have stopped. Drain completions on the main thread, and arrange size-progress repaint without borrowing the watcher wake fd.

### Retirement contract

- Close dialog: invalidate generation, release visible state and cancel size demand. Do not stop or join the executor.
- Reopen: new generation; stale results are freed. Accepted permission changes finish safely against the original identity.
- Desktop destruction: remove event source, stop accepting requests, discard obsolete read work, preserve accepted mutations, request stop and hand executor and size helpers to a process-level reaper. No compositor-thread join. Re-enable creates independent state.
- Reuse files/reaper.zig with a narrow guaranteed nonblocking handoff extension. Existing Reaper.hand may synchronously finish on allocation failure or stopping; that path is forbidden for these helpers on the compositor thread. Reserve retirement capacity before starting each helper (including size pool), or use an equivalent allocation-free reserved handoff. Verify reservation ownership, release on failed initialization and shutdown ordering. Never fall back to synchronous cleanup on the live compositor.
- The reaper owns retired helpers until joins and resource cleanup finish. Existing FIFO retirement can be delayed by a stuck helper; document and test resource retention/backpressure. Do not claim that cooperative stop interrupts a hung syscall.
- Final process shutdown policy: drain the Server-owned reaper after display teardown and before the std.Io provider is destroyed. This deliberately permits an indefinite wait for a hung syscall at final exit; Desktop disable/re-enable never joins Properties helpers. Revisit bounded exit separately if required.

### Implementation gates

1. Verify build dependencies, shared request executor compatibility and process-level reaper integration; coordinate any shared lifecycle edits with Open With.
2. Implement reserved retirement and test allocation failure, stopping, and startup failure paths.
3. Implement bounded executor, stale-result disposal, wake ownership, accepted permission completion and nonblocking destruction; use deterministic blocked-worker tests.
4. Integrate directory sizes and shared widget; remove legacy ordinary Properties only after parity.
5. Validate close/reopen, repeated Desktop destruction/recreation, late replies, fd lifetime, queue saturation, inode replacement, partial permission failures, size cancellation and compositor responsiveness while a worker is deliberately stalled. Run existing Files and Trash regression suites and builds.

No DnD, deletion, MIME/opening policy, Open With or broad compositor lifecycle changes are in scope.

## Phase 3 — widget integration (approved)

### 3.1 — Executor lifecycle

Establish compositor-level retirement ownership, with a lifetime above Desktop. Lazily start the executor, register its eventfd with the Wayland event loop, drain completions on the main thread, and remove the event source before retirement. Test destruction and recreation with outstanding requests. Final shutdown drains after display teardown; a blocked syscall can delay process exit. Do not confuse cooperative cancellation with interruption of a blocked syscall.

Gate: no new synchronous joins during Desktop destruction, dangling callbacks or use-after-free. Existing unrelated watcher teardown is outside scope.

Headless lifecycle harness (2026-12-05, **passed** in a fresh ReleaseSafe worktree at the pre-merge feature commit):
`python3 tests/desktop_properties_lifecycle.py` toggles real Desktop creation/destruction
12 times in each of two isolated compositor sessions, then terminates with a
Desktop still active. The explicit `REDIWM_TEST_DESKTOP_PROPERTIES_LIFECYCLE`
hook submits a harmless metadata request for `/` at Desktop creation:
`active` tests Wayland completion dispatch and `paused` leaves a queued read
for destruction to cancel. The harness checks one server-owned reaper per
process, balanced Wayland event-source registration/removal, bounded FD/thread
counts, callbacks in active mode, zero completed reads in paused mode and
normal final shutdown. The lifecycle harness itself uses a cooperative barrier.
Separate deterministic non-cooperative barriers now cover both the directory-
size pool and metadata executor. Their tests verify that each reserved reaper
handoff returns while the reaper is blocked joining the worker. Neither test
simulates a kernel thread blocked inside a real filesystem syscall;
a FUSE/hung-mount qualification remains pending. The temporary hook is gated by
explicit `REDIWM_TEST_DESKTOP_PROPERTIES_*` environment variables and must
remain isolated from normal runtime behavior until removed or explicitly
retained for release testing.

### 3.2 — Shared widget rendering

Snapshot selected ordinary paths and icon previews. Submit asynchronous metadata requests and adopt the returned Files properties.State exactly once. Reuse shared widget geometry, rendering and theme styling, including Desktop's separate overlay layer. Handle loading, failures and stale responses. Preserve Trash Properties independently.

Gate: first visual comparison of Desktop and Files Properties, including theme and scale. Do not claim interaction parity yet.

### 3.3 — Input and interaction

Route pointer motion, clicks, scrolling, keyboard navigation, window dragging, Escape and dismissal through shared widget methods. Preserve focus, outside-click and damage semantics. Open uses the snapshot path and existing Desktop launch interface, without changing application resolution. All dismissal paths invalidate generations and release visible state.

Gate: widget interaction parity with Files, including keyboard and pointer behavior.

### 3.4 — Permissions and directory sizes

Reuse Files permission requests, pinned-inode protection, mixed-selection handling and dirsize.Pool. Accepted mutations survive dismissal safely; stale failures are reported without changing newer dialogs. Cancel obsolete size demand and retire helpers without blocking the compositor. Preserve partial and exact totals.

Gate: correct behavior for regular files, directories, symlinks, broken links and multiple selections, including denied permissions and inode replacement.

### 3.5 — Cleanup and release hardening

The obsolete small-popup Properties fallback has been removed from Desktop painting; ordinary Properties now has one shared-widget rendering path. Desktop AGENTS.md records the shared widget, executor, scanner and reaper ownership boundaries. Remaining work is release qualification: inspect any other redundant adapter/input paths, verify Files and Trash regressions, run the Phase 4 matrix, and complete live testing.

#### Stalled-worker qualification

The existing headless lifecycle harness exercises a cooperative scanner barrier: Desktop teardown requests stop, the worker wakes, and the process reaper joins it. That verifies the handoff path but does not model a worker that cannot respond to cancellation.

A deterministic non-cooperative barrier now holds a dequeued directory-size job until the test explicitly releases it. The regression test cancels the job, requests pool stop, hands the pool to the reserved reaper slot, and verifies that the handoff returns while the reaper is still blocked joining the worker. It then releases the worker and verifies that retirement completes. This proves the ownership/handoff contract under a stalled worker; it is not a kernel-level blocked syscall or a FUSE/hung-mount test. The real filesystem-syscall case remains an explicit qualification limitation.

The executor now also has a focused descriptor-ownership regression: it
creates an owned permission request from an open descriptor, closes the
originating descriptor (as dialog teardown does), verifies the request's
duplicate remains valid, then verifies request destruction closes that
duplicate. This checks the request boundary's fd ownership independently of
permission mutation behavior. The end-to-end accepted chmod regression at
`367e5724` now passes: the executor accepts an operation while paused, the
original Properties state closes, the pathname is reused for a replacement
inode, and the completed operation updates only the pinned original inode.
The replacement retains its prior mode. This regression runs in the ordinary
compositor test target without importing the whole Files test root.

Architectural boundaries: Desktop owns presentation and input; Files owns widget behavior and filesystem semantics; the executor owns asynchronous requests; the reaper owns retired resources. No duplicate widgets, second Files service, IPC expansion or unrelated refactoring.

### Final release gate (2026-12-05)

The hardening branch was reconciled with `origin/master` and its changed
Zig adapter formatted, then qualified locally at `13c23418`. Debug `zig
build test`, Debug and ReleaseSafe production builds, and the Desktop
Properties lifecycle harness all passed. The lifecycle harness verified 12
active reload cycles, 12 paused reload cycles, shutdown drain and event-source
teardown. `git diff --check` passed; the worktree was clean on push.

ReleaseSafe `zig build test -Doptimize=ReleaseSafe` did **not** pass overall:
the known, separately tracked `connection_tests.test.signal handler
registration, duplicate prevention, and unregistration` D-Bus test failed
(20 passed, 1 failed in that test group). All reported Files tests passed
(937 passed, 5 skipped), as did the separate 715-test group (2 skipped).
This is an explicitly accepted pre-existing exception, not a green
ReleaseSafe suite result.

Live Desktop-versus-Files visual parity was waived by maintainer agreement.
A genuinely blocked kernel filesystem syscall/FUSE mount remains unqualified;
existing deterministic barriers instead verify safe nonblocking retirement.
GitHub Actions on the final branch head must still complete before merge.

## Phase 4 — verification

Automated fixtures: regular files, directories, symlinks, broken symlinks, multi-selection, mixed permissions, denied permissions, inode replacement, asynchronous totals, stale replies, dismissal and destruction during pending work. Check existing Files and Trash Properties regressions. Run zig build test, zig build test-files, zig build, zig build -Doptimize=ReleaseSafe, zig fmt --check on changed Zig files and git diff --check. Record actual results; do not claim unrun tests. Live compare Desktop and Files on disposable fixtures, including scaling, scrolling, Tab/Shift-Tab, Escape and Open. Update Desktop AGENTS.md with verified architecture. Commit on feature branch and provide pull instructions; no merge.

## Checkpoints

- Plan committed before implementation.
- Adapter and ownership tests before UI migration.
- UI migration and legacy removal.
- At `367e5724`: local `zig build test` passed (including 937 Files tests with 5 skipped, plus 713 tests with 2 skipped); `git diff --check` passed. The earlier baseline at `58626e3a` passed `zig build test-files`, Debug and ReleaseSafe production builds, and the Desktop lifecycle harness. Live Desktop-versus-Files validation remains pending.
