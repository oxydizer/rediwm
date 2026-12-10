# Taskbar surface materials — Version 1

Status: design; implementation pending.

## Objective and scope

Replace the taskbar background with the existing popup surface materials. Preserve geometry, square corners for the flush bar, foreground controls, hit testing, and active-window and hover feedback.

Reuse Smoke, Frosted glass and Clear air, including the existing enable, intensity and animation settings. Respect reduced motion. No new configuration keys, separate taskbar controls or shaders. Disabled materials and unsupported renderers retain the original theme background and glass behavior. Rename the Appearance section to Surface materials; retain existing configuration keys.

## Architecture

Scene order, back to front:
1. Underlying output scene.
2. Existing taskbar glass effect, with blur selected according to the material policy.
3. Shared material scene node.
4. Existing background buffer (glass anchor), with its fill omitted when replaced by material; retain outline.
5. Existing independent foreground buffers.

Use the taskbar theme background as material tint. Own one Material per Taskbar. Keep material geometry in the same tree as the anchor, with existing clipping, radius and bleed semantics. Preserve flush, rounded and polygon shapes and all edge positions. Clear air can be active without a visible mesh. Distinguish that state from renderer or allocation failure; retain or restore conventional background on failure. Do not introduce a second blur node.

## Batch A — Rendering and ownership

- Taskbar.zig: own material state; release before tree destruction.
- taskbar/material.zig: centralize material selection, synchronization and fallback.
- taskbar/paint.zig: omit only the replaced fill, including polygon paint path.
- taskbar/shape.zig: preserve outlines and shape coverage.
- taskbar/layout.zig: synchronize geometry and clipping on layout, scale and output changes.

Painting and scene synchronization must agree on material availability. Review the existing material_scene and popup_material APIs before changing them.

## Batch B — Reveal, scheduling and live settings

- taskbar/reveal.zig: follow the existing tree slide and buffer opacity; hide material when parked.
- effects/laser_scene.zig: inspect hub registration, animation pacing, visibility and renderer teardown; reuse existing scheduler.
- control_center/sections/appearance_materials.zig: invalidate affected taskbar backgrounds when settings change; update section label and translations as needed.
- Configuration reload: apply material changes to every taskbar, including hidden bars on next reveal.

Implement A and B together to avoid incomplete rendering states. Verify blur policy, opacity, fallback and scheduler paths before implementation. No material animation while parked or reduced motion applies.

## Batch C — Regression tests

Cover disabled materials, each preset, intensity and animation changes, reduced motion, auto-hide and reveal, output removal, renderer fallback, custom shapes and unchanged pointer interaction. Include live reload and multi-output ownership. Check zero-intensity and clear-air states separately from failure. Exercise lifecycle cleanup and foreground damage isolation.

## Performance acceptance

- Static materials introduce no additional idle frame requests.
- Smoke animation does not rerasterize foreground controls.
- Material animation does not invalidate its own backdrop blur.
- Hidden taskbars do not request material animation frames.
- Clock and title changes retain localized damage behavior.

Measure or inspect the existing rendering counters and damage paths to verify these conditions; do not infer performance from visual appearance alone.

## Qualification

Run native Debug build and relevant compositor, configuration, rendering and lifecycle tests. Visually qualify desktop-only, tiled and floating applications, auto-hide, multiple monitors, live material switching and custom shapes. Verify all edge positions and fractional scale where available. Record untested configurations explicitly.

Perform release qualification before opening the PR. Do not merge without owner approval.

## Execution order

1. Commit this design on feat/taskbar-surface-material.
2. Implement batches A and B together.
3. Add batch C regressions.
4. Native Debug qualification.
5. Visual and performance qualification.
6. Release qualification and PR.

Open investigation: detailed animation scheduler and renderer fallback integration, including failure recovery and blur selection. No architectural blocker identified during initial source inspection.
