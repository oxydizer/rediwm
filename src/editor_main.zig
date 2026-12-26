const std = @import("std");
pub fn main(init: std.process.Init) void {
    @import("i18n").init(init.minimal.environ, &@import("ui").text.canDraw);
    run(init) catch |err| {
        std.log.err("rediwm-editor: {}", .{err});
        std.process.exit(1);
    };
}
fn run(init: std.process.Init) !void {
    var paths: std.ArrayList([:0]const u8) = .empty;
    defer paths.deinit(init.gpa);
    var activation: []const u8 = init.minimal.environ.getPosix("XDG_ACTIVATION_TOKEN") orelse "";
    var args = init.minimal.args.vector[1..];
    if (args.len >= 2 and std.mem.eql(u8, std.mem.span(args[0]), "--activation-token")) {
        activation = std.mem.span(args[1]);
        args = args[2..];
    }
    // `--compare FILE [--compare-label LABEL]`: open the file given after it
    // side by side with FILE (Files' "View changes").
    var compare: []const u8 = "";
    var compare_label: []const u8 = "";
    var literal = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const value = std.mem.span(args[i]);
        if (!literal and i + 1 < args.len and (std.mem.eql(u8, value, "--compare") or std.mem.eql(u8, value, "--compare-label"))) {
            if (std.mem.eql(u8, value, "--compare")) compare = std.mem.span(args[i + 1]) else compare_label = std.mem.span(args[i + 1]);
            i += 1;
            continue;
        }
        if (!literal and std.mem.eql(u8, value, "--help")) {
            std.debug.print("Usage: rediwm-editor [FILE ...]\nCtrl+N: new tab  Ctrl+O: open  Ctrl+S: save  Ctrl+Shift+S: Save As\nCtrl+W: close tab  Ctrl+Page Up/Down: switch tabs  Ctrl+F: find\n", .{});
            return;
        }
        if (!literal and std.mem.eql(u8, value, "--")) {
            literal = true;
            continue;
        }
        try paths.append(init.gpa, value);
    }
    if (compare.len > 0 and paths.items.len != 1) {
        std.debug.print("rediwm-editor: --compare takes exactly one file to open\n", .{});
        return error.InvalidArguments;
    }
    var instance = try @import("editor/instance.zig").Instance.init(init.minimal.environ);
    defer instance.deinit();
    if (!instance.primary) {
        if (paths.items.len == 0) try instance.send(.{ .token = activation });
        for (paths.items) |path| {
            const absolute = try std.Io.Dir.cwd().realPathFileAlloc(init.io, path, init.gpa);
            defer init.gpa.free(absolute);
            const other = if (compare.len > 0) try std.Io.Dir.cwd().realPathFileAlloc(init.io, compare, init.gpa) else try init.gpa.dupe(u8, "");
            defer init.gpa.free(other);
            try instance.send(.{ .path = absolute, .token = activation, .compare = other, .compare_label = compare_label });
            activation = "";
        }
        return;
    }
    const first_compare: ?@import("editor/main.zig").Comparing = if (compare.len > 0) .{ .other = compare, .label = compare_label } else null;
    try @import("editor/main.zig").run(init, paths.items, &instance, activation, first_compare);
}
