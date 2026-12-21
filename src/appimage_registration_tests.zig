//! Small headless registration checks; no GUI or AppImage execution.
test {
    _ = @import("mime_handlers.zig");
    _ = @import("files/appimage.zig");
    _ = @import("files/associations.zig");
    _ = @import("start_menu/open_files.zig");
}
