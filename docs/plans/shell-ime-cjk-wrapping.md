# Input methods in shell fields, and wrapping without spaces

Drafted 2026-12-22 for the `feat/shell-ime-cjk-wrapping` branch, on v0.4.2
(`54cf71e`). First step toward making RediWM usable in languages it does not
serve yet. No translation is part of this work: both fixes matter to people
who run the English interface and write in Chinese, Japanese or Korean.

Status: built and qualified on the owner's machine, with real Fcitx5. See "As built" at the end.

## The two problems

1. **The shell's own fields cannot use an input method.** Fcitx5 works in
   apps, but the start menu's search, Settings, desktop rename, sticky notes
   and the "Open with" search take keys straight from `processKey`. Someone
   with an application or a file named 微信 cannot type its name there.
2. **Some shell text wraps only at spaces.** Chinese, Japanese and Thai do
   not put spaces between words. A notification body in those languages is
   one overlong line, cut off, however much room is left below it.

## What the code does today

### Input

* `text_input.zig` relays between client text inputs (v1, v3) and one
  input-method-v2. `Endpoint` has two cases, both backed by a `wl_surface`.
  Shell fields have no surface, so the relay cannot represent them.
* `keyboardGrab(.new_input)` returns null while a panel is open, so new keys
  skip the method. `updatePopups` hides the candidate window for the same
  panels. Both are right while there is nowhere to deliver the result.
* The start menu does not clear the seat's keyboard focus. The window behind
  it stays entered, and its endpoint stays active, while the menu has the keys.
  Control Center and the desktop do clear it, so there nothing is active.
* `currentShellTarget` already names which shell UI a press would reach, in
  `processKey`'s order.
* The method's own virtual keyboard bypasses its grab (`isMethodEcho`), so a
  key it does not want comes back through `processKey` and would reach the
  panel by the ordinary path.
* `syncFocus` derives the active endpoint from focused and enabled state when
  nothing is active (#339). That is what makes handing the method back to the
  window behind a panel safe.

### Wrapping

| Where | Without spaces |
|---|---|
| `notifications/toast.zig` `wrapTextLines` | **one line, never broken**; text past line 4 vanishes without an ellipsis |
| `desktop/app_draw.zig` `drawName` | **one line**; the second label line stays empty |
| `ui/measure.zig` `TextLines` (`.wrap` text) | breaks at any character, but `Firefox 下载完成…` breaks after `Firefox` and leaves the line short |
| `ui/text_area.zig` (notes, multi-line fields) | same as `TextLines` |
| `volume_popup.zig` media title | already prefers a space only past the middle; left alone |

None of them keeps `。` or `）` off the start of a line, and the character
fallbacks can separate a combining mark from its base.

## Design

### Wrapping: one rule, in `ui`

`src/ui/line_break.zig`, pure and allocation-free:

```zig
/// The best place to end a line that has room for `text[0..fit]`: at or
/// before `fit`, never 0 for non-empty text.
pub fn before(text: []const u8, fit: usize) usize
```

* A line may end after a space, or between two characters when either is Han,
  kana or full-width punctuation.
* It may not start with closing punctuation, a small kana or a prolonged
  sound mark, nor end with an opening bracket.
* Hangul breaks at spaces, as Korean readers expect. A run longer than the
  line, and Thai, fall back to a character boundary.
* The fallback never separates a mark, variation selector or joiner from its
  base.

This is a deliberate subset of UAX #14, not the full algorithm: no dictionary
for Thai, Lao or Khmer word breaks, and no language-specific tailoring.

`TextLines` and `text_area.wrapParagraph` keep their own measuring and ask
this function where to cut. The toast deletes `wrapTextLines` and uses
`TextLines`; `drawName` does the same for its first line. Text that does not
fit a toast's four lines ends in an ellipsis instead of disappearing.

### Input: a third endpoint, derived like the others

`Endpoint` gains `.shell`, naming a `ShellField`: a `ShellTarget` plus which
field in it has focus. It is a value for comparison only. Panels can be freed
and widget trees rebuilt, so nothing dereferences a stored one; delivery
derives the current field again and compares.

* **Ownership is derived, not signaled.** `syncShell` asks for the current
  shell field and activates, moves or drops the endpoint when the answer
  changed. It runs at the start of each key press and once per output frame
  (every panel change that moves focus repaints). No hooks in each panel, no
  timers, no idle wakeups. The per-frame run makes the method grab the
  keyboard before the first key.
* **The window behind keeps its state.** Taking over clears its composition
  and sends the method `deactivate`; the client gets no `leave`. While a shell
  field owns the method, a client's enable cannot take it. When the field goes
  away, `syncFocus` re-derives the client endpoint.
* **Keys.** At the point where a press would be typed into a shell field,
  after every binding check, it goes to the grab instead if the relay is
  active for that field. Release routing (`grab_pressed`) is unchanged. Super
  chords and a lone Super never go to the method, so Super still toggles Start.
* **Results.** `methodCommit` keeps its serial check. For a shell field,
  committed text goes through the panel's existing edit path (as typed text,
  so search, validation and length limits all run), and the preedit is kept
  in the relay for the painter.
* **Drawing.** `TextInputData` gains `preedit` and `preedit_cursor`; the
  painter shows the composition at the caret, underlined, in the field's own
  colors. It is never part of `value`, so nothing searches or saves it.
* **Candidate window.** `updatePopups` anchors to the shell field's caret,
  using the field position its painter recorded.

### What never reaches an input method

* The lock screen, the greeter and polkit, as now (`blocked()`).
* Every `secret_input` field, wherever it is: Wi-Fi, printer, key and PIN
  entry. A focused secret field yields no `ShellField`.
