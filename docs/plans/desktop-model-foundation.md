# Desktop model: first migration (#893)

Classic and Clint already use the same split tree. Move that implementation,
not a second copy, into the new backend-neutral module, and replace its
rectangle type with the common geometry vocabulary. Only the Box alias changes;
the split algorithms and their seven tests move unchanged. The former
auto_layout.zig path is a compatibility import, with no implementation.

## Boundary and scope

- The named Zig module `desktop_model` is rooted at `src/desktop_model`, with
  no project module imports, link libraries or C translation. Both hosts use
  that same module; standalone native Makefile roots use the same named import.
  Imports of wlroots/native_scene/c_native, or relative imports outside the
  model directory, are compile errors.
- `Rect` and `FRect` use named fields, not C ABI layout. Coordinates are
  signed, extents half-open, and non-positive extents mean empty. Intersection
  miss and closest point of an empty box return null. Empty values compare
  equal, matching wlroots. The closest point stays 1/256 logical pixel inside
  an exclusive edge. Integer endpoints widen to i64; transforms whose origin
  cannot fit i32 return Overflow. The C routines have undefined signed overflow,
  so we do not reproduce that outside valid C inputs.
- `Transform` names the eight orthogonal transforms, not protocol values.
  Floating transforms preserve the original arithmetic order, including
  fractional coordinates. There is no raster rounding here.
- `Edges` has four booleans; each host owns its wire mask. Classic retains
  translated-C type size/align/offset and edge-mask assertions. The Clint
  adapter verifies the snap struct and four XDG edge bits from real
  translated C declarations. Conversions copy fields, never reinterpret
  model memory as C memory.
- The existing src/geometry.zig retains Vec2, devicePixels/deviceSpan and
  local-point functions. Raster and camera coordinate policy are outside this
  migration. No redraw, scheduling, protocol or placement behavior changes.

## Tests

- `zig build test-desktop-model`: pure geometry and original split-tree tests.
- Classic: `zig build test-desktop-model-classic` compares against actual
  wlroots operations through the existing C-backed Box/FBox adapters.
  Negative coordinates, empty extents, touching edges, fractional closest
  points, every transform, and every known edge combination.
- Clint: `zig build -Dnative-desktop=pixman test-desktop-model-native`
  verifies native C ABI and edge-bit roundtrip.
- Both main test suites run the corresponding tests.
- `make -C src/native test-protocols ZIG_FLAGS=-ODebug` and ReleaseSafe
  exercise real XDG split placement, floating rules and transaction/restore.

## Remaining migration

The #893 audit's 71 geometry-only wlroots importers are candidates for
inspection, not a list of files to replace blindly. Keep the existing backend
ABI and scene handlers.

1. Migrate small verified groups of geometry-only models at a time. Move
   neutral policy and its tests, remove host imports, add explicit adapter
   conversions. Snap and scrolling are good next candidates. Test odd widths,
   negative origins, invalid sizes and existing workspace ordering.
2. Compare paired Classic and Clint input/placement rules. Consolidate the
   better pure function, not surrounding protocol handlers. Preserve focus,
   configure/ack/commit, serial and input ownership.
3. Move workspace, canvas, zones and Panorama policy after establishing stable
   neutral identities and backend adapters. Preserve persistence schemas and
   transaction semantics.
4. Unify UI geometry/painters with fractional pixel, damage and hit-target
   tests. Retain Clint's frame clock and retained damage, with no new periodic
   work due to migration.

Existing Classic behavior is a useful reference, not a mandate to discard
better native implementations.
