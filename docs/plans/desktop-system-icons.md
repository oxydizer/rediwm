# Desktop system icons

Batch A audit against `master` at `897e65a8`, verified against `origin/master`. The findings below supersede the initial audit at `26a4c0c4`.

## Current behavior

- [Desktop watcher](../../src/desktop/watcher.zig) creates virtual Home and Trash items with translated names. Each backs onto a directory path. Its `Builtin` enum is `none`, `home`, `trash`. Both already try theme-pack overrides via `icon_cache.getPack`, whose scope is the active pack. Installed themes and their inheritance are skipped. Trash always requests `user-trash` and draws the bundled `trash_can` when the pack has no matching art.
- [Desktop app](../../src/desktop/app.zig) matches snapshots by backing path with an inode/device fallback for renamed files. [Layout](../../src/desktop/app_layout.zig) uses enum ordinals for the two default cells and indexes a two-element resize array the same way. [Persistence](../../src/desktop/config.zig) stores positions by path. The app rebuilds that file from visible items when it saves, which would discard positions for hidden or unmounted icons.
- [Actions](../../src/desktop/app_actions.zig), [internal transfers](../../src/desktop/app_transfer.zig), and [drop policy](../../src/desktop/dnd.zig) use built-in checks for source protection and destination semantics. The [embedded host](../../src/desktop/embedded.zig) separately handles inbound Wayland drags. Desktop hands filesystem jobs to Files through [the transfer client](../../src/desktop/transfers.zig). Ctrl at release selects copy where supported. Trash takes precedence over directory handling. Virtual sources can still be repositioned on the grid.
- The desktop context menu opens [the Desktop page](../../src/control_center/sections/desktop.zig) in Settings. The page has separate desktop-mode layouts. [Main config](../../src/config/loader.zig) already owns `[desktop] enabled`. [Reload](../../src/config_runtime/apply.zig) calls `Server.syncDesktop`, which currently returns early when desktop presence matches the setting. The desktop worker's private settings file handles wallpaper and input geometry.
- [Files Trash](../../src/files/trash.zig), [Trash Properties totals](../../src/files/trash_totals.zig) and [native Linux Empty Trash](../../src/files/io_deletion.zig) use the user Trash's `files/` directory. Files and native emptying use `XDG_DATA_HOME` only when absolute. The desktop icon's current path construction accepts a relative value. Moving an item to Trash still uses Files' existing `gio trash` command, and non-Linux emptying has an existing GIO command path. The icon's state can follow the contents of the same Trash that Files opens without invoking those commands. Orphaned `info/` metadata should have no effect on the icon.
- [Storage discovery](../../src/storage/volumes.c) uses a GLib D-Bus object manager for UDisks2 or a compatible service. It publishes a coalesced list on a wake fd and owns asynchronous Mount and Unmount calls with polkit authorization. It publishes filesystems on block objects and reports the first mount point per object. [Files storage policy](../../src/storage/volumes.zig) filters `HintIgnore` and filters `HintSystem` for mounted records outside `/run/media/`, `/media/`, and `/mnt/`. It also lists some unmounted internal devices. It classifies optical as drive, removable or flash as stick, and a non-removable USB SSD as drive. The display label uses `IdLabel`, then `HintName`, then [Files' translated size-based fallback](../../src/files/app_places.zig).
- The drive popup identified in the request is represented on this baseline by the [Files Drives sidebar and its device context menu](../../src/files/app_menu.zig). The sidebar Eject button and menu both invoke `Filesystem.Unmount`. The volume stays listed in Files while attached. There is no separate shell storage popup or physical eject command in this service. The taskbar `volume_popup.zig` handles audio. The storage monitor has no network-share records. The separate Linux-only [mount table helper](../../src/platform/mounts.zig) identifies mounts for Files I/O but provides neither device actions nor notifications.

## B. Icon theme and fallback

Use `icon_cache.get` on the existing desktop worker. [The resolver](../../src/icon_theme.zig) already tries the active pack, the selected theme and inheritance, the default theme, `hicolor`, and pixmaps. Use the existing bundled Home and empty Trash glyphs for misses. Add a visually distinct full Trash glyph to the shared shell artwork used by [UI icon painting](../../src/ui/paint_icons.zig). Keep using the existing raster cache and bundled rendering path. Names and icon names are defined by the system entry. There are no per-entry name or icon settings.

Startup and live theme application already send `icon_theme.Config` to the desktop worker. Use its existing rescan and wake path and check that an icon-only change invalidates the retained tile and cached raster. Carry the requested icon theme generation across publication so a scan finishing after a newer request cannot restore old artwork. Test themed precedence, inheritance, genuine misses, separate full and empty artwork, and a theme switch with the desktop already visible.

## C. Trash state

Share the Files path resolution with Desktop, including the absolute XDG rule and the existing home fallback. Resolve presence through the native Trash code by examining top-level payload entries and returning on the first entry. Preserve the distinction between missing or empty and a failed read. A failed read should retain the latest known state for the current path, with the empty glyph as the initial fallback. Keep the existing open and mutation paths. A Trash root on another filesystem is in scope when it is the Trash that this desktop icon opens.

Use `platform.watch` on the desktop worker. Install the watch before the first read. Watch `Trash/files` and the nearest existing parent when it is missing, and rearm on creation, replacement, watch loss or overflow. Reconcile after rearming. Use the worker wake fd and a snapshot revision for state publication. If a newer invalidation is pending, discard the obsolete result and reconcile again. Keep watch activity independent of theme lookup and visibility so re-enabling Trash reflects its current state. An idle Trash adds no timer. Preserve platform watch behavior on Linux and FreeBSD.

Test startup with an existing payload, external create and last-entry removal, metadata-only changes, directory replacement, and a delayed read completing after invalidation. Trash observation must never recurse or write. Review worker shutdown in this batch. `Desktop.destroy` currently joins the worker on the compositor thread. New Trash or volume work that can block must be cancellable without that join blocking the compositor, using the established desktop retirement pattern where needed.

## D. Visibility and placement

Add `[desktop] show_home = true` and `show_trash = true`. Add translated **Show Home** and **Show Trash** controls to the Desktop page in each mode. Use the existing section-setting persistence and config reload pattern. Send changes to an existing desktop and supply the current settings at creation. Keep the current environment guard for existing test fixtures.

Give every item an explicit identity with variants for real files, fixed system entries and mounted volumes. Keep Home and Trash as fixed identities with explicit default rows 0 and 1 in the current right-hand column. Compare virtual entries by identity. Keep inode/device rename reconciliation restricted to real files. Backing paths remain operation inputs. Keep the existing signed cell coordinates and grid rules.

Read existing path-keyed layout entries. On first migration, use a legacy Home or Trash path to recover its cell when a typed entry is absent. Save fixed system and eligible persistent volume positions under typed keys. Merge virtual position updates into the worker-owned saved layout so a visible-grid save preserves hidden and disconnected entries. Only explicit repositioning or a swap involving a visible virtual entry can replace its saved cell. An occupied or out-of-range saved cell can yield a temporary free cell without overwriting the preference. Keep ordinary desktop-file position behavior. Verify legacy/default configs, independent live toggles, real files sharing a virtual backing path, and restart and hide/show persistence.

## E. Mounted volumes

The original opt-in design below is superseded for default visibility by [removable-storage-defaults.md](removable-storage-defaults.md). Direct volume drops remain disabled until mount-bound transfer authorization is qualified.

Add `[desktop] show_mounted_volumes = false` and the translated **Show mounted volumes** setting. Start the existing storage monitor for the desktop only when enabled and permitted by the existing device availability guard. Reuse the transport, classification and label policy in Files. Keep the monitor and its wake fd owned by the desktop worker. The monitor publishes changes and operation results. The worker translates them into owned desktop snapshots and notices. Disable removes the icons and stops the subscription. Unregister or remove the wake fd from polling before stopping the monitor. Reject completions from an earlier monitor instance. Keep monitor startup out of the greeter and keep all mount inspection off the compositor thread.

Start with the shared sidebar filter and further require a mounted filesystem in one of the shared user-mount roots. Desktop visibility is stricter because Files deliberately keeps attached internal and unmounted devices discoverable. Require an absolute, component-safe mount point and confirm that it is a current mount root rather than a directory on the parent filesystem. Exclude pseudo-filesystems, hidden/ignored devices, system locations, and duplicate records for the same current mount. Reconcile against mount identity when a daemon reports a replacement at the same path. Keep these checks in the shared storage/platform layers where appropriate. Keep a single visible record per current mount, with deterministic ordering. Qualify both Linux UDisks2 and FreeBSD's compatible provider. An unavailable provider leaves the desktop list empty. Prefer omitting an unverified volume or action over guessing from incomplete provider data.

Keep three identifiers with different lifetimes. A stable position key uses the filesystem UUID (`Block.IdUUID`) and, when available, durable storage identity to distinguish clones. A confirmed collision without a durable discriminator gets session-only placement. The daemon object path addresses device operations and can be recycled. A separate runtime mount identity binds a request to the specific current mount, including across remounts at the same path. Never store a runtime token in the layout. The current record lacks UUID and mount-instance information. Extend the existing record and platform support, keeping Files sidebar behavior and its tracked operations intact.

Use `media-optical` for optical media, `drive-removable-media-usb` followed by `drive-removable-media` for USB sticks, `drive-removable-media` for other removable/flash media, and `drive-harddisk` for fixed drives including USB SSDs. Reuse the bundled stick or drive glyph when the shared resolver misses. `folder-remote` applies only if shared discovery supplies an eligible network volume. Current discovery supplies none, so this design does not enumerate arbitrary NFS, SMB or FUSE mounts. That would require a separate decision about shared discovery and operation support.

Open uses the existing Files launch path after the worker checks the current mount. The volume context menu exposes **Open** and the current device service's unmount action when supported. Use the existing meaning of Eject in Files, which is unmounting for safe removal. Physical optical tray eject would require service support. Resolve a menu or queued action by identity, close or invalidate a menu when its target disappears, and revalidate on the device monitor thread just before dispatch. Address the live provider instance and reject a changed daemon owner, recycled object, changed media, changed mount instance or missing capability. Bind operation results to the original request. The current object-path-only unmount API cannot make this guarantee. Provider APIs with no conditional unmount primitive need coordinated qualification for object reuse and operation races. Where the backend cannot safely target the captured device, withhold the operation.

### Transfer safety and coordination

Audit every source-producing path, including clipboard publication, keyboard shortcuts, menu actions, internal drag snapshots and Wayland handoff, as well as rename and deletion. Require a real-file identity for payloads and destructive file commands. Keep Home's authorized copy and move behavior, Trash's always-trash behavior and Ctrl-at-release negotiation. Have both drop paths explicitly refuse a volume destination while no volume-aware destination authorization exists. Never redirect a refused drop to the desktop or downgrade a copy to a move.

`SubmitJob` currently carries a destination path. The Files planner captures a destination device number for its own planning, which cannot prove that Desktop selected the same mount. A pre-submit path check also leaves a race before Files opens or mutates it. Volume drops are optional and remain disabled in this batch. Enabling them later requires agreement with the Files I/O owners on an authorized destination bound to a verified mount instance and held through planning, conflict handling, execution and retry. Mutation must use a pinned directory authority or an equivalent mechanism that cannot resolve to a replacement filesystem. Validate receiving-side enforcement on both platforms before enabling either drop path.

Batch E crosses the Files storage monitor, common build wiring and platform identity support. Coordinate storage record changes, checked device operations and FreeBSD provider qualification with their owners. The current build adds the volumes C transport to Files targets. Reuse that build helper for the compositor and its relevant test roots and confirm it introduces no GVfs dependency. Review storage-bus lifetime and device capabilities before exposing actions.

Batch E exposes **Open** on verified mounts. The current UDisks unmount call
accepts no expected mount identity. A preflight comparison still leaves a race
while the provider resolves or authorizes the request, so the desktop withholds
unmount on this backend. Files retains its existing device operations.

## F. Qualification and commit boundaries

Keep B through E as separate commits. Run Debug builds and targeted unit tests through development. At qualification run `zig build test` and the affected desktop and Files integrations, including `tests/desktop_icons.py`, `tests/desktop_damage.py`, `tests/desktop_properties_lifecycle.py`, and `tests/files_trash.py`. Compare unexpected failures to the audited baseline. Run storage lifecycle coverage with the monitor against an isolated fake system bus and qualify action behavior with disposable mounted media. Cover duplicate records, system mounts, label collisions, missing UUID, disabled discovery, restart placement, mount/unmount/remount, device removal with pending work, and stale device operation results. Verify both inbound and internal drops reject volumes while file transfer remains unsupported there. Obtain FreeBSD evidence for the watcher and storage provider before claiming platform qualification.

Visually qualify the bundled Home and both Trash states in a controlled icon search path, then with an installed external icon theme and a live switch. Capture the same desktop cells at scale 1. Check the volume art and menu with the storage fixture. Defer ReleaseSafe qualification to PR preparation. Keep the feature branch unmerged pending owner approval.

`zig build test-desktop-volume-monitor -Doptimize=Debug` runs the shared
monitor against a private fake UDisks daemon. It covers mount changes,
unmount, removal and retirement while the monitor starts. The Zig unit suite
checks kernel mount attribution, placement keys, stale targets and drag policy.
Real mounted media and native FreeBSD remain separate qualification.

The owner accepted D1 continuation qualification at `52373380` after a native
Arch Linux Debug build and `desktop_damage.py` run on AMD RX 6700 XT with GLES2.
`desktop_icons.py` failed at the same camera-invariance assertion (line 184) on
that head and baseline `897e65a84f3e14a756c5a9eeb406fe0fb54da`. The cause remains
unconfirmed. Full Desktop icons integration remains a release gate.

## F1. Read-only mounted-volume Properties (follow-up)

Branch `feat/desktop-volume-actions`, based on merged Desktop system icons at
`260792b3`. The menu adds Properties beside Open; Eject is not implemented.
The read-only card uses `src/files/properties_card.zig` for identity, Open,
and metadata rows. Display mount location and filesystem type, plus capacity,
used and available bytes. No recursive totals, permissions, rename or writes.

A tokenized worker command validates the current monitor revision and mount root,
opens a directory descriptor, checks its Linux mount ID, queries `fstatvfs`
and checks identity again. It returns an explicit unavailable result on failures
or unsupported platforms. The dialog is closed on mount disappearance; closed
and replaced dialogs reject late results. The worker can still stall on a sick
filesystem and must be assessed against Desktop's worker retirement policy.

Qualification is **not yet recorded**. Run native Debug build and tests, the
Desktop integration and properties lifecycle tests, live device visibility,
capacity correctness, removal/remount during an outstanding probe, and no stale
metadata disclosure. FreeBSD capacity support is deliberately unavailable
pending a safe descriptor identity probe. Eject remains an independent safety
batch requiring a mount-instance-bound service operation.
