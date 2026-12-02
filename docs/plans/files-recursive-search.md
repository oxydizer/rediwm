# Files recursive search

## Goal

Extend RediWM Files search beyond the current directory while preserving
the existing lightweight current-folder search.

The Search toolbar control becomes a split button. Its primary segment
retains the existing search-field toggle behaviour. Its dropdown selects
the search scope:

- This folder only
- This folder and subfolders

The selected scope is a persistent Files preference, shared across
windows and retained across application restarts.

## User experience

### Search control

- Keep the existing Search icon and primary action.
- Add a distinct dropdown arrow segment.
- The primary segment opens or closes the search field as it does today.
- The dropdown displays the two search scopes and indicates the selected
  scope.
- Selecting a scope updates the persistent preference immediately.
- The selected scope is visible through the menu's selection indicator.
- Opening the search field and typing uses the selected scope.
- Closing search clears the query and cancels active recursive discovery.

The split button must use shared geometry for painting and hit testing.
The two segments must remain independently clickable and work at narrow
and wide window sizes.

### This folder only

Preserve the existing behaviour:

- Filter the current directory's loaded entries by name.
- Keep the existing case-insensitive matching and locale handling.
- Do not start recursive filesystem discovery.
- Preserve existing selection, sorting, navigation and performance
  characteristics.

### This folder and subfolders

Search recursively from the directory that was current when the search
began.

- Include the root directory's immediate children and all descendants.
- Include files and directories.
- Include hidden entries.
- Match names using the existing case-folding rules.
- Show results incrementally while discovery continues.
- Display each result's parent path relative to the search root.
- Keep results in one search-results view rather than navigating into
  discovered directories.
- Keep the original search root stable for the lifetime of the search.

Changing the query must invalidate previous results and prevent late
worker replies from replacing results for the newer query.

## Result interaction

### Open

Normal activation retains file-manager semantics:

- Activating a directory opens it.
- Activating a file opens it through the existing association mechanism.

### Context menu: Open Containing Folder

Add **Open Containing Folder** to the context menu for recursive results.

The action must:

1. Capture the result's absolute parent directory and target identity.
2. Navigate to the containing directory using normal navigation history.
3. Wait for its listing to arrive.
4. Locate the target item in the resulting listing.
5. Select the target item.
6. Set keyboard focus to the item.
7. Scroll the item into view.

The action must handle a result that disappears or changes between
discovery and activation without selecting an unrelated entry.

The context menu action should be available only when a result has a
meaningful containing directory.

## Discovery architecture

### Source audit

- `header.zig` defines toolbar action geometry, glyphs and hit testing.
- `app_menu.zig` handles the Search action and existing dropdown menus.
- `app_listing.zig` applies the current in-memory name filter through
  `App.matches`.
- `worker.zig` owns the existing per-window directory listing worker,
  its wake descriptors, snapshots and nonblocking retirement contract.
- `app.zig` owns per-window state and preference loading/saving.
- `preferences.zig` stores Files-specific persistent preferences.
- `client_lifecycle.zig` and `reaper.zig` manage window and worker lifetime.

The existing listing worker produces the current directory snapshot.
Recursive search has different traversal, result and cancellation
requirements and must not silently turn normal directory listing into
recursive enumeration.

### Discovery architecture audit and decision

The recursive-search implementation must reuse RediWM's existing
concurrency and filesystem-safety infrastructure, but it must not reuse the
I/O Job discovery executor as a whole.

The existing implementation was audited on this feature branch:

- `io_workers.zig` provides the generic `WorkerPool(Task, Result)`: bounded
  accepted-work and completion capacity, nonblocking submission and result
  collection, eventfd wakeups, running-task visibility, and elastic workers.
- `io_discovery.zig` provides FD-relative directory anchors and cursors.
  `openat` uses `O_NOFOLLOW`, and entry inspection uses
  `AT_SYMLINK_NOFOLLOW`.
- `io_discovery_executor.zig` binds discovery to I/O `JobId`,
  `DiscoveryToken`, Manager `TreeIndex`, and the Job resource ledger.
  Its scheduling, cancellation and completion adoption are specific to
  transfer planning.
- `io_resource_ledger.zig` tracks Job-owned resource obligations. Search
  sessions are not I/O Jobs and must not be represented as such.
- `reaper.zig` retires per-window helpers without joining on the UI thread.
  The generic worker pool currently has a joining `deinit()`, not a separate
  nonblocking stop operation.

**Decision: use a search-specific scheduler and session model on top of the
generic worker pool, with a lightweight traversal API.**

