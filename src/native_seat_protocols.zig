// The desktop and nested server share the headless protocols and a seat.
comptime {
    _ = @import("native_touch.zig");
    _ = @import("native_text.zig");
    _ = @import("native_clipboard.zig");
    _ = @import("native_drag.zig");
    _ = @import("native_cursor.zig");
    _ = @import("native_idle.zig");
    _ = @import("native_gestures.zig");
    _ = @import("native_shortcuts_inhibit.zig");
    _ = @import("native_virtual_pointer.zig");
    _ = @import("native_protocols.zig");
    _ = @import("native_serial.zig");
    _ = @import("native_activation.zig");
}

comptime {
    _ = @import("native_auto_layout.zig");
}
