# Appearance: independent surface materials and unified taskbar settings

Status: **plan only**. No implementation authorized by this commit.
Baseline: merged PR #289, master at `2efb4be1`.
Follow-up: [taskbar auto-hide popup anchoring #288](https://github.com/oxydizer/rediwm/issues/288) remains separate.

## Problem and decisions

PR #289 added taskbar materials, but the taskbar currently uses the popup
material selection and intensity. Popup Smoke can therefore be stretched
across a long, shallow taskbar, producing conspicuous streaks instead of
smoke. Disabling Smoke animation alone does not make this geometry-dependent
effect suitable for a taskbar.

Appearance currently exposes **Taskbar**, **Popup backgrounds**, and
**Taskbar & previews** as separate groups. Users encounter overlapping
taskbar settings, while the item editor dominates the page.

Decisions for this workstream:

1. Rename **Popup backgrounds** to **Materials**. This is a surface-wide
   destination, with independent **Popup backgrounds** and **Taskbar
   background** controls. Future surface support must not be pre-emptively
   implemented.
2. Popup supports its existing materials and animation options unchanged.
   Taskbar offers only explicitly compatible static material effects:
   **Frosted glass** and **Clear air**, plus **None** to disable. Smoke and
   any future animated or geometry-dependent effects are not selectable
   for the taskbar. The renderer must enforce this restriction as well as
   the UI.
3. Move **Taskbar background effects** from Taskbar into Materials. Merge
   **Taskbar & previews** into **Taskbar**. Keep one taskbar section.
4. Preserve the current Appearance page, theme controls, existing
   settings names where possible, and hot reload. Avoid adding a second
   settings navigation layer or rewriting unrelated sections.
5. Make frequent taskbar settings visible and group infrequent controls
   using the existing disclosure widget. Do not lose the taskbar item
   reordering UI or the screen-capture indicator warning.

## Proposed on-screen information architecture

Appearance (same existing page):

- Themes & colours — theme pack, icon theme, dark mode and colours.
- Wallpaper.
- Windows — window borders, opacity and related chrome.
- **Materials** — Popup backgrounds; Taskbar background.
- **Taskbar** — behaviour, geometry, window buttons, item placement,
  clock, live previews and Start button.
- Start menu — logo, dimensions and padding.
- Dock.
- Cursor.
- Animations & effects — existing animation and projection controls.

This is a longer-term organization map, **not** authority to move all
these sections in this branch. First implementation only consolidates
Materials, Taskbar and previews. Keep other existing sections intact.

### Visual design contract

This is an information architecture change, not a visual redesign.
Retain the existing Control Center design language. Place setting labels
and descriptions on the left and controls on the right. Reuse existing
setting rows, slider groups, card styling, typography, spacing, alignment
and disclosure widgets. Do not introduce stacked label/control layouts
or a new visual vocabulary. Preserve existing responsive behaviour.
The taskbar item editor remains a full-width exception, using its existing
layout and interactions. Qualify the result visually against neighbouring
Control Center sections, including narrow layouts and fractional scaling.

### Materials card

Popup backgrounds:

- Material: None / Smoke / Frosted glass / Clear air.
- Intensity: shown/enabled only when not None.
- Animate material: shown/enabled only for eligible popup materials.
  Existing reduced-motion behaviour remains authoritative.
- Preserve popup projection's Smoke/haze/drift dependencies and their
  existing save/reconfigure semantics.

Taskbar background:

- Material: None / Frosted glass / Clear air. **Never Smoke**.
- Intensity: independent from popup intensity, only when active.
- No Animate material control and no animation selector.
- Clear and Frosted may still reflect changing backdrop content; static
  means the **material effect** does not animate or drift.

The None UI option may map to the existing `*_material_enabled` keys;
do not needlessly break configuration syntax merely to remove a toggle
from the UI. Do not let popup preset changes alter the taskbar.

### Taskbar card

Always visible:

- Position (top / bottom / left / right)
- Auto-hide
- Alignment (orientation-sensitive labels)
- Height or width, as appropriate to orientation and icons-only mode
- Live window previews

Existing disclosures, collapsed initially:

- Geometry: edge gap, length and radius.
- Window buttons: icons-only, width and spacing, when applicable.
- Taskbar items: preserve left/centre/right (or top/centre/bottom)
  drag-and-drop wells, enable toggles, ordering and capture warning.
- Clock: bold and italic text.
- Window previews: preview size and related preview-only controls.
- Start button: button/icon sizing and spacing.

The Start menu's own logo and menu layout remain in Start menu.
Use existing `disclosure.zig` conventions, not custom menus or tabs.
Retain accessible labels and translation wrappers. Preserve disclosure
state across normal live updates where supported.

## Existing source ownership (audit starting points)

- `src/control_center/sections/appearance.zig`: section state, group
  ordering and row storage.
- `src/control_center/sections/appearance_sections.zig`: taskbar
  geometry, clock, item wells and the current material enable toggle.
- `src/control_center/sections/appearance_materials.zig`: popup
  selection/intensity/animation handlers, taskbar enable handler,
  save and live-update paths.
- `src/control_center/sections/appearance_projection.zig`: Smoke
  dependency controls; avoid breaking popup projection semantics.
- `src/config/default.zig`: current `popup_material_enabled`,
  `popup_material`, `popup_material_intensity`,
  `popup_material_animated` and `taskbar_material_enabled`.
- Inspect actual config types/parser, scene material selection and
  taskbar painting in the implementation audit before proposing API
  changes. Do not assume UI validation alone can constrain rendering.

## Configuration contract and mandatory persistent migration

Preserve existing popup keys and taskbar_material_enabled. Add independent
taskbar_material and taskbar_material_intensity keys. Fresh configurations
default to clear and 0.65 respectively, with the existing enable default.

Existing user configuration files MUST be migrated persistently before
this feature ships. A runtime fallback alone is not sufficient.

For each missing taskbar-owned key, derive its initial value from the
legacy effective popup configuration, including defaults. Preserve Frosted
and Clear; map Smoke to Clear. Preserve the effective legacy intensity.
Do this even if the taskbar material is currently disabled, so its saved
choice survives re-enabling. Never overwrite an explicitly present
taskbar-owned key. Preserve popup keys, unrelated settings, comments and
user formatting to the extent supported by the existing migration writer.

Audit and reuse the existing configuration migration and save machinery.
Do not introduce a parallel migration framework. Determine migration
ordering, config source ownership, versioning, atomic persistence and
failure reporting from the actual implementation before coding. Handle
partial migration, repeated startup, live reload, read-only files and
write failures. A failed write must not be reported as successful; retain
the original file and a safe runtime material, and make the failure
visible through the existing diagnostics. Do not silently overwrite
concurrent user edits. Never write to packaged defaults.

Once migrated, popup changes must not affect taskbar settings, including
after restart, reload or theme changes. Invalid taskbar presets must
resolve to a supported static preset, never Smoke. Preserve saved valid
preset and intensity when selecting None via the enable flag.

Qualification must exercise real temporary user configuration files:
legacy Smoke/Frosted/Clear, enabled and disabled, omitted legacy values,
partial migration, existing independent keys, unrelated settings and
comments, repeated migration with no further writes, restart/reload
independence, and persistence failure without original-file loss.
Verify both effective runtime values and actual persisted file contents.
Migration qualification is a release gate.

### Approved persistence mechanism

Owner approved reuse of setting_save.zig's validated read-modify-write
mechanism. Patch both missing taskbar keys in memory and publish them in
one transaction, preserving permissions and checking the original bytes
before replacement. Do not use the direct truncating write employed by
the older invert_scroll migration. The existing exclusive temporary
path coordinates participating writers; the byte comparison is not an
atomic compare-and-swap against arbitrary external editors. Document this
limitation and test detectable concurrent changes. Do not claim stronger
filesystem guarantees than the writer provides.

## Work batches

A. **Audit and tests first.** Map current config-to-render pipeline,
   material geometry, enabled flags, taskbar previews, and Appearance
   group construction. Add failing tests for shared-preset leakage,
   legacy Smoke configuration, persistent migration and the UI compatibility allowlist.

B. **Independent runtime material policy.** Add taskbar-specific
   configuration, persistent migration and static-only selection in parsing and renderer.
   Ensure both GLES2 and Vulkan cannot draw taskbar Smoke even with
   stale configuration. Preserve popup output and per-surface damage,
   backdrop sampling and contrast decisions from #289.

C. **Materials UI.** Consolidate popup and taskbar controls in one card;
   keep independent live saves/updates. No new surface types.

D. **Unified Taskbar UI.** Merge preview toggles and sizing into
   Taskbar; remove duplicate section. Introduce disclosures without
   changing geometry callbacks or drag-and-drop item semantics.

E. **Qualification.** Deterministic config and appearance tests,
   both renderers' visuals, theme hot reload, and a Debug build/test
   pass. ReleaseSafe build/native qualification at PR preparation.
   Test popup Smoke and animation remain intact, taskbar Smoke is
   impossible, legacy config loads safely, separate intensities work,
   all taskbar layouts remain editable, and capture warning remains
   prominent if the capture indicator is disabled.

## Non-goals

- Fixing #288 auto-hide popup anchoring.
- Reworking taskbar rendering architecture, Vulkan performance or
  adaptive contrast.
- Moving every Appearance setting into new sections immediately.
- Material support for Dock/windows/Desktop in this iteration.
- New shader effects, animated taskbar materials, or extra animation
  infrastructure.

## Review questions before code

1. Audit the existing migration machinery and settle exact migration
   ordering and persistence mechanics. Persistent migration is mandatory;
   the legacy Smoke-to-Clear policy and independent keys are established.
2. Confirm popup material animation controls should be hidden when a
   preset has no meaningful animation, rather than merely disabled.
3. Confirm whether Start button size belongs in the Taskbar disclosure
   while the Start menu logo remains under Start menu.

Implement the smallest coherent version after those contracts are
resolved. Keep this first commit documentation-only.
