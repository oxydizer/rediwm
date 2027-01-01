# Paint v2 native design

Paint is a native RediKit application. The Gemini web prototype is a feature
and layout reference, not application code or a runtime dependency. RediWM
owns the window chrome and theme. Paint uses the shared client tab strip on
other compositors, shared buttons, menus, segmented controls, sliders, color
picker, fields, dialog footers, and theme colors.

## Document model

A tab owns one document. The document owns bounded, premultiplied ARGB layers,
stable layer IDs, active layer, composite, and undo/redo history. New documents
have a locked white Background and a transparent editable layer. Imported PNG
alpha is retained. Layer visibility, locking, opacity, blending, reorder,
merge, duplication, and deletion are undoable edits. A layer cannot be edited
while hidden or locked. Document resize, crop, rotation, and flip retain
registration of every layer. Memory use is limited before allocating raster
or history buffers.

A pointer gesture is one transaction. The model allocates the preceding state
before mutation and leaves redo intact for a no-op. Shape preview buffers do
not modify the document until release. Brush, calligraphy, and airbrush draw
on the active layer; flood fill can sample either the active layer or the
flattened composite. Grid, rulers, zoom, and pan are view state, not artwork.
The app stores a unique saved-state identity to mark modified tabs. Undo to
that identity clears the marker. Closing a modified project requires an
explicit discard confirmation.

Native tool rail: selection, pan, pencil, brush, calligraphy, airbrush, eraser,
fill, eyedropper, text, line, arrow, rectangle, rounded rectangle, ellipse,
polygon/star, and zoom. Tool-specific controls are contextual. Color, Layers,
and History occupy one inspector. Ctrl+K opens the application command
palette for transforms and document/view operations. Selected pixels can be
moved by dragging inside the selection, with a non-destructive preview and
one undo step on release. The brush can smooth pointer samples, and the
secondary mouse button uses the secondary color. The picker retains recent
colors for the current session.

## Files

The native versioned .rpaint project stores editable layers, their exact
premultiplied pixels, order, names, visibility, lock, opacity and blend mode,
and active ID. The loader validates bounds, record lengths, IDs, canonical
pixels, and CRC before constructing a document. History and view state are
session data and are not saved. PNG is a flattened, alpha-preserving export;
JPEG exports against white, and WebP preserves alpha. The system file chooser
provides file selection. Save uses atomic replacement; quick export uses an
atomic link without replacement. Exporting a raster does not mark a layered
project saved. Import PNG as Layer centers smaller images and fits larger
images into the current document without changing existing layers.

## Qualification

Build Debug and ReleaseSafe; run the Paint model, app and raster tests and
semantic UI tests with GLES2 at 1× and 1.5×. The app test harness exercises
native app state and Cairo painting without a compositor. Tests must obtain
widget bounds from the live client tree, never fixed screenshot coordinates.

Keep native compositor/Wayland/portal end-to-end qualification separate from
renderer and model tests. Current UI uses the existing RediKit implementation
rather than requiring new toolkit primitives. Avoid duplicating widgets or
adding appearance controls local to Paint when the desktop theme already
defines them.


## Deliberate follow-ups

- JPEG/WebP and other raster imports should reuse the shared image decoder
  after its separately reviewed integration. The current open path supports
  PNG and native projects; no new image decoding backend is added to Paint.
- The selection clipboard is internal to the application. Native binary
  Wayland clipboard and drag/drop image import need a shared AppKit path.
- Text uses the bundled Manrope and monospace faces, with size, bold and
  italic settings. A system-font catalog is not duplicated in Paint.
- The project format does not serialize the undo stack, and recent colors,
  tool settings, tab view and document history are session-scoped.
- The prototype's local appearance chrome is intentionally not reproduced;
  Paint follows the desktop's actual theme and native titlebar policy.