* The shortcut recorder, which has to see raw keys.
* The Wi-Fi popup's hidden network name. It is not a secret, but it shares the
  password's input type and uncached text path. Left out of this branch.

`GetTextInput` reports that a shell field is active and which panel it is in.
It still never returns text.

## Stages

Each is one commit that can be reverted alone.

1. **Line breaking.** `line_break.zig` with unit tests; `TextLines`,
   `text_area`, the toast and desktop labels use it.
2. **Relay and start menu.** The `.shell` endpoint, key routing, preedit
   painting and candidate placement, for Start search and clipboard search.
3. **Control Center.** Search and every plain text field.
4. **Desktop.** Rename, notes and the "Open with" search.
5. **Notes and docs.** `src/input/AGENTS.md`, `src/ui/AGENTS.md`,
   `TESTING.md` and the wiki's input method section.

## Tests

* Unit: line breaking (mixed scripts, punctuation at both ends, marks, Hangul,
  a word wider than the line, invalid UTF-8); a toast body in Chinese fills
  several lines; preedit never enters `value`.
* `tests/shell_ime.py`, with the existing fake method in
  `input_protocol_client.c`. For each panel:
  * opening it activates the method, and committed text lands in the field;
  * a key the method passes back still edits the field once, not twice;
  * a stale serial is dropped;
  * closing it returns the method to the window behind, with no `leave`;
  * a password field, the lock screen and polkit get no activation.
* Regression: `ime_refocus.py`, `terminal_ime.py`, `text_input_v1.py`,
  `switcher_ime.py`, `input_sources.py`, `dead_keys.py`, `start_menu.py`,
  `notifications.py`.

The compositor suites need a render node, so they run on the owner's machine.

## To check by hand with real Fcitx5

* Holding Backspace or an arrow in a shell field: Fcitx repeats keys itself,
  and the shell repeats the returned press. One of them has to yield.
* The Shift and Ctrl+Space triggers inside each panel.
* The candidate window at the bottom of the screen, at a fractional scale and
  over a zoomed Control Center.
* Pinyin with a candidate chosen by number, Mozc with a multi-segment
  conversion, and Hangul.

## Out of scope

Translations, pinyin matching in app search, the one-form plural rule, picking
Han glyph variants from RediWM's language setting, and mixed-direction text.

## As built

Stages 1 to 5, 2026-12-22. `zig build` and `zig build test` pass in the cloud
sandbox, except `dirsize: an unreadable folder`, which always fails there
because it runs as root. The ReleaseSafe build passes there too.

Owner's machine, 2026-12-22, scale 1, at `f3eebf1`: `zig build test` has no
failures. `shell_ime.py`, `ime_refocus.py`, `text_input_v1.py`,
`switcher_ime.py`, `input_sources.py` and `dead_keys.py` pass. Two suites fail
the same way on master (`54cf71e`), 3 runs out of 3 in each checkout, so this
branch is not the cause. Each stops there, so what follows has not run: the
rest of `start_menu.py`, and step 13 of `notifications.py`, which clicks and
expires a toast.

* `start_menu.py`: the menu painted twice, not once, on a warm reopen at 1.5x
  with two outputs. No input method is connected there, so the new code
  returns at its first check.
* `notifications.py`: step 12b, a toast shown over a fullscreen window. The
  branch changes how a toast's body wraps, not when toasts are held.

Every later part of `start_menu.py` passes on both checkouts when run on its
own. `notifications.py` step 13 fails on both at its fixed-position click on
the toast's close button.

Real Fcitx5 with Pinyin, in a nested session, 2026-12-22: typing `weixin` in
Start search shows the composition underlined at the caret with the candidate
window beside it, and leaves the results alone until something is committed.
The owner also confirmed: committing 微信 and
finding an app of that name, holding Backspace at normal speed, composing in
Settings search, renaming a desktop file, a sticky note's title and body, and
a Chinese notification wrapping over several lines and closing from its X.

Not checked: "Open with", candidate placement at a fractional scale, near a
screen edge or over a zoomed window, and methods other than Pinyin.

Differences from the design:

* The composition lives on `ui.input.Dispatcher`, beside the caret, rather
  than in `TextInputData`: like the caret it has to outlive the tree a
  keystroke rebuilds. The desktop keeps its own on `App`.
* `line_break.zig` also has `opportunity`, which is null for one unbreakable
  word. Desktop labels use it, so a long Latin name keeps its single line and
  ellipsis.
* Number editors in Control Center take raw keys, like secrets.
* Clipboard search takes the method only once a search has begun; before that
  its letters are commands (P pins).
* Key repeat was settled in the code: a method's own keyboard never arms the
  shell's repeat, because the method repeats what it holds. Confirmed with
  real Fcitx5.
* The candidate window for "Open with" sits at the start of its field, not at
  the caret: that field measures its text only while painting.
* A click on a candidate no longer counts as a click outside the start menu.
* A composition is shown in place of the selection, and the selection is
  deleted only by the commit, in one edit. Canceling or losing focus leaves the
  text, the selection and a note's save state untouched (review of #500). The
  first version deleted it when composing began.
* A press in the field ends the composition: it is discarded, the caret goes to
  the character that was clicked in the text as shown, and the method is reset.
  That press starts no drag, because the text moves under the pointer when the
  composition goes. Composing while dragging ends the drag.
* A note wraps the composition with its text instead of running off the line,
  and its composition is drawn in the text color with an accent underline, like
  every other shell field.
* `shell_ime.py` covers the start menu and Settings search. Rename and
  notes were checked by hand; "Open with", secrets and the lock screen are
  covered by the code only.
