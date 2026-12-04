# Shared Desktop file opening and Open With

Status: implementation pending; no live validation.
Base: upstream master 9dd74c655bcdba3aa29d6f02b25301cfcd0de3c0.
Reference: Mel34/rediwm fix/desktop-inbound-dnd:docs/plans/desktop-files-integration.md.
Worktree: ~/Projects/rediwm-desktop-file-opening.

## Evidence and goal

Desktop watcher currently launches ordinary files through xdg-open; Files exposes associations.launchDefault and Applications.launch. Desktop has a separate catalog picker for Open With while already using files/open_with.State for Add App shortcuts. The shared widget owns geometry, rendering, filtering, navigation, scrolling and association persistence. Firefox selection is not yet proven: inspect detected MIME, GIO default, xdg-mime default and actual xdg-open dispatch for a disposable affected file. Do not change defaults or hardcode browsers.

## Architecture and ownership

One host-neutral association and launch policy in Files modules. Desktop retains trusted launcher checks, app_scope placement, directory opening and shortcut creation. Audit whether GIO launch preserves placement and error reporting before replacing worker dispatch. Keep blocking MIME/catalog work off the compositor where practical; own paths across async boundaries, reject stale results and release resources on cancellation or destruction. No imports of Files App/Client into Desktop.

Use the existing Open With State and its geometry, draw/drawWindow, searchKey, key, click, motion, pointerButton, wheel and open methods. Audit Files host text editor and dialog lifecycle before choosing a narrow Desktop adapter. Match search editing, focus, scrolling, recommended/all filtering, remember checkbox, error handling, Escape, outside dismissal, scaling and theme. Preserve Add App shortcut mode and its distinct catalog and completion semantics. Coordinate dialog lifecycle changes with Properties; avoid broad changes to app.zig.

## Sequence

1. Trace Files default opening, MIME and explicit selection call chains, launcher execution and error handling; trace Desktop worker dispatch and picker lifecycle. Record exact divergence and unresolved live evidence.
2. Unify ordinary file launch policy, preserving directory and trusted launcher branches. Ensure failure opens the shared picker or reports the same actionable error as Files; no silent fallback to unrelated apps.
3. Wire shared picker through narrow Desktop adapter, including owned selected paths and lifecycle. Preserve Add App.
4. Remove only superseded ordinary Open With catalog/render/input code. Update area notes and add targeted regression tests.
5. Validate and commit implementation separately from this design checkpoint.

## Acceptance

Same file and association environment resolve identically in both hosts. Test unknown MIME, absent default, explicit selection, remembered default, mixed types, directories, trusted/untrusted launchers, failed launch and cancellation. Verify placement, URI/Exec handling and no unexpected default changes. Compare picker visually and exercise search, Tab/Shift-Tab, arrows, Enter, Escape, wheel, compact geometry, scaling, focus restoration and Add App. Verify stale async results cannot reopen dismissed dialogs.

Run zig build test, zig build, zig build -Doptimize=ReleaseSafe, relevant integration tests, zig fmt --check on touched Zig files and git diff --check. Record actual results; live tests on user's machine are required. Do not merge master.

## Exclusions

DnD, transfers, deletion, Properties and Trash properties. No whole-file rewrites or unrelated formatting. Keep changes reviewable and coordinate overlapping dialog fields with parallel workstreams.

## Shared policy migration

Files is authoritative. Extract host-neutral application selection first, migrate Files without changing its behaviour, then migrate Desktop. Include bundled editor, audio and PDF preference rules and explicit overrides. Delegate Files-specific navigation and archive/torrent workflows rather than duplicating them. Preserve Desktop placement and trust. Re-audit current upstream before editing; the earlier audit was against e81089aa.