Keep one process-owned, bounded search worker pool and independent
per-window search sessions. Do not create a separate thread pool for every
Files window. Each session owns its query, root, generation, cancellation
state, result model and UI wake descriptor. Worker tasks carry only owned
request data and stable session identity/generation; workers never retain
an `App`, window, widget or other UI pointer.

The process-owned pool is joined during process shutdown. Closing a window
invalidates its session generation and requests cancellation; in-flight
workers finish bounded units and their stale completions are discarded
without publishing into the closed window. This avoids per-window worker
joins and means the reaper is not the normal owner of search-pool threads.
If implementation later chooses per-window pools, it must first add a
nonblocking pool stop/retirement contract and hand those pools to the reaper;
never call the current pool `deinit()` on the UI thread.

#### Reuse boundaries

Reuse:

- `io_workers.WorkerPool` for bounded work/completion slots, eventfd wakeups,
  worker accounting and elastic worker management.
- The FD-relative traversal approach in `io_discovery.zig`: directory
  descriptors, `openat`, `O_NOFOLLOW`, and no-follow metadata operations.
- Existing platform wake primitives and the process/window lifecycle
  conventions.

Do not reuse:

- `io_discovery_executor.zig`'s Job scheduler, `DiscoveryToken`,
  Manager/TreeIndex reconciliation or transfer-specific failure handling.
- The I/O resource ledger's Job ownership records.
- The existing full `Cursor.nextBatch()` path unchanged.

#### Lightweight enumeration

The current `Cursor.nextBatch()` calls `inspectEntry()` for every entry.
That performs `fstatat()` and may call `readlinkat()` for symlinks before
the caller knows whether the name matches. Recursive search must not pay
that metadata cost for every nonmatching entry.

Add a search-oriented batch API that first returns the entry name and cheap
directory-entry information. Perform metadata lookup only when required to
classify an entry for safe recursion or to construct a matching result.
When `d_type` is unavailable or inconclusive, use an FD-relative
`fstatat(AT_SYMLINK_NOFOLLOW)`; never follow a symlink to decide whether
to recurse. Do not resolve canonical paths or stat entries merely to reject
a nonmatching name.

The traversal remains descriptor-relative. Open child directories relative
to their already-open parent with `O_DIRECTORY | O_NOFOLLOW`; do not recurse
into symlinks or special files. Treat permission failures and disappearing
entries as local traversal errors, not reasons to abandon the entire search.

#### Scheduling, cancellation and delivery

- Use bounded directory batches. A worker checks the session cancellation
  token before and after each batch and before publishing a completion.
- Tag every task and result with a stable session ID and monotonically
  increasing generation. The UI accepts a result only for the live session
  and current generation.
- Query replacement invalidates the old generation immediately. Old work
  must stop at the next cancellation check; late results are discarded.
- Keep outstanding tasks and worker-to-UI result delivery bounded by pool
  capacity. Apply completions in bounded UI-frame batches.
- Schedule fairly across active sessions so one very large tree cannot
  monopolize the shared pool. Limit in-flight work per session and measure
  concurrency on SSD, HDD, network and FUSE filesystems before tuning it.
- Publish matches as soon as possible; do not wait for traversal completion
  or a global sort.
- Keep traversal state proportional to active directory work, not every
  visited entry. The visible result model necessarily retains matches; its
  large-result policy (for example, a cap or incremental paging) must be
  decided and measured before claiming memory is bounded independently of
  match count.
- Workers own and release their directory descriptors and task allocations.
  Session state remains alive until all tasks referencing it have completed,
  or workers use independently owned cancellation state whose lifetime is
  guaranteed by the process-owned search service.

Do not introduce a persistent filesystem index in this feature.
Measure live traversal first.

### Results and UI model

Represent recursive results independently from the normal directory
snapshot. Preserve enough information to identify and revisit the
actual filesystem entry:

- Absolute path.
- Parent directory.
- Entry name.
- File type.
- Search-root-relative parent path.
- Stable identity information where available.
- Search generation.

Reuse existing file-row rendering and interaction where practical,
without pretending recursive results are entries in the current
directory snapshot.

Painting, hit testing, selection, keyboard navigation, context menus,
and scrolling must all use the same result ordering and geometry.

## Preference persistence

Extend `preferences.zig` with a search-scope preference.

Requirements:

- Default to **This folder only** for installations without a saved value.
- Preserve the selected scope across restarts.
- Migrate every currently supported preference-file version.
- Keep malformed or unsupported files on the existing safe-default path.
- Preserve all unrelated preference values.
- Save atomically using the existing preference-file mechanism.
- Synchronize updates across windows in the same Files process.
- Prevent a stale window from overwriting a newer scope selection.

