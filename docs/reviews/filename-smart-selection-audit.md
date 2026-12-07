# Filename selection audit — 2026-12-07

## Findings
- `src/ui/input_pointer.zig` already dispatches single/double/triple clicks to cursor placement, word selection and select-all. Its counter uses time and distance but does not explicitly bind the run to a field in pressInText. Ordinary text selection must remain unchanged.
- `src/ui/widgets/text_input.zig` provides UTF-8 byte-boundary selection primitives.
- Files uses a separate `src/files/editor.zig` model, with cursor/anchor/select_all and stemLength. Its existing stem rule strips a preceding .tar regardless of final suffix. The chooser uses selectStem on initialization and tab focus.
- `src/files/app_chooser.zig` routes filename presses through app_paint.placeCaret and arms drag. `app_buttons.zig` does likewise for rename and generic dialogs; `app_archive_create.zig` handles archive name separately. `app_keyboard.zig` activeEditor also includes non-filename fields, so blanket changes are inappropriate.
- `src/files/editor_field.zig` performs Cairo-based hit testing. `app_pointer.zig` extends drag selections.
- Image viewer Save uses Files Editor but has separate hit testing in `src/images/app_dialogs.zig` and press/drag dispatch in `app_input.zig`.
- Desktop rename uses the UI widget primitives directly in `src/desktop/rename.zig`, with separate pointer dispatch in `app_pointer.zig`. Initial selection currently uses the last dot, and a test explicitly expects archive.tar for archive.tar.gz. Folder rename selects the whole name.
- `src/files/archive.zig` candidate recognizes .tar.gz, .tar.bz2, .tar.xz, .tar.zst (case insensitive), among other single suffixes. Share compound suffix policy without importing archive I/O into UI.
- `src/ui/input_caret.zig` defines 400 ms and 4 logical pixel multi-click thresholds. Files terminal selection already cycles click count modulo three.

## Remaining inventory
Trace all filename field constructors, portal launch paths, folder/name distinctions, archive name suffix presentation, and native application dialogs before declaring coverage complete. Confirm character hit testing versus nearest caret boundary at separator edges. Audit focus, dismissal, mutation and drag reset paths. Third-party independent dialogs are outside scope.

No builds or runtime tests performed during this source audit.
