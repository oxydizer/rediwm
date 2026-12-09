# App-kit IME ownership — independent qualification and protocol audit

Branch: `fix/app-kit-ime-ownership`, starting from master `887a4c64`. Source commit: `2a2df4a6`.

## Scope

The independent branch carries only the IME adapter, RediTerm composition-generation lifecycle hooks, and the dedicated build test target. No filename-selection modifications or audit documents were transferred. Seven source files were unchanged at their corresponding master baseline; `build/tests.zig` was selectively reconciled with master.

## Qualification (owner's run)

At `2a2df4a6`: `git diff --check origin/master...HEAD`, `zig build test --summary all`, `zig build`, and headless `REDIWM_TEST_RENDERER=gles2 REDIWM_TEST_BIN="$PWD/zig-out/bin" python3 tests/terminal.py` exited zero. Full test build 107/107 steps; Files 1009/6 skipped; compositor 752/2 skipped; UI 321; config 159. Live terminal IME preedit, commits, focus reactivation and per-tab reactivation passed. Zsh integration was skipped because zsh was absent. D-Bus timeout and wake warnings were non-fatal in this run.

## Protocol semantics

Reference: https://cgit.freedesktop.org/wayland/wayland-protocols/tree/unstable/text-input/text-input-unstable-v3.xml

The v3 `done(serial)` contract says that edits received with an old serial must still be evaluated and applied; the client must not advance the current text-input protocol state on a mismatch. Therefore an exact-latest-serial test would be incorrect. This branch accepts prior serials within the currently enabled epoch and checks the application's composition target and generation. Rejecting older enable-epoch responses is an application ownership safeguard, not a literal blanket serial-mismatch rule of the v3 protocol.

## Outstanding verification

- A serial carries the text-input object's cumulative commit count, not a field identity. Re-enable epoch interpretation assumes compositor-generated replies respect enable/disable ordering. Test a delayed reply straddling disable/enable with a real Wayland peer and verify no valid text is silently lost.
- The adapter-level A→B→A test models ownership changes and positive in-epoch delayed replies; it does not inject those replies into the live connection.
- The adapter calls `app.composition()` again before delivery; input focus-loss and tab/modal invalidation hooks are present. Confirm that all modal lifecycle and close/termination paths invalidate or disable composition in production.
- The current implementation does not advertise surrounding text; delete-surrounding events remain ignored by design. Preserve this invariant.
- Ensure wrapping serial arithmetic remains valid across a full u32 wrap and malformed/future serial values. Existing unit tests cover a boundary but not actual wrapped live dispatch.
- Verify against the exact protocol XML shipped in this repository and Zig-generated bindings before PR; do not infer v2 semantics from the newer `xx_text_input_v3` protocol.

## Gate

No release build or merge has been requested. Debug and existing live integration are qualified. A PR can be prepared after ownership/epoch interleaving is either directly exercised or documented as a specific residual risk for review.

## Live stale-reply regression

Owner qualified `fd087cc4`: diff check and headless terminal integration exited zero. The new-tab test submits a stale input-method reply followed by a valid commit and verifies exact destination bytes. This exercises compositor rejection, not direct injection of delayed text-input-v3 events into the client. Adapter-level ownership tests remain the evidence for client-side rejection. Direct live client-event injection remains a residual verification limitation. ReleaseSafe qualification pending.
