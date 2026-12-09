# Plan: configurable semantic dialog button order

Status: Stages 1–5 committed on `feat/dialog-button-order`, 2026-12-09.
Debug build and `zig build test` pass in the sandbox; qualification on the
owner's machine is Stage 6 (see "Progress"). Written from a read of master
`d748c90` in a sandbox that cannot build the compositor (wlroots 0.20 and its
Wayland stack are not installable there), so line references are from reading.
Branch `feat/dialog-button-order`.

## Goal

One shared policy decides where the primary action of a dialog footer sits.
A single user preference, `[compositor] dialog_button_order`, picks between

| Dialog | `trailing` (default) | `leading` |
|---|---|---|
| Confirmation | Cancel · OK | OK · Cancel |
| Unsaved changes | Discard · Cancel · Save | Save · Discard · Cancel |
| Delete | Cancel · Delete | Delete · Cancel |
| Authentication | Cancel · Authenticate | Authenticate · Cancel |
| Information | Close | Close |

The preference moves buttons. It never changes what an action does, its
emphasis, its destructive look, the Enter default or the Escape action.

## Decisions

* **The preference is `[compositor] dialog_button_order = "trailing" | "leading"`**,
  an `.enumeration` field in `CompositorConfig` (`config/loader.zig`,
  `loader_fields.zig`, `default.zig`). Invalid values follow the existing
  enumeration diagnostics; a missing key is `trailing`. It is not a `[theme]`
  key and is not read from theme packs.
* **The policy lives in `ui/widgets/dialog_footer.zig`**, a model with no
  state, beside `dialog.zig` (which stays chrome only: frame, titlebar, header,
  inset). `dialog.zig` paints; the footer model orders and lays out. It imports
  nothing beyond `std` and the shared rectangle type (`paint.ClipRect`), so it
  never reads configuration, compositor state or performs an action.
* **The process's current preference is `dialog_footer.preferred`**, set the
  way `value_format.time_format` already is: by `server/setup.zig` at startup
  and `config_runtime/apply.zig` on reload in the compositor, and by
  `app_kit.settings.ThemeUpdate.apply()` in app clients. Layout functions take
  the order as an argument; hosts pass `preferred` and record which order they
  painted with.
* **Actions are identified by the host's own enum**, never by visual index.
  `Footer(Id)` maps declared actions to rectangles; paint, hit testing, hover,
  `button_interaction.Control` slots, focus, damage and projection all go
  through that mapping. Controls are indexed by declaration slot, so feedback
  follows a button when it moves.
* **Roles are semantic, separate from paint variants:** `primary`,
  `secondary`, `cancel`, `dismiss`. `destructive` and `emphasis` are separate
  fields. A footer without a `primary` keeps its declared order in both modes
  (Files conflicts, Information dialogs); the resolver never promotes an action.
* **Enter and Escape are declared, not positional.** `Spec.default` names the
  Enter action (or none); Escape takes the `cancel` action, else `dismiss`.
  Tab traversal walks the displayed order and skips disabled or hidden actions.
* **Press safety is by identity.** `Press(Id)` records the pressed action and
  the order it was laid out with. A release executes only if the same action is
  under the pointer in a layout with the same order; an order change cancels it.
  Hosts that act on press (Files, Images, the delete dialog) hit test against
  the order they last painted, so a reload that lands between a paint and a
  click cannot move the target under the pointer.

### Ordering rule

Trailing: `[secondary…] [cancel/dismiss] [primary]`.
Leading: `[primary] [secondary…] [cancel/dismiss]`.
Secondaries keep their declared relative order. With no primary the declared
order is kept as is.

### Layout

`Footer(Id).layout(actions, order, area, .{ .arrangement, .gap, .height })`:

* `.compact`: natural widths (caller-measured label width through
  `button.naturalSize`, floored by `min_width`), right-aligned in `area`. If
  the row overflows it falls back to `.fill`.
