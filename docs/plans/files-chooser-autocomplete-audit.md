# Native file chooser autocomplete audit

Stage 0 · `feat/files-chooser-autocomplete` · audited at
`58506727b3f6a49a51992eb8525e2e8596ea7e26`.

The [governing plan](files-chooser-autocomplete.md) fits the existing chooser.
Current-directory completion can reuse the Files snapshot without another
filesystem request. Path completion needs a bounded service request and
chooser-specific validation. The two principal integration gates are fencing
validation and Replace replies against a changed submission, and replacing
row-based authority for multiple Open without losing existing selection inputs.

The plan cites `7077d169`. The feature base includes subsequent changes to the
shared Files editor, keyboard routing and UI painting. The behavior below is
from the feature base.

## Chooser lifecycle and ownership

- [files/main.zig](../../src/files/main.zig) `run` gives each chooser its own
  process, one window and a Files I/O service. Choosers bypass the normal
  single-instance endpoint. [client_lifecycle.zig](../../src/files/client_lifecycle.zig)
  configures the App, sets the chooser app ID and minimum size, attaches the
  imported parent via `Client.attachToParent`, and stops stepping when
  `finished` sees closure or `chooser_done`. Window teardown stops and retires
  the listing worker through the reaper. `run` serializes the result while
  the chooser App is still alive.
- [app.zig](../../src/files/app.zig) owns the filename Editor, chooser
  options, result paths, selected choice values, Replace flag and completion
  flags. [app_chooser.zig](../../src/files/app_chooser.zig) `configureChooser`
  clamps the filter, selects list view, disables writing Files view
  preferences, initializes choices and selects the filename stem. Save starts
  at the filename and Open starts in the file view. Folder mode shows the
  current folder in place of an editable filename. Keep completion state in
  this App lifetime and use its existing grouped-method convention.
- [session/file_chooser.zig](../../src/session/file_chooser.zig) `open` parses
  options and starts `rediwm-files --chooser-stdin` with a deferred D-Bus reply.
  `Request.readable` accumulates nonblocking stdout and parses a
  [chooser.zig](../../src/files/chooser.zig) `Result` at EOF. An empty path list
  maps to cancellation. `close` checks the sender and `ownerChanged` cleans
  up disconnected callers. Keep that process boundary, parent attachment,
  request cancellation, and filter and choice round-trip.

## Filename editing, input and painting

| Area | Current contract and integration point |
| --- | --- |
| Editor state | [editor.zig](../../src/files/editor.zig) `Editor` owns bytes, byte cursor and anchor, horizontal scroll, click history and `text_revision`. `insert` validates UTF-8, rejects NUL and single-line CR/LF, and enforces the 16,382-byte default limit. `set` makes allocation failure atomic and updates the revision. `setChooserName` currently writes the buffer directly, bypassing that revision and clearing Replace. Use the existing editor primitives and account for programmatic fills. |
| Caret and selection | [app_paint.zig](../../src/files/app_paint.zig) callers of `app_keyboard.activeEditor` use `editorRect`, `editorTextArea`, `pressNameEditor`, `placeCaret` and `editorCaretRect`. Filename clicks use the shared filename selection policy. [editor_field.zig](../../src/files/editor_field.zig) `draw` computes the shared text origin, scroll and clipping for content, selection, preedit and caret. Ghost text belongs there as optional paint input. Exclude it from editor bytes, hit positions, scroll extent, clipboard and text-input surrounding text. Suppress it during preedit and when clipping leaves no visible suffix. |
| Key priority | [app_keyboard.zig](../../src/files/app_keyboard.zig) `handleKey` handles drag cancellation, dialog and menu before `chooserKey`. Put popup key ownership inside filename-focused chooser routing, ahead of chooser Escape, Tab and Enter. Preserve Ctrl+L/F, file-view type-to-select, and ordinary modifier behavior. `keyRepeats` currently permits filename editing keys and excludes Up/Down. Coordinate Up/Down repeat with [client_input.zig](../../src/files/client_input.zig) `deliverKey`, `appRepeats` and keyboard leave. Exercise held Right after ghost acceptance and folder continuation. |
| Edit and focus observation | `handleKey` increments App `edit_revision` even for non-editing keys. Use filename bytes or reliable `text_revision`, caret and anchor, focus and popup lifetime for query identity. `editKey` handles copy/cut and requests paste. [client_clipboard.zig](../../src/files/client_clipboard.zig) `receiveClipboard` fences delayed paste with App revision before `pasteText`. [ime.zig](../../src/files/ime.zig) `Ime.applyEditor` applies delete/commit directly and checks its advertised target and revisions. Observe those paths and caret-only pointer drags. Dismiss on actual Wayland keyboard leave even if App focus is still `.filename`. |
| Pointer ownership | [app_buttons.zig](../../src/files/app_buttons.zig) `handleButton` handles resize boundaries before `chooserClick`, with a separate release path. Intercept popup rows before underlying resize, scrollbar, footer and file-view actions, beneath modal/menu priority. Consume the press and matching release even when the popup closes on press. Outside dismissal should fall through once. [app_pointer.zig](../../src/files/app_pointer.zig) `handleMotion` and `hoverKey`, plus `app_paint.pointerCursor`, need the same geometry and ownership so underlying rows and tooltips do not react. |
| Scroll and layers | [client_input.zig](../../src/files/client_input.zig) `flushScroll` dispatches discrete wheel, continuous vertical and horizontal deltas. Route popup scroll ahead of listing inertia and Shift/horizontal forwarding in [app_scroll.zig](../../src/files/app_scroll.zig) `handleWheel`, `handleScroll` and `handleHorizontalScroll`. `app_paint.render` restores the file-view clip before columns, scrollbars, chooser footer, tooltips, menus and the final dialog. Draw the popup in that unclipped app-content pass, above the listing/footer and below menu/dialog. Suppress underlying hover tips for covered rows, including the client tooltip in [client_render.zig](../../src/files/client_render.zig). |

