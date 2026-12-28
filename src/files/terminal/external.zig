//! Run external applications with a separate scope in a native desktop session.
const std = @import("std");
const platform = @import("platform");
const App = @import("../app.zig").App;
const defaults = @import("../../config_runtime/default_apps.zig");
const apps = @import("../../start_menu/applications.zig");

pub fn launch(self: *App) !void {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefs = defaults.load(a, self.io, self.environ);
    const entry = if (prefs.terminal.len > 0) blk: {
        const catalog = try apps.scanAll(a, self.io, self.environ);
        break :blk defaults.find(catalog.entries, prefs.terminal);
    } else null;
    const args = try defaults.terminalArgv(a, entry, self.environ);
    if (args.len == 0) return error.EmptyCommand;
    // Theme flags use the same helper as compositor terminal launches.
    const wrapped = try @import("config").terminal_theme.wrap(a, self.io, args, @import("ui").theme.global, @import("app_kit").settings.terminalOpacity());
    try spawn(self.allocator, self.io, &self.children, self.terminalScopes(), self.terminal.directory orelse self.home_dir, wrapped);
}

/// The helper enters the scope before exec. The application stays
/// independent of the launching window and is reaped on the poll loop.
pub fn spawn(a: std.mem.Allocator, io: std.Io, children: *platform.child.Set, scope: bool, directory: []const u8, args: []const []const u8) !void {
    var helper_buf: [platform.exe.max_path]u8 = undefined;
    const helper = platform.exe.sibling(&helper_buf, "rediwm-files-terminal") orelse return error.NoExecutable;
    const argv = try a.alloc([]const u8, args.len + 4);
    defer a.free(argv);
    argv[0] = helper;
    argv[1] = if (scope) "1" else "0";
    argv[2] = directory;
    argv[3] = "--external";
    @memcpy(argv[4..], args);
    var child = try std.process.spawn(io, .{ .argv = argv });
    errdefer child.kill(io);
    try children.add(a, child.id.?);
}
