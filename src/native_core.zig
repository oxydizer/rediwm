// Scene state behind the protocol modules. The protocol fixtures stub it.
comptime {
    _ = @import("native_tree.zig");
    _ = @import("native_transaction.zig");
    _ = @import("native_subsurface.zig");
}
