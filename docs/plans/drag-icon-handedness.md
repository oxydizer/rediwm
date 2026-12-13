# Unified handedness-aware drag previews

Branch: `fix/drag-icon-handedness`
Worktree: `~/Projects/rediwm-drag-icon-handedness`
Baseline: `8818521a`

## Objective and contract

Keep right-handed rendering unchanged. For known left-handed cursor variants,
reflect preview placement about the pointer hotspot, mirror icon artwork,
stack arrangement and badge placement, and keep filenames and count digits
readable. Preserve vertical placement, hotspot, hit testing and drop coordinates.
Unknown themes retain current behavior. This supersedes the translation-only
proposal.

## Architecture

Introduce `src/ui/drag_preview.zig` for logical rectangle reflection,
artwork transforms, badge geometry and normal text orientation. It must not
depend on Files, Desktop, compositor state or transfer services. Hosts supply
handedness, geometry and rendering context. Host-specific composition, Wayland
surface lifecycle, Desktop damage tracking and transfer logic remain separate.

Reuse the exact cursor variant registry in `src/cursor_theme.zig`; do not
infer handedness from arbitrary theme names. Resolve the active theme, including
fallback. Prefer existing settings propagation to Files. Do not block the UI
or drag path on IPC. Proposed policy: freeze handedness at drag start to avoid
mid-drag jumps; apply live theme changes to the next drag.

## Batches and gates

### A — Handedness source

- [ ] Verify active theme resolution, native and companion fallback, and exact IDs.
- [ ] Establish lightweight live handedness delivery to already-running Files.
- [ ] Verify known and unknown variants, fallback and live changes.

### B — Shared rendering primitives

- [ ] Implement shared logical rectangle reflection, artwork transforms, badge
  placement and normal text orientation.
- [ ] Keep geometry independent of buffer scale.
- [ ] Add deterministic geometry and rendering tests.
- Gate: shared tests pass independently of either host.

### C — Files integration

- [ ] Integrate with DragIcon.create and DragIcon.update.
- [ ] Reflect the 48 x 56 logical preview about the hotspot. Mirror artwork
  and copy badge. Preserve vertical placement.
- [ ] Verify supported Wayland surface versions and initial offset semantics.
  Apply the offset once; subsequent badge updates must not accumulate it.
- [ ] Preserve buffer retirement and single/multiple selection behavior.
- Gate: Files native qualification and visual acceptance before Desktop changes.

### D — Desktop integration

- [ ] Use the shared primitives for internal single-icon and stack painting
  and the handover picture.
- [ ] Mirror artwork and stack direction; reflect count badge placement but
  draw digits and filenames normally.
- [ ] Preserve damage tracking, grid snapping, and handover continuity.
  Account for centered geometry and odd-width rounding without changing
  right-handed placement.
- Gate: Desktop native qualification and visual acceptance.

### E — Combined qualification

- [ ] Run regression tests and compare equivalent right-handed screenshots.
- [ ] Review final diff for unintended behavioral changes.
- [ ] Record results and prepare PR for owner approval.

## Qualification matrix

Run each applicable case in both handedness modes:

| Case | Right | Left |
| --- | --- | --- |
| Files single-file drag | Required | Required |
| Files multiple-file drag | Required | Required |
| Ctrl copy badge toggle | Required | Required |
| Repeated Ctrl toggles without drift | Required | Required |
| Desktop single-icon drag | Required | Required |
| Desktop stacked icons | Required | Required |
| Desktop-to-Files handover | Required | Required |
| Desktop handover and return | Required | Required |
| Escape cancellation | Required | Required |
| Third-party drag compatibility | Required | Required |
| Integer and fractional scaling | Required | Required |
| Live handedness change between drags | Required | Required |

Use Debug builds, headless GLES2 and physical desktop tests. Verify test
target names against the build before issuing commands. Right-handed
screenshots must establish unchanged rendering under equivalent conditions.

## Scope restrictions

No changes to file transfer authorization, copy/move semantics, destination
selection, generic Wayland drag positioning, ordinary icon rendering or
cursor artwork. Leave PR #280 untouched. Issue #281 (known baseline browser
permanent-deletion failure) remains a separate investigation.

## Execution and checkpoint

Commit each completed batch as a restartable checkpoint and push to the
feature branch. Continue autonomously between batches. Stop only at TEST READY,
OWNER DECISION or BLOCKED. No PR or merge without owner approval.

Initial source and geometry audit complete. Files uses a 48 x 56 logical
surface with artwork at (8,16) and copy badge at (36,44). Desktop uses a
centered rectangle, 40 logical pixels above the pointer, with a shared
stack renderer for internal and handover previews. The compositor's generic
drag scene commit handler accumulates surface offset deltas.

Open design dependency: verify the mechanism for live handedness delivery
to Files and the initial Wayland offset commit timing. No implementation
or native qualification has been completed at this checkpoint.
