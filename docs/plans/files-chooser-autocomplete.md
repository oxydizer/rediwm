# Native file chooser autocomplete

Date: 2026-12-15
Status: Design proposal; implementation and qualification pending.
Source: Gemini filename autocomplete prototype handoff, adapted to RediWM.
Source inspection: 7077d16976b5d0b5e6fa8de6265fd245567165b8.

## 1. Scope and architecture

Autocomplete assists the existing Files chooser; it does not replace it.
Support Open and Save filename fields, path completion and multiple-file Open.
Keep folder-only chooser behavior unchanged. No portal protocol change, new
Wayland surface, generic autocomplete framework or recursive search.

Reuse:
- src/files/app_chooser.zig: layout, focus, collectChooser, finishChooser and Replace confirmation.
- src/files/chooser.zig: options, MIME and glob filters.
- src/files/editor.zig: UTF-8 editor, caret, selection and clipboard.
- src/files/app_keyboard.zig and app_buttons.zig: event routing and selection.
- src/files/io_requests.zig: asynchronous chooser checks.
- src/session/file_chooser.zig: existing portal and process lifecycle.

Proposed modules:
- chooser_completion.zig: pure parsing, formatting, matching, ranking and completion; no I/O, rendering or application state.
- app_chooser_completion.zig: chooser-specific controller, requests, overlay and input routing.

Verify worker ownership, cancellation and render ordering against the branch
base before implementation. Preserve existing filesystem authorization and
mutation synchronization contracts; no dependency on unfinished safety work.

## 2. Presentation

Anchor an in-window overlay above the filename field using chooserRect(0).
Use the same geometry for paint and hit testing. Clamp to available space,
including narrow windows and fractional scaling. Show up to 14 ranked
suggestions with scrolling as needed. Use native theme, icons, fonts, spacing
and accent for matched characters; no hardcoded prototype palette.
Render above the file view and below modal dialogs. Keep keyboard focus in
the editor. Highlighted suggestions are previews, not committed selection.
Use localized labels and keyboard hints.

Ghost text is visual only: show an exact literal prefix suffix for the active
suggestion when the caret is at the end of the input, no selection exists,
and the suggestion is in the resolved directory. Append slash for folders.
Do not expose ghost text to clipboard, editor selection or submission until
accepted. Respect editor clipping and horizontal scroll.

## 3. Matching and path semantics

Rank exact name, prefix, boundary substring, substring and ordered fuzzy
subsequence in that order. Use deterministic within-class scoring and
existing filename collation for ties (with exact-byte tie-break if necessary).
Support Unicode-safe matching and highlight spans; never split UTF-8.
Case-insensitive matching is advisory only. Insert exact filesystem names;
do not case-fold path resolution or deduplication.
Respect existing hidden-file visibility and chooser filters; directories
remain navigable. Keep bounded top results; avoid sorting the entire
directory per keystroke. No recursive enumeration.

Single Open and Save treat the entire input as one literal path, including
spaces, commas, quotes and backslashes. Support current directory, ./, ../,
nested relative paths and absolute paths. Split at the final slash of the
active path. Resolve directory components with filesystem semantics, not
case-insensitive guesses or unsafe lexical normalization across symlinks.
Extend the chooser-specific path validation contract; do not weaken
validName globally. Preserve existing Recent behavior: names alone do not
identify entries across directories.

## 4. Asynchronous data

Reuse the current listing when it represents the requested directory and
visibility/filter policy. Otherwise use existing asynchronous I/O.
No filesystem access on UI or compositor loops. Bound outstanding work,
coalesce rapid edits and avoid starving normal Files requests.
Own all request and result data. Associate replies with the dialog lifetime,
query/caret generation, directory, filter and listing generation. Reject
stale replies after edits, navigation, filter changes, invalidation,
dismissal or closure. Free rejected replies. Do not reopen a dismissed popup.
A suggestion is advisory; final acceptance always uses chooser validation.

## 5. Interaction

- Typing a nonempty token or trailing slash refreshes suggestions.
- Up/Down opens the popup (including empty input) or moves highlight with wrap.
- Tab accepts the highlighted suggestion. A completed file closes the popup;
  a folder appends slash and continues completion. Without an applicable
  suggestion, use normal Tab traversal. Shift+Tab dismisses and moves backward.
- Right accepts visible ghost text only at the end with no selection or
  conflicting modifiers; otherwise preserve editor behavior.
- Enter on a file completes and invokes existing confirmation. Enter on a
  folder navigates, or continues the token when other files are queued.
  Enter without an active suggestion uses normal confirmation.
- Escape dismisses the popup without editing. Next Escape follows existing
  chooser cancellation/overwrite behavior, not prototype clear-input behavior.
- Click a suggestion to complete it. Outside click dismisses and routes the
  intended click once. Wheel over popup scrolls it, not the listing.
- Preserve selection, clipboard, paste, key repeat and ordinary focus traversal.
  Dismiss on focus loss, modal/menu opening, navigation and submission.
- No focus trap. No click-through from popup rows.

## 6. Multiple-file Open

Current collectChooser uses selected rows for multiple Open. Extend this
explicitly; do not introduce competing authoritative selections.
Maintain one committed selection of owned paths, with the filename text and
file-view selection as representations. Keep unfinished editing separate.
Use a reversible quoted-token grammar: whitespace separates unquoted tokens;
quoted tokens preserve spaces, commas and other literal characters; define
quote and backslash escapes and reject malformed input on submission.
Commas are not implicit separators. Replace only the active token at the
caret, preserving other tokens. Test round-trip formatting before UI work.
Do not silently reinterpret queued relative paths after navigation.
Ctrl+Click toggles selection; Shift+Click selects a range; token completion
adds a file; removing a completed token removes its selection. Highlight
alone does not commit. Show queued count/indicators if useful.
Deduplicate exact resolved paths, never case-insensitively.
Preserve all queued files while completing another token.
A folder completion can drill down without changing queued paths.
Validate the entire selection asynchronously; any invalid member fails
confirmation, not a silently reduced result. Preserve existing portal
filters, choices and result serialization.

