# Desktop–Files integration design

Status: Phase 1 partially implemented; staging-job holds design accepted; live validation pending.
Baseline: upstream master e81089aae22858d1236931066fc78b2a83768de7 (PR #175).
This document coordinates two independently reviewable changes. Do not merge the widget work into the critical DnD hotfix.

## Goal

Desktop is a file-management frontend, not an independent file manager. Desktop owns icon layout, selection, rendering, input and host lifecycle. Files owns file-operation semantics, associations, application selection and properties presentation. Share existing components rather than clone their appearance or introduce another file-operation engine.

## Phase 1 — inbound DnD correctness (fix/desktop-inbound-dnd)

Reported live failure: dragging from Files onto Desktop created unintended symlinks. The user subsequently confirmed the originals were not deleted. No observed data loss; live integrity validation with disposable fixtures remains required.

Baseline code (before Phase 1 changes):
- desktop/embedded.zig dropAt, dragHover and drop classify empty space as link, ignore Ctrl, and discard negotiated move for non-folder targets.
- desktop/watcher.zig .drop infers operation from folder flag, string commands and clipboard cut header; otherwise creates symlinks.
- desktop_drop.zig Target negotiates URI-list actions and finishes the source.
- desktop/transfers.zig submits asynchronously and monitors job states; worker currently reports success on submission, not completion.
- files/client_dnd.zig advertises application/x-rediwm-file-transfer; native receiver owns moves, source never deletes on finish. Archive exports carry a staging lease.
- input/drag.zig already implements Ctrl action switching for focused client offers.

### Contract

| Destination | Normal native drag | Ctrl native drag |
| --- | --- | --- |
| Files to empty Desktop or ordinary file icon | Move into Desktop directory | Copy |
| Files to Desktop folder or Home | Move | Copy |
| Desktop to Files folder | Move | Copy |
| Internal Desktop to empty space | Reposition | Duplicate |
| Internal Desktop to folder or Home | Move | Copy |
| Trash | Trash | Trash |

Home and Trash are never transferable virtual entries. Dropping onto a dragged icon must not mutate it. No implicit symlinks; preserve genuine source symlinks according to Files I/O semantics. Explicit link creation is outside scope.

Read Ctrl from the seat at hover and release; update feedback on modifier changes without requiring motion. Never fall back from requested copy to move. Respect source masks; copy-only sources can safely copy on normal drops, but refuse unsupported explicit copy or Trash. For non-native sources, audit Wayland ownership before enabling move; use copy-only folder drops initially as Files does. Audit external Trash semantics separately; never acknowledge an operation that could cause a second destructive mutation.

### Implementation

1. Validate source preservation and expected move deletion using disposable regular files, source/destination lstat and content checks, Wayland action traces, Files I/O job history and relevant logs. Preserve evidence; no real data tests.
2. Separate destination classification from operation selection. Explicit typed copy/move/trash request for DnD; clipboard paste alone may interpret cut metadata. Remove implicit link branch and obsolete commands only after checking all callers, including parallel deletion follow-up.
3. Identify native source marker; make negotiation, cursor feedback and dispatched operation agree. Audit archive staging exports, Trash sources, unsupported actions and cancellation.
4. Submit a single owned batch through existing Files I/O API. No direct filesystem mutation or source-side deletion for native moves. Reuse conflict policy and job ownership. Reject invalid/empty payloads; no partial dispatch on malformed URI lists.
5. Correlate pending drop with request and terminal job result. Keep source/staging lifetime until safe completion. Handle queue failure, service startup failure, disconnect, cancellation, partial results and shutdown; report failure accurately. Do not block compositor or worker waiting for user conflict resolution. Audit service lifetime and source destruction; prevent stale completions from finishing another drag.
6. Audit Files receiver finish-on-error and archive staging lifetime as related issues; include necessary fixes or document separate blockers. Do not expand into unrelated UI changes.
7. Update desktop AGENTS.md and desktop-dnd.md with verified behaviour, not presumed live results.

### Accepted dependency — service-owned staging job holds

Decision (2026-12-04): use independent receiving-job holds in the existing Files I/O resource ledger, not extra staging copies or Wayland completion alone. Implement independently on `feat/files-staging-job-holds` from current upstream master, worktree `~/Projects/rediwm-staging-job-holds`. Integrate into Phase 1 after validation. No merge of Phase 1 until this dependency and live integrity checks pass.

Evidence: `files/client_clipboard.zig` releases its staging lease on source termination; `files/io_coordinator_resources.zig` disposes window-owned resources on release or window closure. `files/io_endpoint.zig` explicitly leaves accepted jobs running after disconnect. `files/io_coordinator.zig` prepares transfers asynchronously without an independent staging hold. Delaying Desktop's Wayland acknowledgement protects the normal path but cannot protect against source closure or endpoint disconnect.

Contract:
- Extend the existing resource ledger to represent job-scoped staging holds separately from window ownership and window borrows. Record disposal intent separately from cleanup execution.
- Acquire all required holds atomically with transfer admission, before acknowledging acceptance or dispatching asynchronous preparation. Serialize admission against disposal and window closure; if cleanup has already begun, reject rather than admit an unsafe transfer. Roll back every acquired hold on admission failure.
- Resolve sources against authoritative registered staging roots with component-aware containment. Audit normalization, symlink aliases and overlapping roots; do not trust a client-supplied resource ID or raw string prefix as proof of containment. Define how stale exports are rejected rather than silently treated as ordinary paths.
- Keep holds across planning, copying, conflict waits, cancellation requests, source destruction and endpoint disconnect. Release only when the receiving job and all workers have ceased accessing the staging resource. Cleanup is scheduled exactly once after disposal is requested and the final hold is released; preserve existing retryable cleanup semantics.
- Archive drag exports advertise copy-only, including native targets. Ordinary native file drags retain move/copy policy. Desktop needs no staging-specific filesystem mutation.
- Apply the ownership guarantee to internal Files and endpoint transfer submissions. Audit clipboard exports and shutdown paths against the same lifetime contract; do not claim protection for external applications outside the service.
- Before implementation, audit service admission locks, command ordering, coordinator ownership and job retirement. The exact synchronization mechanism is intentionally undecided; a coordinator-only hold acquired after admission is insufficient.

Regression gate: source closes during preparation, copying and conflict wait; endpoint disconnect after acceptance; disposal wins admission race; admission wins disposal race; multiple jobs sharing one staging root; multi-root rollback on allocation/admission failure; cancellation/failure/shutdown; worker quiescence before release; exactly-once cleanup scheduling and retry; copy-only archive action masks; containment boundary and alias cases. Verify actual disposable staged file contents and eventual cleanup. Keep this branch independent of widget work.

### Phase 1 checkpoint

At `4847be4`, inbound drops use explicit typed operations rather than implicit symlinks, and Desktop waits for terminal job records and successful per-item results. User verified `zig build && zig build test`: 651 compositor tests passed, 911 Files tests passed, 5 skipped, no failures. Stationary Ctrl feedback, staging job holds, and live disposable-fixture validation remain outstanding.

## Phase 2 — shared file actions and widgets (feat/desktop-files-integration)

Branch from updated upstream after Phase 1 merges. Keep the existing deletion follow-up independent and reconcile overlaps before editing.

Current evidence: desktop/watcher.zig falls back to xdg-open for ordinary files; desktop/app.zig stores Files open_with.State but Desktop has its own open-with integration; desktop/app_actions.zig has ordinary properties and shared trash_properties.State. Relevant Files modules: associations.zig, open_with.zig, properties.zig, properties_card.zig, trash_properties.zig. Exact host dependencies and default association failure are not yet audited.

### Architecture

- Shared file action policy: one MIME detection/default association resolution and launch path for Files and Desktop. Preserve trusted launcher checks, directory opening in rediwm-files, launch placement via app_scope, correct URI/Exec handling and error reporting. Diagnose Firefox selection with actual MIME/default association evidence; do not hardcode application names or silently change user defaults.
- Open With: use Files picker state, rendering, hit testing, keyboard navigation, scrolling, application filtering, theme and association persistence. Desktop supplies selected paths and a host adapter for launch, invalidation, focus and dismissal. Preserve Add App shortcut mode as distinct functionality.
- Properties: reuse Files properties state and properties_card rendering/interaction, including asynchronous metadata, multi-selection where supported, permissions and symlink handling. Keep existing shared Trash properties integration. Match Files behaviour; do not invent capabilities not present in Files.
- Prefer host-neutral shared modules and narrow adapters. Do not import Files Client/App wholesale into the compositor, create a second Files service, or block the compositor on filesystem scans. Preserve desktop App/worker independence from compositor. If current widget depends on Files-specific state, extract only the required interface and migrate both callers.
- Use shared theme tokens and existing widget geometry; handle focus restoration, Escape, outside click, output scaling, clipping, accessibility/keyboard parity and destruction. Async results must be generation-checked and owned safely.
- Remove legacy Desktop picker/properties/opening code only after all callers migrate. Retain desktop-specific launcher trust, layout, and shortcut creation. Empty Trash remains separate until API support is audited.

### Sequence

A. Audit Files opening call chain, association storage, MIME detection, picker and properties dependencies; compare Desktop call sites and document the minimal host contract.
B. Unify ordinary Open and Open With launch policy; verify default selection, explicit selection, persistence and error handling.
C. Integrate shared Open With widget and remove redundant Desktop presentation.
D. Integrate shared ordinary Properties widget; preserve Trash properties and validate asynchronous lifetime.
E. Remove dead code, update AGENTS.md, document ownership and verify visual/functional parity.

## Acceptance and testing

Phase 1: disposable regular files and directories, multi-selection, genuine symlinks, native move/copy in both directions, Home/folder/Trash, internal reposition/duplicate, modifier changes mid-drag, unsupported actions, conflicts, cancellation, service failure, partial failure, cross-filesystem move, archive export staging, external upload, drag out/back, Escape and rejected target. Verify lstat type, byte contents, source existence and job outcomes; no implicit symlinks or unintended deletion. Add automated regression coverage for action mapping, worker dispatch, completion correlation and filesystem outcomes.

Phase 2: same file opened from Desktop and Files resolves to same application; unknown MIME, no default, directories, trusted/untrusted launchers, explicit Open With and default persistence; compare picker and Properties visually and with keyboard, multi-selection, broken symlinks, scaling, cancellation and async destruction. Verify existing Files and Desktop functionality remains intact.

Run zig build test and zig build only for build validation, per user preference; strict QC on user's machine. Run git diff --check and formatting checks. Record actual results and blockers. Nested tests do not replace live disposable-fixture tests. No merge until relevant regression tests and live checks pass.

## Non-goals and open questions

No unrelated visual redesign, new file manager, or I/O service rewrite. Hover highlighting is deferred until correctness. Firefox association selection, external move ownership, staging admission synchronization and widget host extraction details remain open until audited. The staging ownership architecture is decided; implementation and validation remain pending. This design is not evidence that any bug has been fixed.