* `.fill`: equal widths across `area` (Files conflict and quit dialogs, the
  Images three-button row, polkit's two large buttons).
* `.stacked`: one action per row, primary nearest the bottom edge in trailing
  mode and nearest the top in leading mode, for narrow dialogs such as the
  delete dialog's existing two-row footer.

Rectangles never overlap and are clipped to `area`; zero-width areas yield no
slots rather than invalid rectangles.

## Inventory

"Order now" is the left-to-right order on master. "Dispatch" is when an action
runs. Geometry owners marked *dup* repeat the same layout in several places.

### Compositor process

| Dialog | Source | Actions (role) | Order now | Enter / Escape | Geometry, dispatch | Settings path |
|---|---|---|---|---|---|---|
| Delete / Move to Trash / Empty Trash (Desktop) | `delete_dialog.zig` via `desktop/app_*.zig` | Cancel (cancel), Move to Trash · Delete permanently · Empty Trash (primary, destructive), Close chrome (dismiss), Delete permanently checkbox | Cancel · Confirm | Enter confirms **even when permanent**; Escape cancels; Tab cycles cancel→toggle→confirm | `Geometry.init`/`target`, press | compositor config |
| Authentication | `polkit/dialog.zig` | Cancel/Close (cancel), Authenticate (primary) | Cancel · Authenticate | Enter submits from field or Authenticate, cancels from Cancel; Escape cancels; Tab input→cancel→unlock→action | constants `cancel_box`/`unlock_box`, **release** (`pressed`) | compositor config |
| Wi-Fi join | `network/popup.zig` | Join (primary), Cancel (cancel) | Join · Cancel | focus-based | hand-laid `addHit`, popup dispatch | compositor config |
| Settings forms | `control_center/sections/*` widget trees | see below | mixed | widget focus | tree arrange, **release** (dispatcher) | compositor config |

Control Center rows with a Cancel and a submit button, built as widget trees:

| Form | Source | Order now |
|---|---|---|
| Add user, change password | `users.zig` `formButtons` | Cancel · Create user / Save password |
| Key generate/import/trash | `keys_forms.zig` | Submit · Cancel |
| Connection editor | `network_editor.zig` | Forget (ghost, left) … Cancel · Save |
| Wi-Fi connect | `network.zig` | Cancel · Connect |
| Firewall add rule | `firewall_rules.zig` | Add · Cancel |
| Printer authentication | `printers.zig` | Authenticate · Cancel |
| Bluetooth forget confirmation | `bluetooth.zig` | Forget Device · Cancel |
| Reset shortcuts confirmation | `shortcuts.zig` | Reset built-in shortcuts · Cancel |
| Shortcut recorder | `shortcuts.zig` | Save · (Unassign) · Cancel |

These migrate through one tree helper that orders children with the resolver
(`panel.footerRow`), so the existing `.button` dispatch, focus and projection
keep working. Rebuilding a page already resets the dispatcher; the helper
gives each button a stable `name` so hover and focus survive a reorder.

### Files (`rediwm-files`, separate process)

| Dialog kind | Actions | Order now | Enter / Escape | Geometry, dispatch |
|---|---|---|---|---|
| new folder/file, new branch, rename (dialog), bookmark label, torrent source/destination | OK or Create (primary), Cancel | OK · Cancel | Enter confirms, Escape closes | `app_dialog_buttons.Footer` index `box`/`hit`, press, index→action in `app_buttons.dialogClick` |
| `git_switch` | Switch (primary), Cancel | Switch · Cancel | Enter switches | same |
| `terminal_close` | Close (primary, destructive), Cancel | Close · Cancel | **Enter closes the shell** | same |
| `quit_jobs` | Keep running (primary), Stop them (secondary, destructive), Cancel | Keep · Stop · Cancel (fill) | Enter keeps, Escape cancels | same, index→`Choice` array |
| `conflict` | Skip, Merge (optional), Rename (secondary), Cancel; Apply to all checkbox; S/M/R/C mnemonics | Skip · [Merge] · Rename · Cancel (fill) | Escape cancels; letters | same, index→`ConflictAction` array |
| `trash_confirm` | shared delete dialog | as above | as above | `delete_dialog.Geometry`, press |
| `git_commit` | Cancel (cancel), Commit (primary, disabled until valid/busy), Close chrome | Cancel · Commit | Ctrl+Enter commits (multiline editor owns Enter) | `git_commit_dialog.geometry`, press |
| `create_archive` | Cancel, Create (primary), format/compression dropdowns | Cancel · Create | Enter creates (dropdown closed) | `archive_create_dialog.geometry`, press |
| `archive_password` | Cancel, Unlock (primary) | Cancel · Unlock | Enter submits | `archive_password_dialog.geometry`, press |
| `open_with` | Cancel, Open (primary) | Cancel · Open | list owns Enter | `open_with.zig` geometry, press |
| `properties`, `trash_properties` | Close chrome only | — | Escape closes | Information; no footer to order |
| rename card | ✓ Rename, ✕ Cancel (icon buttons beside the field) | ✓ · ✕ | Enter/Escape | inline editing control: excluded |
| File chooser footer | Filter dropdown, Cancel, Open/Save/Select/Replace (primary) | Filter · Cancel · Accept | chooser focus | `chooserRect`, press |

### Other native applications

| App | Dialog | Actions | Order now | Enter / Escape | Geometry, dispatch | Follows settings live |
|---|---|---|---|---|---|---|
| Editor | close unsaved tab/window | Cancel, Discard (secondary, destructive), Save (primary) | Cancel · Discard · Save | Enter/Space run `close_choice` (initially Save); Tab/arrows cycle; Escape cancels | *dup*: `app_paint.paintClose`, `app_input` (press), `app_controls` ×2 | **no** (startup only) |
| Images | save copy | Cancel, Save as… (primary) | Cancel · Save as… (fill) | Enter saves | `dialogButton(index)`, press, index dispatch | yes (`window_loop`) |
| Images | unsaved edits | Cancel, Discard (secondary, destructive), Save as… (primary) | Cancel · Discard · Save as… (fill; Discard painted `.primary`) | Enter → Save as… | same | yes |
| Images | move to Trash | shared delete dialog | | | | yes |
| PDF | password | Cancel, Unlock (primary) | Cancel · Unlock | Enter submits | *dup*: `app_paint`, `app_pointer` hit and damage | **no**, sandboxed after start |
| PDF | information | Cancel and OK, both dismiss | Cancel · OK | | same | **no** |
| RediTerm | close running jobs | Cancel, Close tab/window (primary, destructive) | Cancel · Close | focus starts on Cancel; Enter/Space activate focus | widget tree, **release** | yes (`window_loop`) |
| System Monitor | force quit | Cancel, Force quit (primary) | Cancel · Force quit | focus starts on Cancel | widget tree, **release** | yes (`window_loop`) |

### Excluded or reviewed separately

* Lock screen, greeter, `rediwm-dm`: no Cancel/primary footer (Unlock/Log In
  is a single submit beside the field; Power/Restart are tiles). The greeter
  never reads the user's configuration and gains nothing here.
* Inline editing controls: Desktop rename popover (`desktop/rename.zig`),
  Files rename card, Editor find/replace bar, RediTerm find bar.
* Toolbars and rows: screenshot selector toolbar, Transfers row Cancel,
  Control Center Lock/Unlock, Remove/Forget arming buttons, Images crop Apply,
  Services Restart.
* Third-party and portal dialogs not drawn by RediWM.
* `app_kit/window.zig` close control (chrome).

## Settings propagation

* Compositor: `server/setup.zig` sets `preferred` from the loaded config;
  `applyDiff` sets it on reload and, when it changed, repaints compositor
  dialogs (polkit, Desktop, the Wi-Fi popup) and refreshes Control Center.
  Control Center writes through `setting_save.saveCompositor` and applies at
  once, like `switcher_style`.
* App clients: `ThemeUpdate` gains `dialog_button_order`, `apply()` sets
  `preferred`. Files (worker) and every `app_kit.window.run` app (RediTerm,
  System Monitor) already apply updates live.
* Editor now watches the settings files too (`app_kit.settings_watch`);
  Images is an `app_kit.window.run` app and already did. **PDF** reads them
  once before its sandbox closes the filesystem and keeps the order it
  started with (accepted exception).

## Reload safety

A host that keeps a press across events (polkit, widget trees) stores a
`Press(Id)`; on an order change it cancels the press, recomputes the layout,
keeps keyboard focus by action id, retargets hover and projection, and damages
the union of the old and new footer. Widget trees rebuild their footer row,
which resets the dispatcher, and restore focus by button name. Hosts that act
on press store the order they painted with and hit test against it until the
next paint.

## Intentional keyboard changes (separate commits)

1. Delete dialog: Enter without a focused button confirms only **Move to
   Trash**. For **Delete permanently** and **Empty Trash** Enter does nothing
   unless a button has keyboard focus (focus still starts on Cancel). Today
   Enter deletes permanently.
2. Delete dialog: the first Tab reveals keyboard focus on Cancel instead of
   moving it; later Tabs walk the checkbox, then the buttons as displayed.
3. Tab traversal follows the displayed order everywhere it exists (delete
   dialog, polkit, Editor, RediTerm, System Monitor, Control Center).

4. Files small dialogs gained button focus (Tab in displayed order, a text
   field is a stop between the last and first button; Enter/Space run the
   focused button). `terminal_close` has no Enter default any more.

## Label changes (separate from the mechanical migration)

* PDF information: Cancel + OK → Close.
* Files generic input dialogs keep OK where the action is generic and use
  the existing Create/Rename labels where they already exist.

## Overlapping work

PR #205 (`feat/files-live-search-reconciliation`, LS) edits
`files/app_dialogs.zig`, `app_buttons.zig` and `app_keyboard.zig`, near the
properties request paths, `closeDialog` and press handling, not the footer
branches. The Files migration here stays inside `app_dialog_buttons.zig`, the
footer section of `app_paint.zig`, the footer branch of
`app_buttons.dialogClick` and `handleDialogKey`'s footer cases, and does not
touch conflict resolution (`resolveConflictDialog`), Apply to all, workers,
authorization or transfer admission. To be posted on
`Mel34/rediwm-coordination` before the Files commits land.

## Stages

1. This document.
2. `dialog_footer.zig` with tests; preference type.
3. Config field, defaults and docs, `ThemeUpdate`, compositor apply, Control
   Center row (Appearance → Interface) with search index entry.
4. Representative migrations: Files generic two-button footer, the shared
   delete dialog, the Editor close prompt, the Files conflict footer, polkit.
5. Remaining dialogs in reviewable commits; delete Files' `Footer.box(index)`
   and the duplicated Editor/PDF geometry once unused.
6. Qualification on the owner's machine (Debug, ReleaseSafe, `zig build test`,
   `tests/polkit*.py`, `tests/control_center.py`, Files and editor suites),
   screenshots in both modes with real pointer activation.

