# Desktop sticky notes

Implemented on `feat/sticky-notes`. See [the user guide](../../README.md#sticky-notes)
and [desktop maintenance notes](../../src/desktop/AGENTS.md#sticky-notes).

## User experience

Right-click an empty part of the desktop and choose **New Sticky Note** beside **New File**.
A blank card opens at the original click, shifted just enough to fit. Start typing straight
away. Notes save automatically and come back where you left them at the next login.

Use the supplied `sticky-notes.png` as the visual reference. Aim for the proportions of
“Scratch” by default, around 360 × 180 logical pixels. Allow a compact, untitled one-liner
like “Ship it.” and larger cards like “Today”. Use rounded translucent panels, a fine
border, a soft shadow, a slightly darker header, a coloured dot, an optional bold title
and a short accent line above a monospaced body. Use theme text sizes and foreground
colours. Start with the theme accent and 80% background opacity. Keep text and controls
opaque as the background fades.

| Action | Behaviour |
| --- | --- |
| Click the body | Edit wrapped plain text in place. Support multiple lines, selection, cut, copy, paste and scrolling. Clicking elsewhere or pressing Escape finishes editing and keeps the text. |
| Double-click the title area | Edit the optional title. Enter returns to the body. An empty title leaves the header available for dragging. |
| Drag the header | Move freely, including between monitors, independently of the desktop icon grid. Clicking a note raises it above other notes. |
| Drag any edge or corner | Resize with the matching cursor. Reflow text and reserve enough space for the controls and one line. Escape during a move or resize restores the starting bounds. |
| Right-click the note | Choose **Accent colour** or **Background opacity**. Offer the theme accent, red, orange, purple and green, and 40%, 60%, 80% or 100% opacity. Mark the current choices. Apply changes to this note only. |
| Click the pin | Lock or unlock its position and size. Text stays editable. |
| Click × or choose **Delete Note** | Confirm before deleting a note with a title or body. Empty notes can go immediately. |

Notes sit above icons and below application windows, shared across workspaces like the
desktop. They have no taskbar, dock, Alt+Tab or tiling entries. They follow the existing
desktop enable setting. Disabling the desktop hides notes and preserves the saved data.

## Implementation

1. **Create and display a note.** Keep one collection with stable IDs and stacking order
   in `src/desktop/app.zig`. Keep the note model, layout and painting in focused desktop
   modules. Wire the translated command through `app_actions.zig` and `menu.zig`.
   Capture the click position and output before repositioning the menu or snapping an
   icon cell. Keep menu labels, hints, separators and actions aligned, including Paste.
   Use the desktop scene in `embedded.zig` with a retained buffer per note. No
   `Toplevel`, separate process or taskbar filtering is needed.

2. **Edit and save real text.** Reuse `src/files/editor.zig` with `multiline`,
   `ui.text_area` and `ui.text_area_paint`. Extend shared measurement and painting
   together for monospace and invalidate layout on font or scale changes. Use desktop
   shell focus and compose handling. Give the active field first claim on desktop
   shortcuts so Delete and Ctrl+V cannot affect files. Route text through `host.zig`
   to the existing clipboard helpers. Discard a late paste after focus changes or a
   note disappears.

   Resolve the data directory with the existing `config.app_theme.follow.dataHome` helper.
   Store a versioned JSON file at `$XDG_DATA_HOME/rediwm/sticky-notes.json`, falling
   back to `~/.local/share/rediwm/sticky-notes.json`. Save ID, title, body, output
   name, output-local logical rectangle, stack order, pin, colour and opacity together.
   Keep this user data separate from icon layout and the Desktop folder.

   Load once per desktop activation. Keep note I/O separate from icon scans in
   `watcher.zig`. Save an owned snapshot after a short typing pause, with a maximum
   delay for continuous typing. Save immediately on blur, completed moves, resizes,
   style changes and deletion. Drain the latest snapshot before the worker stops.
   Use atomic replacement with mode `0600`. Bound and validate input. Report save
   errors, retain unsaved edits and protect unreadable or newer files from being
   overwritten by an empty collection.

3. **Move and resize on every display.** The current icon canvas and frame scheduling
   target the primary output. Extend desktop picking, menu placement and frame scheduling
   for notes on each enabled output without duplicating the icon grid. Use the same
   desktop transform for painting and hit testing. Fit each card to `Output.usableBox()`.
   If a monitor disappears, show its notes on the primary and retain their preferred
   placement for reconnection unless the user moves or resizes them.

   Share one layout between paint and hit testing. Check menus and dialogs first,
   then notes front to back, then icons and background. Keep the desktop pointer grab
   through release. Keep move and resize separate from `App.dragging`, which can
   start a Wayland file transfer in `input/motion.zig`. Cancel grabs safely on
   lock, output loss or desktop teardown. Respect existing blank-space pass-through
   in `icon_only_input` mode.

4. **Finish appearance and controls.** Reuse shared buttons, icons, confirmation
   dialogs and `ui.context_menu`. Apply opacity to the panel fill. Repaint translucent
   buffers from clear and damage old and new bounds including shadows. Moving a note
   should reuse its existing image. Idle notes should schedule no frames or timers.
   Keep notes out of the greeter and never log note contents.

## Checks before merging

- Extend `src/desktop/app_tests.zig` and the existing desktop integration fixtures.
  Cover the changed menu order, typing Unicode and newlines, text versus file paste,
  overlap, pinning, cancelling a drag and confirming deletion.
- Restart the compositor with the same isolated data directory immediately after an
  edit. Verify exact text, geometry and appearance, and that deleted notes stay gone.
  Repeat with a missing display and a malformed file. Check save failure feedback.
- Use `tests/desktop_icons.py` and `tests/desktop_damage.py` to check existing desktop
  actions and compare settled screenshots after moves and resizes at scales 1 and 1.5.
  Check both desktop camera settings, mixed-scale monitors and the reference on light
  and dark wallpapers. Confirm no new window list entries or keyboard focus leaks.
- Run Debug and ReleaseSafe builds, `zig build test`, translation checks and the
  affected headless suites. Verify a real login after reboot.

## Scope and limits

Each of the 128 notes can hold a 512-byte title and 16 KiB of plain UTF-8 text.
The collection is local to the user and saved in a private, unencrypted file.
The desktop loads it once per activation. Concurrent sessions that share the
same data directory do not merge edits.

Typed bullets work as ordinary text. Interactive checklists like “Today”,
Markdown, Super+N, always-on-top mode and creating a note directly from a
clipboard item remain outside this version.

The headless suite in `tests/desktop_notes.py` starts a fresh compositor
on the same data directory, including after an edit with no autosave delay.
It also covers monitor loss and return, both desktop camera settings,
a malformed file, and confirmed deletion. A physical reboot and monitor
unplug still need a hardware session.
