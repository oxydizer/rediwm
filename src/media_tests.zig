//! Standalone media tests use the D-Bus wire codec without importing the
//! compositor D-Bus connection module or its Wayland dependencies.
test {
    _ = @import("media/selection.zig");
    _ = @import("media/registry.zig");
    _ = @import("media/protocol.zig");
}