## Other toolkits

Added on the owner's request after the native migration.

* **Qt:** qt5ct/qt6ct read `[Interface] buttonbox_layout`, a
  `QDialogButtonBox::ButtonLayout`, and reload when their config directory
  changes (`qt5ctplatformtheme.cpp`). `trailing` writes 3 (GnomeLayout:
  Discard · Cancel · Save), `leading` 2 (KdeLayout: Save · Discard · Cancel).
  Written only while RediWM colors Qt apps (`rediwm/app-colors.conf`
  `[Applications] qt=true`): their platform theme is then qt5ct/qt6ct and
  RediWM already owns those files. New dialogs follow; open ones keep their
  layout.
* **GTK 3:** with `leading`, `gtk-alternative-button-order=true` in
  `gtk-3.0/settings.ini`. GTK applies it only to dialogs that still call the
  deprecated `gtk_dialog_set_alternative_button_order` (its own message
  dialogs do), at the app's next start. RediWM records that it wrote the key
  (`[Dialogs] gtk_alternative_button_order`) and removes it on `trailing` only
  then, so a user's own setting stays.
* **GTK 4 and libadwaita:** no setting; their order is `trailing`.
* `config/app_dialog_order.zig` does the writing, on the app colors worker
  (`app_colors.syncDialogOrder`, at startup and on a change) so it never races
  a palette export over qt5ct/qt6ct.conf; every colour export writes it too.
  Settings says which apps follow under the row.

