const std = @import("std");
const c = @import("c_gfx");
const formats = @import("images/formats.zig");
const App = @import("images/app.zig").App;
const a = std.heap.c_allocator;

pub fn main(init: std.process.Init) void {
    @import("i18n").init(init.minimal.environ, &@import("ui").text.canDraw);
    run(init) catch |err| {
        std.log.err("rediwm-images: {}", .{err});
        std.process.exit(1);
    };
}
fn less(_: void, lhs: [:0]const u8, rhs: [:0]const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}
fn run(init: std.process.Init) !void {
    const args = init.minimal.args.vector;
    if (args.len < 2 or std.mem.eql(u8, std.mem.span(args[1]), "--help") or std.mem.eql(u8, std.mem.span(args[1]), "-h")) {
        std.debug.print("Usage: rediwm-images IMAGE [IMAGE ...]\n\nSpace/Esc: close   Left/Right: browse   R: rotate   C: crop\nEnter: apply crop   Ctrl+S: save PNG copy   Ctrl+Z: undo edits\nDelete: move to Trash   Mouse wheel over thumbnails: scroll\n+/-: zoom   F/0: fit   1: actual pixels   Drag: pan\n\nOne image opens with neighboring images from its folder.\nGIF and other animated formats show a still frame.\n", .{});
        return;
    }
    var paths: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (paths.items) |path| a.free(path);
        paths.deinit(a);
    }
    var selected: usize = 0;
    if (std.mem.eql(u8, std.mem.span(args[1]), "--list-stdin")) {
        if (args.len != 3) return error.InvalidArguments;
        selected = try std.fmt.parseInt(usize, std.mem.span(args[2]), 10);
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(a);
        var buf: [8192]u8 = undefined;
        while (true) {
            const got = c.read(0, &buf, buf.len);
            if (got == 0) break;
            if (got < 0) {
                if (std.posix.errno(got) == .INTR) continue;
                return error.ReadFailed;
            }
            if (bytes.items.len + @as(usize, @intCast(got)) > 16 * 1024 * 1024) return error.ListTooLarge;
            try bytes.appendSlice(a, buf[0..@intCast(got)]);
        }
        if (bytes.items.len == 0 or bytes.items[bytes.items.len - 1] != 0) return error.InvalidList;
        var parts = std.mem.splitScalar(u8, bytes.items[0 .. bytes.items.len - 1], 0);
        while (parts.next()) |path| {
            if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.InvalidList;
            try paths.append(a, try a.dupeSentinel(u8, path, 0));
        }
    } else {
        var first: usize = 1;
        if (std.mem.eql(u8, std.mem.span(args[1]), "--")) first = 2;
        for (args[first..]) |arg| {
            const real = c.realpath(arg, null) orelse return error.FileNotFound;
            defer c.free(real);
            try paths.append(a, try a.dupeSentinel(u8, std.mem.span(real), 0));
        }
        if (paths.items.len == 1) {
            const target = try a.dupeSentinel(u8, paths.items[0], 0);
            defer a.free(target);
            const dir = try a.dupeSentinel(u8, std.fs.path.dirname(target).?, 0);
            defer a.free(dir);
            if (c.opendir(dir)) |directory| {
                defer _ = c.closedir(directory);
                while (c.readdir(directory)) |entry| {
                    const name = std.mem.sliceTo(entry.*.d_name[0..], 0);
                    if (name.len == 0 or name[0] == '.' or !formats.candidate(name)) continue;
                    const path_z = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
                    if (std.mem.eql(u8, path_z, target)) {
                        a.free(path_z);
                        continue;
                    }
                    if (entry.*.d_type != c.DT_REG) {
                        var stat: c.struct_stat = undefined;
                        if (c.stat(path_z, &stat) != 0 or (stat.st_mode & c.S_IFMT) != c.S_IFREG) {
                            a.free(path_z);
                            continue;
                        }
                    }
                    try paths.append(a, path_z);
                }
                std.mem.sort([:0]const u8, paths.items, {}, less);
                for (paths.items, 0..) |path, i| if (std.mem.eql(u8, path, target)) {
                    selected = i;
                    break;
                };
            }
        }
    }
    if (paths.items.len == 0 or selected >= paths.items.len) return error.InvalidSelection;
    var app = try App.init(init.io, paths.items, selected);
    defer app.deinit();
    // Files passes its list on stdin when it opens a preview.
    app.return_focus = std.mem.eql(u8, std.mem.span(args[1]), "--list-stdin");
    try @import("app_kit").window.run(App, &app, init, .{
        .app_id = "rediwm-images",
        .default_width = 1080,
        .default_height = 640,
        .min_width = 360,
        .min_height = 240,
        .server_decorations = init.minimal.environ.getPosix("REDIWM_IMAGES_FORCE_CSD") == null,
    });
}
