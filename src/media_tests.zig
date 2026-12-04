//! Test root for media modules. Keeping the root under src/ allows
//! sibling modules (media and dbus) to be imported within one Zig module.
test {
    _ = @import("media/selection.zig");
    _ = @import("media/registry.zig");
    _ = @import("media/protocol.zig");
    _ = @import("media/client.zig");
}