## Decisions (owner, 2026-12-09)

1. Editor and Images follow the preference live; PDF keeps the order it
   started with.
2. Files small dialogs get button focus first, then `terminal_close` loses
   its Enter default. Both done.

## Remaining exceptions

* PDF: preference read at launch (sandbox).
* Files form dialogs (commit, create archive, archive password, chooser),
  Open With, Editor and PDF read the preference when they lay out instead
  of pinning it per frame; a click within one frame of a change can hit the
  new layout before it is painted. Polkit, the delete dialog, Files small
  dialogs, Images and widget-tree prompts pin or rebuild.
* Inline controls stay as they are: rename popovers, find bars, the
  shortcut recorder row.
* Lock screen, greeter and `rediwm-dm` have no Cancel/primary footer.

## Progress

| Commit | Scope |
|---|---|
| plan | this document |
| `ui: shared semantic dialog footer layout` | `dialog_footer.zig` + 13 tests (run standalone in the sandbox) |
| `config: dialog_button_order …` | config field, default file, wiki, `ThemeUpdate`, compositor apply, Settings row, search entry, `.pot` |
| `polkit: …` | polkit footer, reload-safe press, leading-order clicks in `tests/polkit_dialog.py` |
| `delete dialog: …` | Files/Desktop/Images delete confirmation, Enter and Tab changes |
| `editor: …` | close prompt; `tests/editor.py` click moved to Discard's new slot |
| `files: small dialog footers …` | generic OK/Cancel, quit, conflict footers; hover tests in both orders |
| `files: archive password …` | native form |