Use one logical-coordinate popup layout from `chooserRect(0)` for paint, hit
testing and scrolling. Work within the app content bounds after titlebar
translation and let the client render at its buffer scale. Size rows with the
theme, clamp visible height and row hit bounds, and reveal the highlighted row
on keyboard movement. Reuse [row.zig](../../src/ui/widgets/row.zig),
[scrollbar.zig](../../src/ui/widgets/scrollbar.zig), shared Cairo text and shell
icons, plus `tr` for new labels. A chooser controller can own these mechanics
without introducing a new general widget or surface. Replace is currently a
footer state, so submission and Replace must suppress suggestions explicitly
even when `App.dialog` is null. Pointer Cancel backs out of Replace while the
focused Cancel key path closes the chooser. Preserve those entry points
unless the architect approves aligning them.

## Listing data, filtering and invalidation

- [worker.zig](../../src/files/worker.zig) `Worker.navigateLocation`,
  `refresh`, and `setShowHidden` schedule work and advance request IDs.
  `publishScan` publishes an arena-owned `Snapshot` through the worker wake
  fd, and `takeSnapshot` transfers ownership. A watcher-triggered rescan can
  publish new contents with the same request ID. [app_listing.zig](../../src/files/app_listing.zig)
  `sync` and `applySnapshot` reject stale or wrong-directory snapshots and
  destroy old ones. `rebuildView` advances `view_revision` and rebuilds
  row storage. Navigation clears the previous listing, but refresh can leave
  older rows visible until the replacement arrives.
- Rank from the admitted real-directory snapshot for the current directory.
  `App.items` is a presentation projection that can reflect recursive search,
  Git, virtual rows or a different sort. For completion, apply the chooser
  rules to filesystem names and preserve navigable directories. Reuse
  `chooser.matches` for fnmatch/MIME inheritance and the hidden policy in
  [worker_scan.zig](../../src/files/worker_scan.zig) `scan` and `isHiddenEntry`,
  which handles dotfiles and exact names in `.hidden`. Avoid missing,
  broken and synthetic candidates. Preserve ordinary filtering behavior for
  direct typed submission unless a separately reviewed behavior change
  requires otherwise. The current filter is a listing rule, while
  `checkChooser` checks the submitted path independently.
