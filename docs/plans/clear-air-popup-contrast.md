# Keep Clear Air popups readable

## Evidence

The clock popup loses its time, month, and day numbers over the dark grass. The Start menu loses app names over the same wallpaper, but the full-color app icons remain visible. In Start, the search input has its own opaque fill; a fix must not recolor it from the wallpaper underneath.

On master `4541c304`, taskbar [PR #289](https://github.com/oxydizer/rediwm/pull/289) already solves the underlying rendering problem. It gives each eligible text or icon group its own foreground buffer, points it at the taskbar backdrop by effect serial, and uses the existing five-point median on GLES2 and Vulkan. The popup and Start drawing paths still combine control bodies, text, icons, and border in one raster. Binding that whole raster to adaptive contrast would turn the colored content monochrome and give the entire menu one contrast decision.

## Implementation

1. **Prove the path with Clock/Calendar.** Use a small shared foreground layer helper around the existing scene contrast API. Give the time, date and month labels, day cells, and passive monochrome controls their own local sample boxes. Carry a local uniform fill as `contrast_under` where applicable. Leave colored selected-day markers and other semantic paint in the body. Compare the same fixed layout over a dark backdrop, a light backdrop, and a split backdrop.
2. **Use the same helper for Start.** Route text and neutral monochrome icons to the foreground at paint time. Keep app icons, badges, accents, and the gold edge in the ordinary raster. Use the field/button's actual fill where one exists; opaque controls can keep their theme text color instead of sampling wallpaper. Share the existing geometry, clipping, retained damage, and hit tests. Do not introduce a second widget layout.
3. **Finish the tray inventory.** Migrate Volume/Media, Network, Battery, and Transfers through their existing popup surface path. Audit Power and status-notifier menus separately: they have their own drawing paths. Apply adaptation only where a surface actually presents Clear Air; do not silently change menus that use other or opaque materials (including separate previews and taskbar window menus unless scoped later). Track each tray entry and its observed surface so none are skipped.

## Rendering contract

- Gate on **the popup's own** resolved material being Clear Air, not the taskbar preset and not whether projection is enabled. Ordinary, Frosted, Smoke, and unsupported-renderer paths keep their established rendering.
- The Clear Air preset has zero material blur. A popup can therefore have no effect attached. Add or retain a **sample-only backdrop** when needed, reusing the taskbar capture path without adding visible blur. If projection already blurs the visible background, sample that actual presentation. Use one capture per popup, not one per label.
- Set the effect serial only on neutral foreground buffers. Follow the actual surface size, scaling, opacity, stacking, and reveal clip; new nodes must not take input. Clear the binding if the sample becomes unavailable, the material changes, or the surface retires. Reuse the existing theme fallback; if a backend leaves Clear Air illegible without sampling, use the established conventional popup treatment rather than force a system-wide color.
- Backdrop changes should invalidate the sampled foreground, not rebuild popup contents or keep idle frames running. Keep screenshot/capture rendering nonrecursive.

## Qualification

- First test contrast on Clock/Calendar and Start with deterministic light, dark, and split backgrounds. Require different foreground tones on opposite halves of one popup. Check a supported fractional scale and move content behind an already-open popup.
- Check normal, hover, selection, keyboard focus, disabled controls, alerts, and full-color app icons. No change to hit tests, selection, input caret, or focus. Confirm the existing gold edge and projection also stay unchanged.
- Test live material switches and projector grow/scan-in/close, including right/left taskbars, reduced motion, and effect recreation. Compare GLES2 and Vulkan. Run existing popup/material and taskbar contrast/backdrop tests; add mixed-output coverage and verify that idle and backdrop-only updates do not repaint UI buffers.
- Coordinate with `feat/appearance-materials-consolidation`: this work owns popup foreground rendering, not material setting names, configuration migration, or Control Center layout.

## Surface inventory for the native pass

| Surface | Scope and check |
| --- | --- |
| Start and centered launcher | App names and neutral shell glyphs; search, keyboard selection and scroll still work. App icons and search field keep their colors. Both use Start's backdrop blur and material policy. With Start projection off, both use the conventional surface; only Start opens from the taskbar emitter. |
| Clock / Calendar | Date, month, day labels and navigation; selected day keeps its accent. |
| Volume / Media | Neutral labels and controls on the transparent surface; art, active states and the device dropdown keep their original paint order. |
| Network / Wi-Fi | Titles, network rows and passive icons; signal status, password field and caret keep their original treatment. |
| Battery | Percent, charge estimate and profile labels; charge ring and selected profile keep their original treatment. |
| Transfers | Header, job names, neutral controls and empty state; graph, progress, error and completion colors stay intact. |
| Power, external status-notifier menus, desktop mode and input-source pickers | Separate conventional or frosted paths, not Clear Air. No material or foreground change. Check that opening them still works. |

Switch between Clear Air and a conventional material while a popup is open. Use a dark backdrop, a bright backdrop, and one with both. For projection, check that the foreground follows the reveal and disappears on close. Clear Air Start repaints its paired rasters when widget content changes, but not when only the backdrop changes. The conventional Start path retains incremental painting.
