//! Client-side key repeat for the shell's own Wayland clients (Files,
//! Images). Wayland leaves repeat to clients: the compositor sends only
//! `wl_keyboard.repeat_info`, the user's `[input] key_repeat_delay`/`_rate`,
//! and each client times its own repeats. This is that timer as plain state;
//! the client folds `timeoutMs` into its poll and delivers each `due` key as
//! a fresh press. Which keys may repeat is the app's call, from the keymap's
//! `xkb_keymap_key_repeats` and its own focus (a held Delete must not trash
//! file after file).

/// The monotonic clock the repeat deadlines are on.
pub const nowMs = @import("platform").clock.monotonicMs;

/// Text and caret keys in a field: printable characters, Backspace, Delete,
/// Left and Right. Return, Tab and Escape are control characters.
pub fn editingKey(backspace_delete_left_right: bool, utf8: []const u8) bool {
    return backspace_delete_left_right or (utf8.len > 0 and utf8[0] >= 32 and utf8[0] != 127);
}

pub const KeyRepeat = @import("widget_toolkit").KeyRepeat;
