# Shared Desktop Properties

Status: implementation pending; no live validation.
Base: upstream master e81089aae22858d1236931066fc78b2a83768de7.
Reference: fix/desktop-inbound-dnd:docs/plans/desktop-files-integration.md.

## Scope and invariants

Desktop hosts Files' actual properties.State and properties_card rendering. Preserve Trash Properties, existing opening policy, DnD, deletion and Open With. Do not merge master. Coordinate shared dialog lifecycle changes with the Open With workstream.

## Phase 1 — dependency audit

Read root, Desktop and Files AGENTS.md. Trace Files app_dialogs, app_requests, folder-size scheduling, service request ownership, properties.State and permission targets. Trace Desktop worker, wake fd, prompt geometry, paint, pointer, keyboard, dismissal and destruction. Verify build module dependencies. Record the precise host contract before wiring it.

## Phase 2 — asynchronous host adapter

Introduce a dedicated desktop/app_properties.zig adapter. Snapshot selected ordinary paths independently of icon refresh; exclude virtual Home/Trash from ordinary selection unless existing semantics explicitly support them. Use State.init or initSelection off the compositor thread. Reuse existing metadata and permission helpers, including pinned inode identity, no-follow semantics, mixed permission bits and result reporting. Audit existing worker/request infrastructure before choosing transport; do not introduce another Files service. Reuse folder-size machinery with matching partial/exact semantics. Own request paths, descriptors, preview pixels and result allocations independently of dialog lifetime. Correlate replies with generation and operation identity; discard and release stale replies. Cancellation and destruction must not join a scanning thread on the compositor. Wake main only through a valid lifetime-managed endpoint. Add regression tests for stale replies, replacement inodes, pending permission requests and shutdown.

## Phase 3 — widget integration

Host properties.State directly; use its draw, geometry, hit, click, key and wheel methods. Route actions to the adapter, including Open using the existing Desktop launch interface with the snapshot path rather than mutable selection. Preserve theme, scaling, focus, Escape, outside-click and damage semantics. Ensure all dismissal paths release state and invalidate pending generations. Preserve Trash Properties separately. Remove the legacy ordinary Properties paint and input paths only after migration.

## Phase 4 — verification

Automated fixtures: regular files, directories, symlinks, broken symlinks, multi-selection, mixed permissions, denied permissions, inode replacement, asynchronous totals, stale replies, dismissal and destruction during pending work. Check existing Files and Trash Properties regressions. Run zig build test, zig build, zig fmt --check on changed Zig files and git diff --check. Record actual results; do not claim unrun tests. Live compare Desktop and Files on disposable fixtures, including scaling, scrolling, Tab/Shift-Tab, Escape and Open. Update Desktop AGENTS.md with verified architecture. Commit on feature branch and provide pull instructions; no merge.

## Checkpoints

- Plan committed before implementation.
- Adapter and ownership tests before UI migration.
- UI migration and legacy removal.
- Build and live validation pending until executed.
