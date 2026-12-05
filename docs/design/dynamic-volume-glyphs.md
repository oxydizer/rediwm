# Dynamic speaker volume glyphs — implementation plan

Status: planned; implementation and qualification pending.
Branch: `feat/dynamic-volume-glyphs`
Base: master

## Goal

Make the taskbar speaker glyph reflect the current output volume and mute state, using the existing RediWM speaker artwork. Reconcile other speaker-volume consumers without changing audio backend behavior or the media-controller architecture.

## Glyph contract

| Icon ID | Condition (normalized volume) | Appearance |
| --- | --- | --- |
| volume_muted | Muted, regardless of level | Existing speaker + X |
| volume_zero | Unmuted, level <= 0 | Speaker without waves |
| volume_low | 0 < level < 1/3 | One wave |
| volume_medium | 1/3 <= level < 2/3 | Two waves |
| volume | level >= 2/3 | Three waves |

Preserve the existing speaker silhouette, proportions, stroke weight, alignment and icon bounds. Derive variants from the existing SVG rather than introducing unrelated artwork. Retain existing IDs where possible. Amplified volume uses the high glyph. Mute takes precedence; zero is not mute. Keep microphone selection independent.

## Architecture and implementation

1. Audit existing speaker assets, build embedding, icon-pack mappings, renderer precedence, procedural fallbacks, audio notifications and tray raster cache keys. The existing embedded speaker source is shared by volume and volume_low, despite separate procedural implementations. Taskbar already caches audio_volume and audio_muted.
2. Add volume_zero and volume_medium IDs in src/ui/layout.zig and a pure shared selector, `pub fn volumeIcon(level: f32, muted: bool) IconId`. Use exact one-third and two-thirds thresholds. Audit exhaustive switches and existing non-speaker uses before changing semantics.
3. Register distinct SVG sources in src/ui/shell_icons.zig and build configuration. Preserve existing mute artwork and existing icon-pack compatibility; missing new overrides fall back to the corresponding built-in glyph. Provide matching procedural fallbacks in src/ui/paint_icons.zig. Verify that the SVG path does not collapse distinct states into one glyph.
4. Update src/taskbar/paint.zig to select the glyph from cached audio_volume and audio_muted. Verify that volume changes invalidate the relevant tray raster and trigger repaint through the existing audio-generation notification path. Add invalidation only if required; do not change tray dimensions or hit targets.
5. Reconcile speaker-volume consumers: volume mixer popup (including application streams), hardware OSD, lock screen, Control Center sound settings and video player. Preserve microphone controls, slider behavior, mute behavior and backend semantics. Distinguish zero from mute in icon selection without inadvertently changing unrelated color or control behavior.

## Performance requirements

- No additional polling or timers.
- No additional per-frame allocations.
- Constant-time icon selection.
- SVG rasterization only on existing icon-cache misses.
- No new taskbar layout calculations on volume changes.
- Preserve existing theme tinting, scale handling and cache ownership.

## Qualification

Automated:
- [ ] All five icon states.
- [ ] Exact threshold boundaries and adjacent values.
- [ ] Mute precedence at every volume.
- [ ] Amplified volume above 100%.
- [ ] Distinct raster masks for each glyph.
- [ ] Icon-pack fallback behavior.
- [ ] Audio-triggered tray invalidation.

Interactive:
- [ ] Hardware volume keys.
- [ ] Scroll over taskbar speaker.
- [ ] Mixer popup volume adjustment.
- [ ] External volume adjustment using wpctl.
- [ ] Mute/unmute at different levels.
- [ ] Stable alignment and spacing.
- [ ] Different display scales.

Release:
- [ ] Debug test suite.
- [ ] Debug production build.
- [ ] ReleaseSafe tests and production build.
- [ ] Diff review and PR.

Batch Debug testing after implementation. Defer ReleaseSafe qualification until PR readiness. Do not merge before qualification.

## Delivery stages

1. Audit rendering, assets, overrides and invalidation.
2. Complete glyph family and shared selector.
3. Dynamic taskbar icon.
4. Reconcile remaining consumers.
5. Automated and interactive qualification.
6. Final hardening and PR.

Keep this work isolated from parallel media-controller development. Record audit findings and any necessary deviations from this plan on the branch.