The scope is process-wide user preference, not per-folder or per-tab
state. Search query, root, results and active worker are transient.

## Navigation and lifecycle

- Starting recursive search snapshots the current directory as its root.
- Changing directories ends the active search session and invalidates its
  generation.
- Closing the search field cancels discovery and clears transient results.
- Closing a window invalidates its session; no worker may retain or publish
  through a window or App pointer.
- Replacing the query invalidates the previous generation.
- Changing scope while search is active starts the corresponding search
  behaviour with the current query and root.
- Opening a result's containing folder exits the results view through
  normal navigation.
- Closing a window requests worker stop without joining on the UI thread.
- A worker must never publish into a destroyed window.
- Normal listing refreshes must not accidentally replace active recursive
  results with the current-directory snapshot.

## Implementation phases

### Phase 1: Preference and split-button foundation

- Add persistent search scope with backward-compatible preference migration.
- Handle shared preference updates across multiple windows.
- Implement split-button geometry, painting and independent hit targets.
- Add the scope dropdown and selected-state indicator.
- Keep current-folder search behaviour unchanged.
- Add focused preference and geometry tests.

### Phase 2: Recursive discovery

- Add a lightweight, no-follow name-enumeration API alongside the existing
  metadata-rich I/O discovery API.
- Implement a process-owned search service using `io_workers.WorkerPool`
  and per-window search sessions; keep it independent of I/O Jobs and the
  resource ledger.
- Add fair scheduling across sessions, bounded directory batches and
  bounded completion delivery.
- Implement atomic cancellation state, generations and stale-result
  rejection, including safe session teardown after window close.
- Integrate nonblocking UI wakeups and process-shutdown pool ownership.
- Add isolated traversal, cancellation, fairness, backpressure and lifecycle
  tests. Do not add per-window worker pools unless their stop/reaper contract
  is designed first.

### Phase 3: Search results view

- Add the recursive result model.
- Render names and relative parent paths.
- Integrate selection, focus, scrolling and keyboard navigation.
- Support normal file and directory activation.
- Verify that current-folder search remains unchanged.

### Phase 4: Context menu and navigation

- Add Open Containing Folder to recursive result context menus.
- Navigate through existing history machinery.
- Restore selection, focus and scroll after the destination listing loads.
- Handle disappeared and replaced targets safely.
- Add navigation and context-menu regression coverage.

### Phase 5: Integration and validation

- Add end-to-end search integration tests.
- Verify scope persistence across process restarts.
- Verify scope synchronization across multiple windows.
- Test rapid query replacement and cancellation.
- Test hidden entries, symlinks, permissions and disappearing files.
- Test large directory trees and bounded memory behaviour.
- Run focused Files tests, full Files tests, `zig build test`,
  Debug and ReleaseSafe builds, and `git diff --check`.

## Acceptance criteria

- Existing current-folder search behaves as before.
- Recursive search finds entries at every depth.
- Results arrive incrementally without blocking the UI.
- Changing queries never allows stale results to appear.
- Cancellation and window shutdown are nonblocking.
- Search scope persists across restarts and is synchronized across windows.
- Relative paths distinguish duplicate names.
- Open Containing Folder opens the correct directory and selects the
  original result.
- No recursive search path follows directory symlinks.
- No unbounded result queue or traversal memory growth.
- All relevant tests pass.

## Performance requirements

UI responsiveness is the primary performance requirement. Search throughput
must never be improved by making the desktop feel less responsive.

### Priority order

1. Keep the UI responsive under all search workloads.
2. Minimize time to the first visible matching result.
3. Maximize full-tree completion speed within the responsiveness budget.
4. Keep cancellation latency low, including during deep or wide traversal.

### UI responsiveness

- No filesystem traversal, directory enumeration, metadata lookup, blocking
  I/O, thread joins or worker waits on the Wayland/UI thread.
- Worker-to-UI delivery must be bounded; a fast producer must not create an
  unbounded queue or force the UI to drain an arbitrarily large backlog.
- Apply results in bounded batches with a strict per-frame processing budget.
- Rendering, sorting, selection updates and hit testing must not perform work
  proportional to the entire tree on every result arrival.
- Typing, cursor movement, window interaction, scrolling and repainting must
  remain responsive while recursive search is active.
- When throughput competes with responsiveness, reduce or defer search work
  rather than allowing search to monopolize CPU, storage or UI time.

### Search speed

- Optimize time to first visible match independently from total completion
  time.
- Publish useful matches as soon as they are found; do not wait for traversal
  completion or a global sort.