## 7. Confirmation

Reuse collectChooser, asynchronous ChooserCheck and finishChooser.
Single Open of a directory navigates. Save of a new name follows existing
validation; existing target uses existing Replace confirmation.
Bind overwrite confirmation and pending validation to the submitted input
and destination; edits or navigation invalidate stale confirmation.
Never submit ghost text implicitly or bypass validation. Autocomplete does
not create files or authorize mutations.

## 8. Implementation stages

1. Pure completion engine: token grammar, round-trip formatting, ranking,
   highlight spans, active-token replacement and ghost suffix; unit tests.
2. Native single-file popup: current-directory listing, rendering, editor
   integration, keyboard/pointer ownership and lifecycle tests. Fence pending
   chooser validation and Replace confirmation before enabling popup Enter to submit.
   Suspend completion while a submission still has authority. Edits can
   invalidate that submission and start a fresh query.
3. Path completion: asynchronous enumeration, request coalescing, ownership,
   stale reply rejection and chooser-specific path validation. Handle terminal
   request failure before depending on a single in-flight completion request.
4. Multiple-file Open: authoritative selection, token synchronization,
   cross-directory paths and atomic, all-or-nothing validation, result construction
   and submission.
5. Qualification and hardening: portal integration, performance, rendering,
   lifecycle and manual interaction. Keep increments independently testable.

In Stage 2, Tab, Right and a click can complete a directory as `Nested/`.
Suggestions stop at the slash. To continue into the directory, use Enter on
its suggestion before accepting it with one of those keys. The worker takes
directory-only intent for that Enter action, including when the listing is
stale. Completion after a trailing slash belongs to Stage 3.

## 9. Qualification

- Parsing: spaces, commas, quotes, backslashes, Unicode, malformed tokens,
  caret inside tokens, empty input, literal single-file names.
- Matching: case collisions, Unicode spans, deterministic ranking, hidden
  entries, MIME/glob filters, bounded results.
- Editing: mid-string caret, selection, paste, deletion, clipboard, ghost text.
- Keyboard: Up/Down, Tab/Shift+Tab, Right, Enter, Escape, repeat, focus traversal.
- Pointer: selection, wheel, outside click, no click-through.
- Paths: relative/absolute, dot components, symlinks, missing/inaccessible
  entries, Recent and navigation with queued paths.
- Concurrency: delayed replies, rapid edits, filter/listing changes,
  dismissal, closure, pending validation and overwrite invalidation.
- Multiple selection: Ctrl/Shift, round-trip, duplicates, invalid member,
  cross-directory selection and all-or-nothing result.
- Save: new filename, existing target, Replace and cancellation.
- Rendering: light/dark, narrow window, fractional scale, clipping, overlay
  order, native focus and theme.
- Performance: large directories and slow mounts without UI stalls or
  unbounded request queues.
- Portal: existing options, filters, choices and result serialization;
  extend tests/file_chooser.py and relevant Files unit tests.

Use Debug for development qualification; optimized builds at PR preparation.
Use headless GLES2 integration where appropriate, plus human visual testing.
Investigate the [pre-existing Recent qualification failure](files-chooser-autocomplete-audit.md#baseline-validation)
separately from completion changes. Establish its root cause before final
chooser qualification.
No merge authorization implied.

### Stage 2 owner visual qualification

Run from the feature worktree. The headless test uses its fixed Documents
fixture and captures the Open popup for `al` with the Text files filter.
Each run keeps its screenshot and manual fixture in a new directory under
the XDG state path.

```sh
chooser_qa_root="${XDG_STATE_HOME:-$HOME/.local/state}/rediwm/chooser-stage2"
mkdir -p "$chooser_qa_root"
chooser_qa_run="$(mktemp -d "$chooser_qa_root/run.XXXXXX")"
mkdir -p "$chooser_qa_run/fixture/Nested"
touch -t 202601010000 "$chooser_qa_run/fixture/alpha.txt" \
  "$chooser_qa_run/fixture/alpine.txt" "$chooser_qa_run/fixture/Nested/leaf.txt"
REDIWM_CHOOSER_COMPLETION_PREVIEW="$chooser_qa_run/popup.png" \
  zig build test-file-chooser -Doptimize=Debug
printf '%s\n' "$chooser_qa_run/popup.png"
zig-out/bin/rediwm-files --save "$chooser_qa_run/fixture"
```

In the Save dialog, type `al` and use Up and Down to move the highlight.
Check that the caret stays in the filename field and that Escape leaves the
typed prefix intact. Replace the prefix with `Ne`, press Enter, then select
all and type `new.txt` in the still-focused field. Press Enter again and check
that the returned path ends in `fixture/Nested/new.txt`. Repeat the visual checks in
a narrow window, with light and dark themes, at fractional scale, and with
IME preedit active.

## 10. Design review and remaining risks

Multiple-file entry is the largest scope expansion; isolate it from the
initial popup. Input ownership must prevent focus traps and click-through.
Do not generalize the controller before a second consumer exists.
Async execution alone does not guarantee responsiveness; bound requests
and measure contention. Audit worker lifecycle and rendering order before
coding. Verify exact path/selection ownership and validation contracts
before enabling typed multiple paths. These are implementation gates,
not claims of completed verification.
