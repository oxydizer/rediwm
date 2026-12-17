# Theme editor and installed theme packs

Target: **rediwm 0.5.0**. Planned 2026-12-17 against master 0da7c58.

## Goal

1. Ship every theme except **RediWM Dark** and **RediWM Light** as installed packs in
   `share/rediwm/themes/<id>/theme.toml`; keep those two embedded as the fallback.
2. Global lighting is really global: everything follows `relief_light_angle`.
3. `rediwm-widget-factory`: a native demo of every control, every state at once.
4. A native theme editor (`app_kit`) that writes packs RediWM already reads, with a
   nested rediwm session as its full-size live preview (never the live desktop).

## Decisions

- Native Zig app on `app_kit`, not a web prototype.
- The editor edits the **existing** `[theme]` tokens (`ui/theme.zig` `Theme`); no new
  schema. Packs keep `[meta] format = 1`.
- Preview: nested `rediwm` with private `XDG_CONFIG/DATA/STATE/CACHE_HOME` and its own
  `REDIWM_SOCKET`; the draft is written as pack `editor-draft` and `config.toml` has
  `[theme] base = "editor-draft"`; the existing config watcher reloads. No new IPC.
- The light angle is global only; items choose a Shape (raised / inset / flat).
  Flat ↔ Neumorphic is reversible (Flat = `relief_depth = 0`, shapes kept).
- No per-item fonts.

## What rediwm already has

| Area | Reality |
| :--- | :--- |
| Format | Pack TOML: `[meta]`, `[theme]` (flat tokens), `[taskbar_theme]`, `[layout]`, `[assets]`. Parsed by `config/theme_pack.zig` + `ui/theme_file.zig`. |
| Tokens | `ui/theme.zig` `Theme`: 384 typed tokens; key lists derive from the struct (`keysOf`). |
| Discovery | `theme_pack.list`: `$XDG_DATA_HOME/rediwm/themes/<id>/` → legacy `~/.config/rediwm/themes/*.toml` → `<exe>/../share/rediwm/themes` → each `$XDG_DATA_DIRS/rediwm/themes` → embedded. First ID wins. |
| Active theme | `config.toml` `[theme] base = "<id>"` plus overrides (`writeOverrides` keeps the diff). |
| Live editing | Settings → Appearance edits tokens live and reloads through `applyLoadedConfig`. |
| Packs | `rediwm-theme` helper installs `.rediwm-theme` ZIPs; IPC `theme.list`, `theme.apply`, `theme.install`. |
| Neumorphism | `ui/relief.zig`: `relief_depth`, `relief_softness`, `relief_light_angle`, `relief_dark`, `relief_light` + per-control `*_relief`. |

## Stages

1. **Stage 1 — themes to `share/rediwm/themes`.**
2. **Stage 1a — the light follows the angle.** Today only `ui/relief.zig`,
   `taskbar/chip_button.zig` and `toplevel/control_band.zig` read
   `relief_light_angle`. Fixed direction: `button_edge_shading`
   (`widgets/button.zig`), `toggle_shaded` (`widgets/toggle.zig` `paintShaded`),
   `slider_shaded` (`widgets/slider.zig`, to confirm), the window drop shadow
   (`shadow_offset_y` only: `chrome.zig`, `toplevel/chrome_sync.zig`,
   `screenshot/capture.zig`). Must render identically at 135°; a light-following
   shadow direction is opt-in.
3. **Stage 1b — widget factory** (`rediwm-widget-factory`): pages per token group,
   each control in Default / Hover / Pressed / Focused / Disabled / Selected at once
   (forced states), page builders in a shared module the editor can reuse.
4. **Stage 2 — token catalogue:** comptime key → group, label, description,
   range/step, preview surface. Test: every `Theme` field in exactly one group.
5. **Editor MVP:** scheme row (open / Save As / Delete), Material layer (Flat /
   Neumorphic, light dial, depth, softness, shadow colours), Item dropdown + panel,
   All tokens list + TOML drawer, undo, save to `$XDG_DATA_HOME/rediwm/themes/<id>/`,
   nested-preview launcher.
6. **Later:** clickable miniature scene (real `chrome_paint`), Inspect mode from the
   widget factory, contrast/fill warnings, `.rediwm-theme` export button.

## As built

### Stage 1 — themes to `share/rediwm/themes` (branch `feat/theme-packs-share`)

- `ui/theme_presets.zig` `bundled` holds only `rediwm-dark` and `rediwm-light`;
  `fallback(dark)` picks one.
- `build.zig`: `embedded_themes` (the two above, embedded in `ui`) and
  `installed_themes` (the other 17) installed as
  `share/rediwm/themes/<id>/theme.toml`. Gold and Blackout still install their
  asset directories and Gold its wallpaper copy. `chamfer-blue` is neither
  embedded nor installed, as before (it was embedded but unreachable).
  `picker_hidden` is unchanged.
