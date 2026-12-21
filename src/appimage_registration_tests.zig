//! Small headless registration checks; no GUI or AppImage execution.
test {
    _ = @import("mime_handlers.zig");
    _ = @import("files/appimage.zig");
}
