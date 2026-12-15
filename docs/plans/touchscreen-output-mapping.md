# Touchscreen output mapping (issue #228, target 0.4.0)

Per-device touchscreen→monitor mapping through Settings, `config.toml`
(`[[input_device]]` records) and `rediwm-msg`, preserving today's automatic
mapping for unconfigured devices.

## Audit summary (master @ 79e157af)

* `src/input/touch.zig` tracks devices on a wl list and maps each one in
  `mapDevice`: libinput's WL_OUTPUT `touch.output_name`, else the built-in
  panel (`Output.isBuiltinPanel`), else the whole layout (`null`). Applied
  with `cursor.mapInputToOutput`. `remap()` re-runs for every device; its only
  caller is `output/layout.zig: syncLayout`.
* All output lifecycle paths (connect, destroy, enable/disable, lid, layout
  changes, modesets) funnel through `syncLayout`, so `touch.remap()` already
  covers them. Missing triggers: config reload and explicit mapping changes.
* Identity: `Pointer` owns `identity_mod.Identity` (SHA-256 over bus/vendor/
  product/name/uniq/serial/interface/path, prefix `pointer-v1:`), a live
  monotonic token, `identity_ambiguous`, and `persistentId()` that rejects
  missing/ambiguous/colliding keys. `libinput.getIdentity` works for any
  libinput-backed device, touchscreens included.
* Config: `[[input_device]]` records in `src/config/input_device.zig`
  (Record/Effective split), parsed via `loader_fields.input_device_rules`,
  patched byte-preserving by `input_device_save.zig`, applied by
  `config_runtime/apply.zig: applyPointerDevice` with the
  prepare → backend write → atomic save → commit ordering that keeps a failed
  save from publishing anything.
* Settings: `sections/input.zig` shows the pointer pattern to follow — live
  token ids in callbacks, `enumerate` into a section arena, `select` widgets,
  status lines, `changeDevice`'s prepare/set/save/commit with rollback.
* IPC: `commands.zig` spec table + `protocol.zig` unions + `protocol_params`
  + handlers; `set_output_config` is the closest mutation convention
  (params validated, `UnknownOutput` error, `applyAndPersist`).
* Fixture: `tests/pointer_settings_hook.c` LD_PRELOADs a fake backend that
  emits `new_input` with `wlr_pointer`s, fakes the whole libinput/udev
  surface for identity, and snapshots state through a fifo. A `wlr_touch`
  fixture needs the same shape; headless test outputs come from
  `WLR_HEADLESS_OUTPUTS=n` (`spawn_compositor(outputs=...)`).
* Touch tracking is **not device-scoped**: `find(id)` matches `touch_id`
  alone, so two touchscreens with a finger down each (both id 0) corrupt
  each other's points, and `seat.touchNotifyDown` ids collide at the seat.

## Design

### B1 Identity

Reuse `pointer_identity.zig`'s builder with a new `touch-v1:` prefix (a
`prefix` parameter; pointer keys stay byte-identical), so `[[input_device]]`
records for touchscreens never alias pointer records. `touch.zig`'s `Device`
gains `identity`, `identity_ambiguous`, and a live token from a new
`Input.next_touch_id`. `persistentId` mirrors `Pointer`'s (rejects missing,
ambiguous or colliding identities).

### B2 Configuration

`Record` gains `output: ?[]const u8 = null`; omitted = automatic. `Effective`
(the libinput scalar set) is unchanged, so the scalar machinery keeps its
inline-for loops; `output` is handled explicitly in `eql` (content-based),
`hasOverrides`, `prepareReset` (drops it like every other field) and the
save patcher (file reset strips it too, keeping memory and file identical).
String ownership: `prepareSetOutput` dupes the name into the config arena;
the save patcher quotes strings. Validation: `validId` charset for the name,
empty rejected (automatic is expressed by omitting/resetting the field).

### B3 Mapping resolution (single policy in touch.zig)