- Discovery needed no change. Packaging needed none either: the Arch PKGBUILD
  and `scripts/install-session-root.sh` copy every `share/rediwm/themes/*`,
  Nix adds `$out/share` to `XDG_DATA_DIRS`, and `<exe>/../share` covers
  nested sessions from `zig-out` and the SteamOS bundle. The greeter reads a
  flattened theme, not packs.
- **Wallpapers:** a rooted pack's `wallpaper` is looked up in
  `<root>/wallpapers/` first, then, for a bare file name that exists there, in
  RediWM's shared wallpapers (`config_runtime/theme_pack.zig` `wallpaperPath`).
  Redi Blue, Arctic Blue and Redi-Mocha keep naming the shared files; no copies.
- **Missing pack:** `loader.loadFromBytes` falls back to RediWM Light when the
  user's `[compositor] dark_mode = false`, otherwise RediWM Dark.
  `Config.theme_missing` keeps the ID that was asked for and `theme_base` names
  the fallback in use, so saving a theme change saves it on the fallback.
  Appearance shows a notice (`theme_missing_notice`) under the theme actions.
  Installing the missing pack through the helper reloads the config
  (`theme_job.zig`).
- **Tests:** a test-only module `theme-packs-all` (generated in `build.zig` by
  `allThemePacks`) embeds every shipped pack; `ui.theme_presets.every` lists
  them in tests and is empty otherwise. The theme, lock, start-menu and
  `theme_pack` tests iterate it. The Gold layout test now installs Gold into a
  private `XDG_DATA_HOME`; a new loader test covers the Dark/Light fallback.
- `po/rediwm.pot` gained the notice string only. The template was already stale
  on master (`zig build i18n-check` fails there with
  `StaleTemplateRunI18nExtract`); a full `i18n-extract` belongs in its own commit.
