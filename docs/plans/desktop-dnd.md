# Desktop drag-and-drop completion

Status: planned; implementation not started.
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

## Progress

- [x] Identify missing internal copy/folder transfer and outbound drag path by source inspection.
- [x] Define Home as a valid destination, not a transferable virtual icon.
- [ ] Architecture audit and implementation design.
- [ ] Internal desktop transfers.
- [ ] Outbound Wayland source.
- [ ] Hardening and regression tests.
- [ ] Manual validation and PR.
