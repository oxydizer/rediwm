# Clint workspace persistence: import boundary

This increment is a read-only import plan, not an enabled desktop feature.
It does not read either compositor's real state at startup, apply geometry,
change current workspace/focus, configure a window, launch an app, schedule
a timer, or write a snapshot. A caller must supply an explicit file and live
output lease.

## Why the storage boundary matters

Classic already writes the versioned `config.workspace_layout.Saved` format to
its workspace-layout state. The format contains stable window orders,
app/backend/title/instance identity, per-workspace layout, one output name
and one split tree or scrolling strip for each workspace, saved canvas,
camera and zones. Its startup restore owns late map claims and suppresses
autosave while a restore is pending. The current native compositor has 32
global workspace selections and a split tree **for each workspace/head**,
using temporary surface map IDs. It does not yet represent scrolling, canvas,
panorama or hybrid zones. A native save that flattened multiple head-specific
trees into the Classic format would be destructive.

Use a dedicated native state location under
`$XDG_STATE_HOME/rediwm-native/` (with the normal XDG default when unset).
Do not implicitly load, modify or replace Classic's state at
`$XDG_STATE_HOME/rediwm/workspace-layout.json`. Import is a separate explicit
operation. Define the eventual native persisted envelope only when per-head
tree export/restore and stable connector identity are implemented; reuse
shared Window/Node/Geometry and validation rather than creating another
independent window model. Preserve unknown fields via refusal, not lossy save
or silent partial success.

## Executable import contract

`config.native_workspace_import.Plan.load` accepts a directory, path and
current single-output lease. It refuses files larger than 1 MiB. The same
shared validation and row claim logic used by Classic is applied; the strict
import refuses unknown JSON fields while leaving Classic's tolerance unchanged.

The compatible subset is versions 2 and 3, one named connected output with
matching saved slot names, no conflicting visible slots, split/floating
slots and supported XDG/Xwayland window identities. It refuses hybrid v4,
scrolling mode/slots/columns, canvas window state, any old grouped tree leaf,
unknown backend/anonymous windows, and dangling or cross-slot split/focus
references. An empty or not-visible slot does not force a selection.
Camera/bounds and ordinary row geometry, focus order, split trees and other
supported-schema fields remain read-only metadata in the owned snapshot:
**none has been applied to the compositor.**

One late map claim returns only workspace ID and saved stable order. A
runtime ID of zero cannot claim; identity matching and claim reuse use the
shared Classic policy. The caller passes the current output lease for each
claim, including a topology generation; replacement at the same connector
name retires the entire plan and cannot be renewed accidentally. An explicit
cancellation likewise retires pending claims. The caller must arrange real
generation changes on topology/usable-area changes and real cancellation
on user override, seat/lifecycle retirement, mode change or restore deadline;
this module deliberately owns no timer or compositor callback.

## Next runtime increment

1. Wire an explicitly selected, read-only native import source at a verified
   desktop lifecycle entrypoint. Reject incompatible mode/topology and do not
   implicitly change Settings. Use the existing config allocator/IO path and
   avoid synchronous disk reads in map/render callbacks.
2. Admit only real, eligible managed top-level maps before scene publication.
   In `native_tree.map_content`, map ID and active workspace assignment
   currently happen before rule reconciliation/visibility. Retain owner
   groups, lock/seat state, explicit activation and user movement authority.
   Validate Xwayland class/instance availability separately; do not fabricate
   an identity alias or match transients as independent roots.
3. Restore slot membership/selection first with a real native transaction
   fixture; then apply geometry and focus with configure/ack and output
   bounds, and reconstruct the shared split policy by stable row order.
   Do not flatten simultaneous per-head trees or advertise completed layout
   persistence until round-trip proofs cover all live fields.
4. Add one coalesced immutable snapshot writer only after compatible
   round-trip proof, reusing Classic's atomic-write/hash mechanism and
   pending restore protections. It must stay outside KMS/render/input hot
   paths and never race the explicit import or replace Classic data.
5. Test startup late maps, duplicate identities, hidden slots, user override,
   output replacement, malformed/unsupported documents, interrupted saves
   and no idle work. Follow with separate native scrolling, canvas,
   zones and panorama support. Check actual real apps and hardware separately.

Run the actual standalone unit entrypoint with Zig 0.17:

```sh
zig test src/config/native_workspace_import.zig --test-filter "native import" --test-filter "saved window claim" --test-filter "workspace saves" --test-filter "hybrid workspace" --test-filter "version 2" -O Debug
zig test src/config/native_workspace_import.zig --test-filter "native import" --test-filter "saved window claim" --test-filter "workspace saves" --test-filter "hybrid workspace" --test-filter "version 2" -O ReleaseSafe
```

These fixtures read an explicit disposable snapshot, prove its bytes remain
identical, bound real file reads, verify one-use claims and topology
generation revocation, and check existing shared parser/claim regressions.
The reusable module is exported from the config root and has no compositor
or Settings dependency. Runtime wiring and physical qualification remain
separate.
