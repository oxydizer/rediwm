# Desktop drag-and-drop completion

Status: internal desktop transfers (section 2) implemented on feat/desktop-dnd, awaiting manual validation; outbound Wayland DnD not started.
Depends on: the Files I/O submission API (docs/plans/files-io-api.md, merged as #174).
Baseline: upstream master b1c67506d73bc8ceacf3085b131366c4238a7861.
Branch: feat/desktop-dnd.

## Problem and evidence

Desktop currently uses an internal icon drag (src/desktop/app_pointer.zig, drag threshold and release handler). Release either queues Trash operations or changes grid placement; it does not copy files on Ctrl+drag, move files into directory icons, or initiate a Wayland drag to clients. Desktop already receives client drags through src/desktop/embedded.zig and src/desktop_drop.zig. Files already accepts text/uri-list and application/x-rediwm-file-transfer through src/files/client_dnd.zig, with native copy/move negotiation. Desktop URI encoding exists in src/desktop/dnd.zig. Compositor drag handling exists in src/input/drag.zig. These are source-inspection findings, not runtime validation.

## User-visible contract

| Destination | Ordinary drag | Ctrl+drag |
| --- | --- | --- |
| Empty desktop | Reposition icons, no filesystem mutation | Duplicate selected real entries on desktop |
| Desktop directory icon | Move | Copy |
| Home icon | Move into resolved home directory | Copy into resolved home directory |
| Files directory background, folder or supported tab | Move | Copy |
| Trash | Trash | Trash |
| Other Wayland client | Negotiate supported action | Request copy |

External targets may reject an action or offer only copy; never force an unsupported move. Escape cancels before commitment. Rejected drops do not mutate files or grid. Support single and multiple selections, meaningful cursor/target feedback, and modifier changes during drag. Preserve Ctrl-click selection, existing grid placement and Trash behavior. Home is a virtual icon representing a real directory, not a transferable file. Virtual icons must never enter a file payload; preserve their existing reposition behavior where applicable. Mixed selections must not cause virtual icons to be copied, moved or trashed.

## Architecture and phases

### 1. Audit and define contracts

- Read root and desktop/input/files AGENTS.md and existing tests.
- Trace embedded desktop pointer routing, seat grabs, drag focus, cancellation, modifier state, source lifetime and drag icon rendering.
- Inspect desktop worker, clipboard source, desktop_drop, Files I/O service and existing copy/move/conflict handling. Determine reusable interfaces before choosing implementation; do not create a parallel filesystem engine.
- Separate icon capabilities (repositionable, transferable, destination) and resolve Home through existing home-directory configuration, not a literal tilde or hardcoded path.
- Define explicit drag state and immutable owned selection snapshot; avoid retaining mutable icon indices across watcher refreshes.
- Define one destination/action resolver for hover and release, including invalid targets and same-directory behavior.

### 2. Internal desktop transfers

- Preserve normal grid reposition and existing Trash routing.
- Route Ctrl+drop on empty desktop to duplicate operations, with collision-safe naming and placement of resulting icons near the drop when feasible.
- Route real directory and Home drops to move/copy operations, not grid swaps. Apply the current modifier at drop, not just press-time Ctrl state.
- Use asynchronous existing operation infrastructure; surface errors and conflicts without blocking compositor input. Preserve source on failure; refresh icons from authoritative filesystem results.
- Reject self/descendant moves, invalid destinations and same-directory moves without mutation. Handle symlinks according to existing transfer policy, not by silently following them. Cover cross-device moves, partial failure and no-overwrite behavior.

### 3. Outbound Wayland DnD

- Implement compositor-owned data source and seat drag integration for embedded Desktop. Determine correct wlroots source/grab ownership and serial requirements from existing bindings; do not impersonate a client or bypass validation.
- Offer standard text/uri-list and native application/x-rediwm-file-transfer when its move contract is satisfied. Encode local absolute paths using existing helpers; snapshot selection and own payload until completion.
- Advertise supported copy/move actions, update preference on Ctrl changes and respect target negotiation. Ensure exactly one component owns filesystem mutation; inspect Files receiver and external move conventions before implementing completion callbacks. Never delete sources merely because a drop was accepted.
- Define transition between internal grid drag and external seat drag, including returning to desktop, pointer crossing surfaces, drag icon cleanup and Escape. Avoid duplicate release handling, stuck grabs and stale offers.
- Reuse existing compositor drag infrastructure where possible. Keep Files unchanged unless integration tests identify a distinct receiver defect.

### 4. Hardening and integration

- Test cancellation, source/target disappearance, watcher refresh during drag, repeated drags, rejected offers, modifier transitions, multiple Files windows and multi-output coordinates.
- Test names containing spaces, Unicode, percent signs and newlines; directories, symlinks, collisions, permissions, cross-device operations, partial failures and mixed virtual/real selections.
- Ensure Home and ordinary folder targets share destination logic; verify Trash remains move-only and existing inbound Files-to-Desktop behavior is unchanged.
- Confirm no double transfer, double deletion, leaked descriptors, stale pointers or blocked compositor thread.

## Validation and release gates

Add focused Zig unit tests for capability/action resolution, selection ownership, URI payloads and cancellation; add integration coverage using existing tests/desktop_selection.py, tests/desktop_transfer.c, tests/files_drag.py and tests/dnd_gtk_client.py as appropriate. Verify test harness conventions before extending them.

Manual matrix: each destination above with one and multiple entries; Ctrl pressed/released mid-drag; Home and folder hover; same-directory duplicate naming; conflict and cancellation; external GTK client; Files tabs/background/folder; existing inbound drag and Trash; virtual icon protection. Verify actual source and destination contents, not just visual feedback.

Run zig fmt checks, git diff --check, zig build test, zig build test-files, zig build and zig build -Doptimize=ReleaseSafe, plus relevant compositor integration tests. Record exact results and manual findings in this plan before PR. Do not claim feature complete until the matrix passes.

## Non-goals and open decisions

No unrelated Files refactoring, new drag protocol, or redesign of desktop layout. Exact worker/service reuse, duplicate naming convention, grid placement of new entries, external move completion semantics and seat-grab transition design are audit decisions, not settled implementation details. Resolve them against existing code and document deviations before implementation.

## Internal transfers: decisions as built

- **One filesystem engine.** Every desktop drop and paste that changes files is a `SubmitJob` to the session's Files I/O endpoint (`src/desktop/transfers.zig`), never `cp`, `rename` or `gio` in Desktop. Desktop starts `rediwm-files --service` when no Files is serving (5 s to appear, at most one start per 15 s; queued requests fail with a notice otherwise). Conflicts are always `ask`: Files shows its conflict dialog (its headless host window when no Files window is open).
- **Own thread.** The Files link runs on a transfer thread owned by the desktop worker, not on the worker thread, so a slow start, a long copy or an open conflict dialog never delays thumbnails, rescans or input. The thread only talks to the App through `takeNotice`/`takeLanded` under its mutex and wakes the main loop through `wake_main`.
- **One resolver.** `dnd.dropAction(target, ctrl)` decides every internal release (table above); Ctrl is read at release, not at press. A drop onto one of the dragged icons, or onto a plain file, is a reposition. Folder and Home targets share the same branch; Home's destination is the Home icon's resolved path.
- **Virtual icons never travel.** The payload is built from `dragMember`, which excludes Home and Trash; a drag of only virtual icons always repositions, whatever the target.
- **Ctrl+drag carries the selection.** Ctrl+press on an already selected icon no longer unselects it at once; it unselects at release only if no drag happened (a Ctrl+click). So a Ctrl+drag of A, B, C is the group drag, with the existing icon stack and count badge.
- **Duplicates land at the drop point, in formation.** Each source gets its own cell: the drop cell plus its offset from the grabbed icon, so A, B, C → A (1), B (1), C (1) keep their arrangement. The job's final `results` (matched by source path, else by order) give each created path; it is moved to its cell, or the nearest free one, when its icon appears, whichever of the rescan or the result arrives first. An icon older than 10 s (one the user already placed) is left alone; an unplaced result is forgotten after 10 s.
- **Paste uses the same path.** Desktop's own Cut/Copy → Paste is a move/copy job into the desktop folder.
- **Errors.** A refused submission or a job ending `failed`/`completed_with_errors` shows a desktop notice; nothing in Desktop mutates files on failure.
- **Not changed yet.** Drops from other clients onto the desktop (`embedded.zig` → worker `.drop`) still use the worker's old copy/move commands; moving them onto the API belongs with the outbound work so both directions change together. There is no hover highlight for internal drags (there was none before); target feedback is part of hardening.

## Progress

- [x] Identify missing internal copy/folder transfer and outbound drag path by source inspection.
- [x] Define Home as a valid destination, not a transferable virtual icon.
- [x] Architecture audit and implementation design (Files I/O API first, merged #174).
- [x] Internal desktop transfers (implemented; manual validation pending).
- [ ] Outbound Wayland source.
- [ ] Hardening and regression tests.
- [ ] Manual validation and PR.

## Recorded results

- 2026-12-04, user's machine: `zig build test` and `zig build` pass (911 passed, 5 skipped, 0 failed in Files). Live test of internal transfers: works; requested change — a Ctrl+drag of several icons must copy the whole group with the stack/badge, placed apart at the drop point. Done in the follow-up commit (Ctrl+press no longer drops the grabbed icon from the selection; per-source drop cells).

- 2026-12-04, sandbox (Zig 0.17.1, wlroots 0.20.2, running as root, no GPU): `zig build test` with the PDF test step disabled locally (Zig build-runner crash in this environment only): all suites pass except the known root-only `dirsize: an unreadable folder gives a partial result`. New tests: `dnd.dropAction` table, Files endpoint socket path, `SubmitJob` encoding. `zig build rediwm` compiles. No runtime validation here (no DRM device); the manual matrix is still open.