- Docs: `docs/wiki/Theme.md` ("Theme packs and the picker").
- Sandbox: `zig build` and `zig build test` pass except three failures that are
  also on master: `files.dirsize_tests` (root), `files.app_tests` "address
  search…" (118 vs 166) and `desktop.app_tests` "desktop shortcut picker…"
  (expects 8 menu entries; #344 removed Refresh).

### Stage 1a — the light reaches every control (branch `feat/relief-light-angle`)

- `ui/light.zig` `Rig`: the hand-made lighting was designed for a light
  straight above, alongside relief lit from 135°. `Rig.of(relief_light_angle)`
  turns it by `angle - 135`, so both kinds of shading keep their relationship
  as the light moves. At 135° the rotation is exactly the identity (quarter
  turns are snapped exact), and its helpers (`offset`, `local`, `fall`,
  `facing`) reduce to the expressions the painters used before.
- Users: button edge lines (`button.zig` `paintEdgeShading`: one strip per edge,
  highlight on edges facing the light, dark on edges facing away, weighted by
  how squarely they face it; only top and bottom draw at 135°), the shaded
  toggle (track and knob gradients, knob cast shadow) and the shaded slider
  (knob shading, metal reflection, contact shadow, the specular streak; the
  rail is a long groove, so only the light's share across it shades it).
  Taskbar chips reuse the button painter.
- Window drop shadow: `shadow_follows_light` (default false) turns
  `shadow_offset_y` with the rig (`Theme.shadowOffset`). `ShadowMemo` and
  `syncShadow` carry an x offset (the C shadow already had one), and the window
  screenshot crop grows on whichever side the shadow falls.
- Checked byte for byte: a throwaway test hashed every shipped theme (plus each
  with `toggle_shaded`, `slider_shaded` and `button_edge_shading` forced on) at
  scales 1–2 across button, toggle and slider states; master and the branch gave
  identical hashes. Kept: `light.zig` unit tests (identity, quarter turns) and
  `widgets/lighting_tests.zig` (a full turn changes nothing, other angles do;
  the shadow follows only when asked).
- Not done: Appearance has no control for the angle or the shadow switch; the
  editor's Material layer will.

### Stage 1b — widget factory (branch `feat/widget-factory`)

- `rediwm-widget-factory` (`src/widget_factory/`, `build/apps.zig`
  `utility`), an `app_kit` app like Calculator. Desktop entry with
  `NoDisplay=true`: a tool for theme authors and the editor's preview session,
  not a launcher app.
- **Forced states without touching shared input:** `gallery.zig` gives each
  cell its own `ui.input.Dispatcher` whose `focused`/`hovered` name that
  cell's control, set as `active_dispatcher` around its paint. Many controls
  can look focused at once and each focused field has its own caret, with no
  hook in `ui/`. The other states are widget data (`ButtonData.state`,
  `selected`, `disabled`, `SliderData.hovered`/`dragging` with a still
  `feel`, an open select, `ScrollState.thumb_hover`/`drag`); hover that only
  shows as the proximity glow is a pointer sample at the cell's centre. Cells
  hang from a page `frame` sized to the visible content, since a dropdown's
  list fits itself inside its tree's root.
- Columns: Try it (live, the host's dispatcher over `Page.live_root`),
  Default, Hover, Pressed, Focused, Disabled, Selected; a control without a
  state leaves the cell empty.
- Pages (`pages.zig`, shared with the editor later; `ui` only): Buttons
  (secondary, primary, destructive, ghost, with icon), Text (empty, with text,
  search; Selected = focused with a selection), Choice (checkbox, radio row,
  switch, settings switch, segmented, dropdown; Pressed = open), Ranges
  (slider, settings slider, stepper; Pressed = dragging), Lists (list row,
  scroll area; Selected = just scrolled), Miscellaneous (swatches, battery,
  avatar), Relief (12 relief-bearing controls raised/inset/flat through a
  per-cell palette; a theme without relief is shown at depth 2).
- Checked by rendering every page offscreen into PNGs for rediwm-dark,
  graphite-scarlet and classic-95 (a throwaway test).
- Not yet: secret field, multi-line text area, dialogs (card, footer order,
  badge), title tabs/rail, tooltip, progress ring, clock face; Inspect mode
  (click a control → token group) waits for Stage 2's catalogue.
- Fix (on the Stage 2 branch, as asked): the sidebar labels kept the ink of
  the theme they were built under, so a live dark → light switch left them
  white on a light sidebar; and the factory used shell tokens (`fg`, `dim`,
  `surface`). Now `app_sidebar` / `sidebarForeground()` (refreshed every
  layout) and `window_fg` / `window_dim`, with a test that switches themes and
  checks 3:1 contrast for every shipped theme.

### Stage 2 — token catalogue (branch `feat/token-catalogue`)

- `ui/theme_catalogue.zig`: `entries`, one `Entry` per `Theme` field, built at
  compile time from the struct: `group` (19 groups named for what people see:
  core colours, fonts and sizes, title bar, window frame, light/relief/glow,
  controls, dialogs, taskbar, start menu, dock, switcher and overview, popups,
  notifications, apps, settings, desktop, lock screen, screenshots, terminal
  colours), `kind` (colour, optional colour, number, boolean, relief, text,
  font rendering), a `label` derived from the key, and for numbers `unit`,
  `min`/`max`, `slider_max` and `step`. `find(key)`, `keysOf(group, buf)`.
- Groups come from ordered rules (exact keys, then prefixes, then plain
  colours to the core palette). A token no rule places is a compile error, so
  a new token cannot be missing from the editor.
- Ranges: `theme_file.numberRange(name)` now holds the limits `applyKey`
  enforced inline, and both use it (no behaviour change). A test applies every
  number's min and max and expects ±0.5 outside them to be rejected.
- Tests: every field in exactly one group, no empty group, ranges match
  `applyKey`, defaults inside, spot checks of groups, units and labels.
- Not yet: per-token descriptions (the doc comments in `theme.zig` are the
  source; comptime cannot read them, so they need a small generator) and
  translated labels; the preview surface per group (`pages.Id` for controls)
  comes with the editor's Item dropdown.

### Editor MVP (branch `feat/theme-editor`)

- `rediwm-theme-editor` (`src/theme_editor/`, `build/apps.zig` `utility`), an
  `app_kit` app with a desktop entry. `zig build test-theme-editor` runs its
  tests and the widget factory's.
- Modules, `ui`-only unless noted, in the shared-widget-library spirit:
  `draft.zig` (the `Theme` value, set by key with `applyKey`'s checks, numbers
  clamped to the catalogue's range; undo/redo of whole values, changes to one
  key within 1.2 s are one step; the draft owns its strings), `material.zig`
  (Flat = `relief_depth = 0`; Neumorphic fills only still-flat shapes from a
  table; relief colours derived from `surface` over `app_bg` by luminance),
  `items.zig` (an item per catalogue group with 2–5 key tokens and its factory
  page, tested to stay inside its group), `panel.zig` (catalogue rows by
  `Entry.kind`; edits go straight to the draft, `refresh` shows new values
  without a rebuild so drags and focused fields survive), `toml_view.zig`
  (monospace multi-line text on `ui.text_area`), `packs.zig` (+`config`:
  write/save/delete/parse with line numbers) and `preview_session.zig`
  (+`platform`). The `App` host is split by concern (`app_model`, `app_view`,
  `app_input`).
- Scheme row: pack picker (yours first), Save (Save… for built-in and system
  packs, which opens Save As), Save As (name → ID with `validId`, refuses
  existing IDs and `editor-draft`), Delete (user packs, confirmed), Undo, Redo,
  Preview session. Changing pack with unsaved edits asks to discard.
- Save writes `[meta] format = 1`, id, name (and version/author/license/
  description when set), `[theme]` through `theme.writeInto`, then the source
  pack's `[taskbar_theme]`, `[layout]` and `[assets]` verbatim, as
  `<userDir>/<id>/theme.toml` (temp file + rename). The first save from another
  directory copies that pack's files (wallpapers, icons; symlinks skipped);
  `start_button_icon` is written relative to the pack.
- Tabs: Material (Flat/Neumorphic, light angle, depth, softness, Derive from
  surface, relief colours, finishing, window shadow), Item (dropdown, key
  tokens, More…), All tokens (search by key or label), TOML (Apply/Revert;
  Ctrl+C copies the whole text, Ctrl+V pastes).
- Preview pane: the factory page for the tab or item (Relief for Material),
  built and painted with the draft (`forApp()`). Many widgets still read
  `theme.global` instead of `Renderer.palette`, so the editor lends the draft
  to `theme.global` while it builds and paints that page and restores it after.
- Preview session: `$XDG_RUNTIME_DIR/rediwm-theme-editor-<pid>` (0700) with
  private `XDG_CONFIG/DATA/STATE/CACHE_HOME`, `REDIWM_CONFIG`, `REDIWM_SOCKET`;
  the host's `REDIWM_THEME`/`REDIWM_CONFIG` are dropped. `rediwm` from the
  editor's own directory (else PATH) with `WLR_BACKENDS=wayland`, in its own
  process group; autostart opens the widget factory, Files and
  `rediwm-msg open-control-center`. The first-session welcome is marked as
  seen in the private state dir (it covered the preview and held the
  Control Center). Edits reach it at most every 120 ms: the
  pack first, then `config.toml` (the watcher sees only that directory). Its
  exit is watched through a pidfd; stopping signals the group and removes the
  directory.
- Tests: draft (coalescing, undo/redo, checks), material (round trip),
  items, packs (write/read back, IDs, save/copy/delete, parse error lines,
  active base), panel (edits and refresh), toml view, preview-session files,
  and the App end to end (open a built-in pack, go neumorphic, Save As, save in
  place, render every tab offscreen, delete; TOML apply and its error line).
  Looked at offscreen renders for rediwm-dark, rediwm-light and
  graphite-scarlet (throwaway test, not committed).
- Not checked in the sandbox (no compositor): the nested preview session
  itself; only the files it is given are tested.
- Follow-ups on the same branch: the scheme picker works (a press on its
  list closed it before the release; while a toolbar list is open its clicks
  are the toolbar's alone), a **light dial** above the Relief preview:
  Gemini's "Dimple Knob" (chosen with Alex), `dial.zig` (`ui`-only): a raised
  knob drawn with `ui.relief` in the draft's own relief and lit from the angle
  it shows (a flat draft is drawn at the neumorphic defaults), a dimple with
  the accent dot at the light's direction, ticks at the eight 45° detents (the
  current one in the accent), "Light from 148° · Near North-West"; whole
  degrees snapped to a detent within 3°, one undo step per turn, the **draft's fonts** in the preview pane (`lendDraft` also lends
  `theme.font`/`mono_font` through `text.setPreferredFamilies` while the page
  is built, measured and painted, only when they differ from the user's), a
  **prompt on closing** with unsaved changes, and **selection in the TOML
  text** (Shift+keys, drag, Ctrl+A; typing replaces it; Ctrl+C copies it, or
  the whole pack when nothing is selected).
- **Colour picker** (RediWM had none): `ui/widgets/color_picker.zig`, a
  standalone widget like the clock face (host-owned `Picker` state,
  `Layout.of(box)`, `press`/`drag`/`release`/`key`, Cairo `paint`): a
  saturation/value square, hue and opacity strips, before/after (click
  "before" to go back), a box for the host's hex field (`Layout.hex`,
  `formatHex`/`parseHex`: `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`) and a row
  of up to 10 suggested colours, as many as fit without overlapping; HSV
  conversions with round-trip tests. Meant for reuse (a future paint app). In the editor (`app_picker.zig`) a colour row's swatch
  opens it beside the swatch; edits reach the draft live (one undo step per
  gesture), the picker's own hex field (a shared text field; Enter closes, Escape leaves
  the field) and the row's hex field follow it and each other, suggestions are
  the draft's own main colours, and a click outside, Escape or Enter closes it.
- Not yet: the plan's "Later" items (miniature scene, Inspect mode,
  warnings, export, descriptions, translated catalogue labels).
