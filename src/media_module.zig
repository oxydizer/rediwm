//! Root for the shared media module and its sibling D-Bus wire imports.
pub const Client = @import("media/mod.zig").Client;
pub const Registry = @import("media/registry.zig").Registry;
pub const presentation = @import("media/presentation.zig");

pub const Lifecycle = @import("media/lifecycle.zig").Lifecycle;

pub const Action = @import("media/selection.zig").Action;
pub const keyAction = @import("media/selection.zig").hardwareAction;

pub const nowMs = @import("dbus").connection.nowMs;