Per touchscreen, in order: (1) configured `output` when that output is
available; (2) backend-reported `output_name`; (3) built-in panel;
(4) `null` (full layout, today's fallback). A configured-but-unavailable
output **suspends** the device: it keeps its stored record, but new downs
from it are swallowed (tracked as `ignored` so ups stay balanced) until the
target returns or the mapping changes — never silently remapped elsewhere.
Idle wake still fires for suspended devices. No `*Output` pointers are
retained across events; availability is re-resolved on every remap.

### B4 Lifecycle

Remap triggers: device connect (existing), every `syncLayout` (existing),
config reload (`applyInputConfig` branch), and every explicit change (shared
mutation path). Changing a device's mapping first cancels its active points
(`endPoint` with `cancelled=true`; pointer-emulated buttons release).

Multi-device tracking: points are keyed by `(device, touch_id)`; a
monotonic seat-global id is assigned for client-routed points so
`wl_touch` ids cannot collide across devices. `emulating` becomes a bool
(it was only ever null-checked).

### Shared mutation path (Settings and IPC agree)

`config_runtime` gains `setTouchOutput(server, id, output: ?[]const u8)`:
validate identity and (for non-null) that the output is currently available →
`prepareSetOutput`/`prepareUnsetOutput` → atomic validated save → commit →
`touch.remap()`. A failed save leaves config and mapping untouched.
Unsetting is "automatic" again.

### C Settings

A Touchscreens card on Settings → Input, shown only when touch devices are
connected: touchscreen selector, display selector (`Automatic` + available
outputs; the configured-but-unavailable name stays visible marked
unavailable), a status line, and a Reset-to-automatic button. Live-token
callbacks like the pointer card; device destruction refreshes the page
(touch destroy gains the same refreshSettings call Pointer has).

### D IPC

* `get_touchscreens` (query, cli `touchscreens`): id, live presence, name,
  configured output (or `null`), effective target/mode.
* `set_touch_mapping` (action, cli `touch-mapping`): `{"id": string,
  "output": string}` with `"auto"` restoring automatic. Errors:
  `UnknownTouchscreen`, `AmbiguousTouchIdentity`, `UnknownOutput`,
  `InvalidValue`. Both go through the shared mutation path.

### E Qualification

Extend the fixture family with `tests/touch_mapping_hook.c` (fake
`wlr_touch` devices, settable `output_name`, touch event injection, and
`wlr_cursor_map_input_to_output` interception as ground truth) and
`tests/touch_mapping.py` on top of `spawn_compositor(outputs="2")`:
mapping modes, two outputs, suspend/reconnect, reload, active-sequence
cancellation, simultaneous two-device touches, Settings UI, IPC,
persistence across restart, failed-save rollback, unrelated records intact.
Existing suites (`input_persistence.py`, `msg.py`, IPC serialization,
i18n) must stay green; physical hardware checks are out of scope and will
be reported as unqualified.

### F Documentation

Default-config comment block (`src/config/default.zig`), wiki/user docs for
the `[[input_device]]` `output` key, `rediwm-msg` command docs, and a note
in `src/input/AGENTS.md`.

## Decisions and open points

* **Identity prefix `touch-v1:`** rather than reusing `pointer-v1:` — keeps
  pointer and touch record key spaces disjoint in one shared table.
* **Suspension over remap** for configured-but-unavailable targets (the
  issue's safety requirement; full-layout fallback would touch other
  monitors).
* **Seat-global touch ids** for client-routed points; per-device raw ids
  stay internal.
* **Assignment requires a currently available output**; stale names in the
  config file remain stored and displayed but cannot be newly assigned
  through Settings/IPC (avoid typos mapping a touchscreen to nothing).
* Built-in-panel resolution keeps today's behaviour (name prefix match).
* Fixture outputs are named `HEADLESS-n`; the built-in-panel path can only
  be exercised if the fixture can rename an output (`wlr_output_set_name`
  availability to be checked in Batch E; otherwise that path stays covered
  by code review only).
* Translations: new UI strings go through `i18n-extract`; draft translations
  for the five catalogs follow the existing machine-draft policy.
