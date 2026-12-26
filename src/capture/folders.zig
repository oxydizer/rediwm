//! Completion controls represent one actual, successfully published capture.
const i18n = @import("i18n");
const Server = @import("../Server.zig");
const history = @import("folder_history.zig");
pub const Kind = history.Kind;

pub fn remember(server: *Server, kind: Kind, published_path: []const u8) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null or server.shutting_down) return;
    if (server.capture_folders.remember(kind, published_path)) changed(server);
}

pub fn dismiss(server: *Server) void {
    if (server.capture_folders.dismiss()) changed(server);
}

fn changed(server: *Server) void {
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (output.taskbar) |bar| bar.applyCaptureFolders();
    }
}

pub fn open(server: *Server) void {
    const path = server.capture_folders.path() orelse return;
    @import("../session/file_manager_service.zig").revealItem(server, path);
}

pub fn openLabel(server: *const Server) []const u8 {
    return switch (server.capture_folders.kind) {
        .screenshots => i18n.tr("Open screenshots folder"),
        .recordings => i18n.tr("Open recordings folder"),
    };
}
