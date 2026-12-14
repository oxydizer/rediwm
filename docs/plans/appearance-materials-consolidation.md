# Appearance: independent surface materials and unified taskbar settings

Status: **owner-approved implementation plan**. Implement in the batches below; no merge authorization.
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

The None UI option maps to the existing `*_material_enabled` keys;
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

## Implementation sequence and acceptance gates

### A — Audit and regression fixtures

- Trace loader.parse, loader.load, loader.loadFromBytes, reload callers,
  theme pack layout overrides and configuration path ownership.
- Inspect setting_save.patch/writeChecked, parser key recognition and
  existing file-backed tests. Identify the exact missing-key detection
  semantics, including quoted keys and comments.
- Trace all material consumers, including scene construction, taskbar
  paint, backdrop and damage decisions, animation scheduling and reload
  comparisons. Map Appearance row ownership, preview controls, search,
  disclosure layout, input and item editor behaviour.
- Record source references and baseline results. Add regression fixtures
  for migration and independence alongside the corresponding changes if
  an intentionally failing intermediate commit cannot compile.

Gate: complete consumer map and baseline Debug qualification.

### B — Independent configuration, migration and runtime

B1. Introduce a taskbar-only preset enum (frosted, clear), independent
intensity constrained to 0..1, parser rules and generated defaults.
Retain the enable flag. Audit comparisons and reload propagation.

B2. Implement missing-key migration using the existing validated writer.
Use parsed legacy values and explicit key presence, not substring
matching or equality with defaults. Prepare both missing keys together.
Keep loadFromBytes free of persistent side effects; locate migration at
the audited user-file load boundary. Verify actual callers before
choosing the exact hook. Do not rewrite a complete file. On detectable
conflict or write failure preserve the original and report failure;
runtime fallback must remain static and safe. Account for interaction
with the existing invert_scroll migration; do not expand unrelated
migration scope without need.

B3. Route taskbar rendering, intensity, damage and scheduling through
taskbar-owned settings. Map the static enum to existing shader presets
at the narrowest shared rendering boundary. Do not change shaders or
adaptive contrast. Popup settings remain independent.

Gate: file-backed migration matrix, parser and reload tests, renderer
allowlist and independent material/intensity tests. Run Debug config
and compositor tests and existing backdrop/contrast regressions.

### C — Materials card

Use existing row widgets with descriptions left and controls right.
Replace enable toggles with None in the two selectors; preserve last
valid preset/intensity while disabled. Use existing save and live-update
paths; if selecting a preset also enables a surface, persist both fields
together to avoid an intermediate reload. Hide inactive intensity and
ineligible animation controls using existing layout conventions. Audit
actual popup animation eligibility before applying visibility rules.
Preserve projection dependencies, translations, keyboard navigation and
search discovery.

Gate: independent controls, saves and restart; popup animation and
projection regression; no taskbar Smoke option or animation control.

### D — Unified Taskbar card

Merge Taskbar & previews into Taskbar. Keep the approved mockup's
frequent controls visible and advanced controls in six disclosures.
Move existing widgets and callbacks rather than duplicate them.
Preserve orientation-dependent geometry, item editor drag/drop,
capture warning, preview sizing and Start button geometry. Keep Start
menu logo/layout in Start menu. Verify focus, hit testing, scroll
extent, disclosure state and search navigation.

Gate: all existing taskbar settings reachable and editable; no duplicate
section or lost setting; visual consistency at normal/narrow widths and
fractional scale.

### E — Final qualification and PR

- Run Debug build and full test suite, plus targeted appearance and
  material tests on GLES2 and Vulkan.
- Verify real file migration, permissions, unchanged unrelated content,
  idempotence, partial migration, failure handling and restart/reload.
- Native visual checks: popup Smoke animation, independent static
  taskbar materials, None/re-enable, both intensities, horizontal and
  vertical taskbars, disclosures, item ordering and capture warning.
- Verify theme switching, reduced motion, backdrop and adaptive
  contrast regressions. Run ReleaseSafe at PR preparation.
- Record exact tested commit, results and any limitations. Open PR only
  after mandatory gates pass; merge requires separate owner approval.

Use focused commits and restartable checkpoints. Batch native testing
where practical; report material blockers rather than pause for routine
implementation decisions.

## Non-goals

- Fixing #288 auto-hide popup anchoring.
- Reworking taskbar rendering architecture, Vulkan performance or
  adaptive contrast.
- Moving every Appearance setting into new sections immediately.
- Material support for Dock/windows/Desktop in this iteration.
- New shader effects, animated taskbar materials, or extra animation
  infrastructure.

## Remaining audit decisions

The owner approved the visual layout, independent material policy and
persistent migration writer. Exact loader hook, key presence mechanism,
popup animation eligibility and widget lifecycle details remain
source-audit decisions. Resolve them in Batch A and record the evidence.
Do not treat the illustrative mockup as authority to change unrelated
Control Center navigation or styling.

## Qualification checkpoint — 2026-12-14

- Debug suite and shader verification passed at e0a0c6b3; owner visual inspection passed.
- Material selection and both taskbar orientations passed in subsequent targeted tests.
- At a83456d1, GLES2 and Vulkan contrast each passed 25/25; backdrop each passed 5/5, with zero phase luminance variation. No shader changes.
- Taskbar shape remains failed: original body RGB mismatch, then missing persisted taskbar_edge_gap after fixture changes. Owner deferred further investigation; not a passing gate.
- Qt6 application palette assertion failed during appearance integration; baseline reproduction remains pending.
- Intensity and animation eligibility, translations, final Debug and ReleaseSafe remain to qualify. Ineligible controls remain visible but disabled to preserve layout stability.
