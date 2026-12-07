//! Shared media subsystem. Importing this module does not connect to the
//! session bus; consumers explicitly create a Client on their event loop.
pub const selection = @import("selection.zig");
pub const registry = @import("registry.zig");
pub const protocol = @import("protocol.zig");
pub const Client = @import("client.zig").Client;

test {
    _ = selection;
    _ = registry;
    _ = protocol;
}