Stage 5 commits: Editor live follow; Files button focus and no Enter
default for closing a terminal; Images; PDF (Information shows Close);
RediTerm and System Monitor; Files commit, create archive, Open With and
chooser; Wi-Fi popup; Settings forms (`panel.footerButtons`).

Sandbox qualification (Ubuntu 24.04, Zig 0.17.1, wayland 1.24,
wayland-protocols 1.47, libdrm 2.4.131, xkbcommon 1.13.1, pixman 0.46.4,
libdisplay-info 0.3.0 and wlroots 0.20.2 built from checksum-verified
Ubuntu archive sources into a private prefix): Debug `zig build` passes;
`zig build test` passes except `dirsize: an unreadable folder`, which fails
only as root (passes unprivileged). Headless integration tests cannot run
there: wlroots needs a DRM render node and the sandbox has none.

Owner qualification so far (2026-12-09): `zig build`, `zig build test` and
`zig build test-files` (1012 passed, 6 skipped) pass; `tests/polkit_dialog.py`
passes, including real clicks in leading order; visual check in both orders
passes. `tests/editor.py` passes under SSD and with
`REDIWM_EDITOR_FORCE_CSD=1` (with the stale-step and close-crash fixes from
#226, now on master). Still to run: `tests/wifi_popup.py`,
the Settings tests, `zig build test-file-chooser`, ReleaseSafe, and real Qt
and GTK 3 apps in both orders.
