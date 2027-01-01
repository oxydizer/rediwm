//! What a standalone RediWM app is built from, inside this repository or in
//! another one that depends on it as a Zig package (docs/app-kit.md): the
//! shared widgets, the user's theme and settings with live reloads, and a
//! window host that runs an App. No compositor imports.
pub const window_buffer = ui.window_buffer;
pub const window = @import("window.zig");
pub const Keyboard = @import("window_keyboard.zig").Keyboard;
pub const PrimarySelection = @import("window_clipboard.zig").PrimarySelection;
pub const primary_selection_slots = @import("window_clipboard.zig").slots;
pub const state = @import("state.zig");
pub const settings = @import("settings.zig");
/// For an app with its own window code: the outputs the window is on, and the
/// scale and density to draw at.
pub const Outputs = @import("window_outputs.zig").Outputs;
pub const settings_watch = @import("settings_watch.zig");
/// Explicit first-party viewport opt-in; not used by generic window dispatch.
pub const touchpad_momentum = @import("touchpad_momentum");

/// The modules an app needs beside the kit, so a dependent package imports one.
pub const ui = @import("ui");
pub const i18n = @import("i18n");
pub const c = @import("c_gfx");
pub const wayland = @import("wayland");
pub const memory = @import("memory");
