//! Access capture folders only after verified publication.
const Server = @import("../Server.zig");
const history = @import("folder_history.zig");
pub const Kind = history.Kind;

pub fn remember(server: *Server, kind: Kind, published_path: []const u8) void {
    if (server.greeter_mode or server.locker != null or server.polkit_dialog != null or server.shutting_down) return;
    if (!server.capture_folders.remember(kind, published_path)) return;
    var iterator = server.outputs.iterator(.forward);
    while (iterator.next()) |output| {
        if (output.taskbar) |bar| bar.applyCaptureFolders();
    }
    server.input.window_menu.captureFoldersChanged();
}

pub fn open(server: *Server, kind: Kind) void {
    const folder = server.capture_folders.folder(kind) orelse return;
    @import("../session/file_manager_service.zig").openFolder(server, folder);
}