- Avoid repeated full-result sorting or rebuilding. Use an incremental
  ordering or batching strategy appropriate to the result view.
- Perform cheap name matching before optional metadata work. Do not stat or
  resolve entries unnecessarily just to reject a nonmatching name.
- Use controlled traversal concurrency. Parallelism must be measured and
  bounded so it accelerates storage without saturating CPU, memory or I/O.
- Keep traversal allocation, path construction and result retention bounded
  and avoid quadratic work as result counts grow.

### Cancellation and superseded work

- A changed query invalidates old work immediately.
- Workers check cancellation frequently enough that obsolete searches stop
  promptly, including while traversing large directories.
- Stale results are discarded without expensive UI processing.
- Cancellation must not wait for a full directory scan or an uninterruptible
  queue drain.

### Performance measurement

Measure these independently:

| Metric | Requirement |
| --- | --- |
| Input-to-visible feedback | Critical; typing must remain responsive |
| Time to first visible result | Critical; report separately from total scan time |
| Full-tree completion time | Optimize after responsiveness is protected |
| Cancellation latency | Critical; obsolete work must stop promptly |
| UI frame / event-loop impact | Must remain bounded during active search |
| Peak memory and queued results | Must remain bounded as tree size grows |

Benchmark small, medium and very large directory trees, including both deep
trees and very wide directories. Include workloads with few matches and many
matches so result delivery and rendering costs are visible. Record the
environment and tree shape when comparing performance.

Performance tests must distinguish traversal time from result publication,
UI application and rendering time. A fast scan that produces a long UI
backlog does not count as a successful result.

### Performance acceptance criteria

- Search never blocks the Wayland/UI thread on filesystem or worker activity.
- UI result application has a bounded per-frame work budget.
- Result delivery and retained traversal state are bounded.
- Time to first result is measured and optimized independently.
- Search remains responsive on very large and deeply nested trees.
- Query replacement and cancellation promptly stop obsolete work.
- No repeated whole-result rebuild or sort makes growth quadratic.
- Controlled concurrency improves measured completion time without
  degrading UI responsiveness.

## Scope boundaries

Not included:

- Persistent filesystem indexing.
- Searching file contents.
- Regex or advanced query syntax.
- Searching outside the current directory tree.
- Following directory symlinks.
- Background indexing when no search is active.

These can be considered independently after live recursive search is
implemented and measured.


## Initial hardening limits

The first live-search hardening pass uses explicit per-generation and
process-wide ceilings. These are safety limits, not performance targets;
measure representative SSD, HDD, network and FUSE workloads before tuning
them.

| Resource | Limit |
| --- | ---: |
| Directory depth below the selected root | 64 |
| Unique directories visited per search | 8,192 |
| Queued directories per search | 1,024 |
| Queued directories across the process | 4,096 |
| Unique directory records retained across the process | 32,768 |
| Directory-entry records inspected per search | 250,000 |
| Search wall-clock budget | 120 seconds |
| Retained matching results | 5,000 |
| Entries per worker batch | 128 |
| Completions processed per event-loop wake | 16 |

The worker pool starts with two workers, grows to at most four, and accepts
at most sixteen outstanding tasks/results. Result draining is capped at one
full pool capacity so a coalesced eventfd notification cannot strand an
already-completed backlog without another wake.

Depth, path length, per-session and process-wide directory-count,
queue, entry-count and elapsed-time limits terminate the generation as
incomplete and preserve matches already published. The process-wide
directory-record budget includes both queued and already-dispatched paths;
records are reclaimed when a session generation is replaced or cancelled. The final entry batch is trimmed to the exact remaining entry
budget. Directory discovery remains descriptor-relative and uses
O_NOFOLLOW; symlink directories are not traversed.

The wall-clock budget is checked when a worker completion reaches the UI
thread. It cannot preempt a filesystem syscall already in progress; worker
units remain bounded to one directory batch, and cancellation is checked
before and after each batch.

Each search generation retains its selected root path and pins the root's
device/inode identity when its first worker opens it. Every later directory
task reopens that path without following symlinks, verifies the pinned
identity, and resolves the descendant relative to the verified root FD.
Replacing the directory at the same pathname therefore fails closed rather
than silently switching the search to a different tree. Continuations keep
their already-open directory cursor and do not reopen the path.

Search-oriented discovery currently collects no-follow metadata for every
entry so recursive results carry the size and modification-time identity
required by the existing thumbnail cache. This restores thumbnail behavior
but adds one fstatat per entry. Benchmark this cost before replacing it with
a match-aware metadata handoff; do not regress thumbnail cache correctness
to avoid the syscall.
