# Filename-aware selection

## Contract
Plain single click places caret and clears selection; double click selects complete stem or extension without the leading separator; double click on separator selects only that dot; triple click selects all. Internal dots and spaces in the stem remain part of it. Recognized compound archive suffixes (.tar.gz, .tar.bz2, .tar.xz, .tar.zst) are one extension, case insensitive. Leading-dot-only names and names without extensions select as a whole. Trailing dot without extension is treated as part of the name. Folder names are whole-name fields. Preserve Shift-click, keyboard editing, clipboard, IME, drag and ordinary text behavior.

## Stages
1. Source audit: see docs/reviews/filename-smart-selection-audit.md. Expand inventory during integration.
2. Implement allocation-free shared UI filename range policy and deterministic click sequence helper. Share compound suffix recognition with archive candidate and existing initial stem selection. Unit test empty, hidden, multi-dot, compound, uppercase, Unicode, separator and out-of-range positions.
3. Integrate Files chooser (including portal), rename/new-file, archive name, Desktop rename/new-file and Image Save. Audit remaining native fields. Use field-local click tracking with reset on focus/lifecycle/edit/drag changes, existing thresholds and a 1-2-3 cycle. Do not arm drag after double/triple selection. Distinguish clicked character from caret insertion boundary. Preserve folder and non-filename semantics.
4. Add integration tests for click dispatch, selection replacement, reset and drag, including cross-field clicks and reopening dialogs. Run test-ui, test-files, compositor tests and native app builds; manually exercise actual dialogs and Unicode/scaled geometry. ReleaseSafe qualification before PR.

No filesystem mutations or new dependencies required. No master merge without approval.
