//! Root for the shared media module and its sibling D-Bus wire imports.
pub const Client = @import("media/mod.zig").Client;

pub const Lifecycle = @import("media/lifecycle.zig").Lifecycle;

pub const Action = @import("media/selection.zig").Action;
