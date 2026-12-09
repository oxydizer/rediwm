# Fixed-geometry Scan-in reveal

Status: approved direction; implementation and native qualification pending.
Base: c5308407a24a0763100b5ea56e9afe88408d81d6.

## Objective
Replace animated source cropping with fixed full-source and destination geometry and an independent rectangular reveal restriction. Grow and decorative clipping remain unchanged. The reported Scan-in-only ghosting is not yet attributed to a proven root cause.

## Contracts
- Reveal bounds are distinct from natural texture bounds. Null means unrestricted; empty means concealed.
- Resolve geometry once in layout coordinates; map both reveal edges through the same output transform and snapping as the destination.
- Intersect visibility, opaque coverage and picking with reveal bounds and existing clips.
- Damage old/new visible symmetric difference for reveal-only changes, with conservative rounding coverage. Other changes retain their existing damage contract. Emit attributed damage events for backdrop invalidation.
- Handle enable, disable, removal, output migration, destruction, reversal and identical updates.
- Keep material, glass, shadow and scan overlay geometry at the visible bounds. Audit backdrop foreground sampling independently.
- No new texture, framebuffer, content repaint, opacity discontinuity or material substitution.

## Stages
1. Add independent node property and resolved item state. Verify ownership and empty/null semantics.
2. Implement reveal damage, collection, rendering and picking. Test fixed geometry and clipping, including capture and output transforms.
3. Migrate Projector.present and localPoint; audit cropped/shown, destination size, source box, material sync, glass, shadows, retired popups and focus. Preserve Grow.
4. Qualify deterministic incremental versus full-frame reference with stationary translucent foreground and contrasting background. Check expansion, contraction, large steps, reversal, identical updates, empty/removal, destruction and decorative clipping. Test all taskbar edges, scales 1/1.25/1.5/2, supported renderers, materials, beams and widget projection. Confirm visually on native session.

Existing decorative clip damage covers rims, not arbitrary newly visible interiors; do not reuse it unmodified. Rendering notes also distinguish rounded logical lengths from differences of rounded output-local edges. Use Debug checkpoints; ReleaseSafe before PR. Keep procedural material animation optimization separate.