- Invalidate on navigation (`applyHistoryNav`), explicit refresh, visibility
  changes, accepted snapshot replacement, and both filter entry points
  (`cycleChooserFilter` and [app_menu.zig](../../src/files/app_menu.zig)
  `runMenu`'s `.chooser_filter` arm). Track snapshot replacement separately
  from request ID. Recompute or drop suggestions before releasing borrowed
  listing storage, or own only the bounded retained set. Relative completion
  needs a real directory. For initial popup scope in Recent, retain existing
  full-path row selection rather than inferring a path from a basename.
- [collation.zig](../../src/files/collation.zig) `order` already breaks
  equal locale keys by exact name and path bytes. Snapshot items have keys
  generated by `worker_scan.prepareCollation`. Reuse those keys and create
  any off-directory keys on the worker. [fold.zig](../../src/ui/fold.zig)
  `indexOf` returns byte spans and `eql` and `startsWith` follow Files
  folding, including expansions and Turkish options. Boundary matching must
  consider later occurrences and fuzzy matching needs source spans for each
  matched unit. Reuse folding data or expose the relevant iterator narrowly
  if needed. A fixed-capacity top 14 avoids sorting the listing per edit.

## Asynchronous requests and path validation

`app_requests.send` records a tagged, owned `Pending` and deep-copies request
inputs through `io_service_commands.OwnedPayload.createRequest` and
`io_requests.create`. The per-window service handle admits at most four
unconsumed requests. [io_coordinator_requests.zig](../../src/files/io_coordinator_requests.zig)
`handleRequest` moves the payload to the shared task lane. The lane starts
with two workers and gives requests priority over queued prepares.
[io_service_tasks.zig](../../src/files/io_service_tasks.zig) executes the
request and releases its payload. The coordinator delivers a tagged reply via
[io_service_replies.zig](../../src/files/io_service_replies.zig)
`deliverReply`, freeing it if the window has closed. `app_requests.takeReplies`
matches the tag and destroys both pending state and untaken reply data.
`deinitPending` releases window-side pending state at teardown.

- Use one owned in-flight enumeration per chooser and one latest deferred
  directory/policy demand. Coalesce basename edits within the same directory
  where the data is still applicable. Ignore stale replies by lifetime,
  directory/policy, query/caret and dismissal state before publishing any
  rows. Existing lifetime and request tags cover window routing. They do not
  convey popup identity. A dismissed popup reopens only on fresh user intent.
- Service cancellation is logical at the window boundary. The request API
  has no per-tag interrupt for an in-flight filesystem call. A task can wait
  on a suspect mount via `io_coordinator_stalls.taskHeld`. A dropped or
  allocation-failed task can return a reservation without a tagged UI
  terminal event, leaving `app_requests.waiting` true. Stage 3 must settle
  that failure path for completion before relying on its single pending
  slot. Exercise slow mounts and normal confirmation sharing the lane.
- Add a narrow enumeration request at
  [io_requests.zig](../../src/files/io_requests.zig) `Request`, `create`,
  `run`, `ReplyData`, `Reply.destroy` and `anyPathMatches`. Reuse the
  hidden and filesystem classification policy and immutable collation keys.
  Full listing scans also prepare owners, associations and Git state, so
  avoid reusing the whole worker pipeline for an off-directory query. Bound
  both candidate storage and returned data. For off-directory contents
  without a listing watcher, define freshness on explicit refresh or
  a new query/open and retain worker validation on acceptance.
- Existing chooser submission uses `validName` plus a join with
  `history.current`; Recent resolves a selected matching row to its full
  path. Stage 3 needs a chooser-specific literal path contract. Preserve
  absolute spelling and uncollapsed relative components until the worker
  resolves them. In particular, `link/..` follows the filesystem target of
  the symlink. A Save to a new leaf requires validating its actual containing
  directory with write/search checks, since that leaf cannot be
  canonicalized as an existing file. Define trailing slash and dot-component
  behavior, dangling links, and explicit absolute paths in Recent. Resolve
  and validate through existing portable libc/service patterns, using the
  existing basename validator for callers such as New Folder and SaveFiles.
- Keep completion read-only. `app_dialogs` sends New Folder and other
  mutations through the existing service and `app_requests.finishMutation`
  applies their effects. Retain request path routing through
  `io_requests.anyPathMatches` for fencing suspect mounts. It presently sees
  one chooser path (named or parent), so Stage 4 must cover every queued
  path and Stage 3 must account for the actual Save parent. Existing final
  validation is an access check and path handoff. Filesystem changes after
  validation remain possible under the current protocol. No unfinished
  filesystem safety branch is required. The base contains
  [mutation_hub.zig](../../src/files/mutation_hub.zig) and optional Sizetree
  integration through `Service.attachMutationHub`. The chooser request and
  listing pipelines do not attach to that hub. Consume their existing
  invalidation signals and preserve mutation producers and consumers.

## Confirm and Replace lifecycle

`app_chooser.collectChooser` builds a `ChooserCheck` and suppresses a second
request while one is pending. The service's `checkChooser` uses `stat` and
`access` for named Open and selected items. A named directory returns
`.navigate`. Named Save checks the supplied parent for write/search and
uses `lstat` to detect existing targets, including dangling symlinks.
`.confirm_overwrite` sets `App.overwrite_pending`, and the next acceptance
resubmits with `overwrite_confirmed`. Folder-mode fallback and SaveFiles
unique naming use their existing separate branches.

The pending record carries only the optional owned named path, and
`finishChooser` applies every routed verdict. Edits, selection changes or
navigation can therefore precede an obsolete accept, navigation, error,
or Replace verdict. Save keeps its name across navigation and
`applyHistoryNav` only calls `setChooserName` for Open, so navigation can
also retain the unbound Replace flag. Stage 2 should fence the single-file
confirmation it introduces before enabling Enter on suggestions. Snapshot
the submitted identity and destination, invalidate it on relevant edits,
navigation or cancellation, and bind Replace to the verified destination.
Stage 3 extends the same fence to resolved paths and Stage 4 to the committed
set and unfinished input. Keep the final worker check even for a suggestion
from a recent snapshot. Move accepted owned paths atomically into the result.
`finishChooser` currently appends individually and can emit a subset after an
allocation failure. The worker also needs leak-clean all-or-nothing building
if allocating or appending a selected path fails.

## Multiple Open and serialization

Multiple Open currently ignores filename text and submits selected eligible
rows from `collectChooser`. [app_buttons.zig](../../src/files/app_buttons.zig)
`contentPress`, `app_keyboard.selectIndex` and `applyBulkSelection`,
pointer band selection, `app_opening.activateItem`, and
`app_listing.applyInitialSelection` and `rebuildView` all affect selection.
Click and keyboard paths also call `setChooserName` for files.
[history.zig](../../src/files/history.zig) `History.View` saves per-location
selection and focus. It cannot own a cross-directory selection, and a rebuilt
view or restored history entry must not reintroduce a removed token.

- Stage 4 should make one owned ordered set of absolute paths authoritative.
  Project that set to selected visible file rows and completed filename
  tokens. Keep range anchor, focused row and unfinished token independent.
  Route row toggles, range, bulk, band, activation, initial selection and
  history restoration through the same authority. Specify plain-click
  replacement for the visible folder, retaining queued paths elsewhere as
  intended by the plan, and keep directory navigation independent of file
  commitment. Duplicate Recent basenames must stay distinguishable by path.
- Resolve a relative token against the directory at commitment and preserve
  that result across navigation. Specify token escaping, malformed versus
  unfinished editing, caret boundary ownership and how text edits commit or
  remove paths. Compare exact resolved bytes and preserve first-commit order.
  Define the displayed spelling after navigation and what a symlink alias
  means for deduplication before Stage 4. Keep the existing single-name
  literal interpretation, including commas, quotes and backslashes.
- Pass the complete committed set to `ChooserCheck.selected`. The worker
  already rejects a checked member with wrong kind or failed access.
  Today collection filters broken rows out before that check. The new path
  must fail the entire submission if any committed member fails, including
  one absent from the current listing. Preserve the exact paths through
  `main.run` JSON and [file_chooser_protocol.zig](../../src/session/file_chooser_protocol.zig)
  `response`, which requires absolute NUL-free paths and URI-encodes them.
  Budget aggregate escaped output against `Request.readable`'s 1 MiB cap.
  Keep Folder and SaveFiles outside the multiple-Open state model.

## Decisions for stage review

| Plan area | Audit disposition |
| --- | --- |
| Stage 1 grammar and matching | Decide byte-span rules and deterministic tie behavior before tests. Distinguish byte-exact from folded equivalence and define folded expansions and combining accents. The shared single-line editor rejects CR/LF and invalid UTF-8 on insertion, while a programmatic row fill can carry those bytes and POSIX files can contain them. Propose omitting candidates that cannot be safely inserted in the initial popup, while preserving row selection. Review how the multi-token grammar represents those rows before Stage 4. |
| Stage 2 initial popup | Use Open/Save with one real current-directory listing. Keep Recent row-based and folder mode outside the popup. Add the submission/Replace fence in this stage, ahead of path expansion. End-of-input literal ghost eligibility requires an exact suffix and an editor-compatible resulting length. Guard empty, clipped and modifier cases and decide whether a directory completion leaves filename focus or navigates on each accept gesture as specified in the plan. |
| Stage 3 outside directory | Keep portable I/O behind the service. Use existing path helpers where semantics match. Settle stale/terminal reply behavior and measure bounded queue, candidate memory and shared-lane contention before relying on it. |
| Stage 4 cross-directory selection | Audit all row mutation paths against the committed set and establish alias/deduplication, text representation and focused-range behavior. Preserve direct typed filter semantics and the existing wire shape. |
| Baseline edge to preserve | `chooserKey` uses a 14-element Tab order with six fixed positions while portal choices are variable-length, and includes the filename stop even in folder mode. Completion fallback must avoid introducing an additional focus trap. Treat any broader repair as separately scoped. |

## Test map and qualification

- **Stage 1** — Import pure completion tests from
  [src/files_tests.zig](../../src/files_tests.zig), the root of
  `zig build test-files`. Cover grammar round trips, literal single input,
  malformed and incomplete tokens, caret at both token boundaries, completion
  replacement, Unicode spans, case collisions, order, top-14 cap and literal
  ghost suffix. Use the existing fold and collation fixtures as behavior
  references.
- **Stage 2** — Extend the App test family imported by `app.zig`.
  [app_tests.zig](../../src/files/app_tests.zig) covers type-to-select and
  chooser isolation. [app_selection_tests.zig](../../src/files/app_selection_tests.zig)
  covers filename click selection, and the sidebar and menu tests cover
  chooser geometry and filter menus. Exercise consumed keys and button
  pairs, outside forwarding, wheel and continuous scroll, stale snapshots,
  focus/IME transitions and delayed validation. Test ghost state through the
  editor and clipboard entry points as well as rendered pixels.
- **Stages 3–4** — Use [io_request_tests.zig](../../src/files/io_request_tests.zig)
  for routed replies and request bounds, worker scan fixtures for hidden
  entries, and App tests for invalidation and atomic selection. The
  `app_requests.send` unit-test fallback runs inline, so use a service handle
  or explicit controlled replies for pending/closed/stale cases. Include
  symlink-parent traversal, actual Save-parent checks, missing paths, hidden
  and filtered entries, window closure and any invalid queued member.
- **Stage 5** — Extend [tests/file_chooser.py](../../tests/file_chooser.py)
  (`zig build test-file-chooser`). It drives the actual child, private D-Bus
  backend, filter/choice returns, Recent and multiple results, Replace,
  cancellation and the optional installed portal frontend. Use the headless
  GLES2 harness, isolated XDG directories, `REDIWM_FILES_DEVICES=0` and
  settled window geometry for pixel and pointer checks. The current test
  leaves `spawn_compositor` at its default scale of 1. Supply an explicit
  scale when extending that fixture for fractional coverage. Owner qualification
  should cover narrow windows, light/dark themes, fractional output scale,
  IME and slow/large directories. Run FreeBSD checks for the shared
  directory/path backend once it changes.

## Concurrent Files work

The feature base precedes the inspected local `master` at `2efb4be1`, whose
diff touches App input, paint and layout, the editor and shared field/row
widgets. Compare again at any authorized integration. Local
`fix/app-kit-ime-serial-fence` (`694ac0b1`) overlaps chooser, editing, paint
and IME. `feat/files-live-search-reconciliation` (`14f8fbca`) overlaps
listing, keyboard, buttons and request/task code. `feat/files-staging-job-holds`
(`ad15aafa`) overlaps the service command and task lifecycle. Reviewed
local refs for native Trash, shared filesystem safety and the private
transfer protocol do not need to be integrated for this task. The historical
`fork/pr/chooser-type-ahead` is not a dependency. Existing file-view
type-to-select already has a tested path on this base.

## Baseline validation

- `zig build test-files -Doptimize=Debug --summary all` exited 0.
  1,065 passed, six skipped, zero failed. All 21 build steps succeeded.
- `zig build test-file-chooser -Doptimize=Debug --summary failures` exited 1
  on headless GLES2. The parent/modal, single Open and filtered multiple
  selection groups reached their success markers. The first Recent case
  failed at [tests/file_chooser.py:162](../../tests/file_chooser.py#L162).
  The backend returned code 0 and `Home/Documents/alpha.txt` where the
  fixture expected `Home/Other folder/alpha.txt`. The run stopped there,
  leaving the later cases, including the optional portal frontend, unexecuted.
  Both commands used the audited source with zero production changes.
- No new tests were added in this documentation stage. Optimized builds,
  manual interaction and FreeBSD qualification were unexecuted.

## Stage checkpoint

Stage 0 changes only this audit. The proposed next stage is the pure
completion engine and its tests, after independent review. Resolve the
ranking, text representability and token grammar decisions before locking
in the Stage 1 tests. Runtime qualification applies to the corresponding
feature stages.
