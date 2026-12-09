//! Persist one display's split, retaining unrelated settings and comments.
const std = @import("std");
const theme = @import("ui").theme;
const output_save = @import("output_save.zig");
const split = @import("output_split.zig");
const loader = @import("loader.zig");

pub fn prepare(a: std.mem.Allocator, io: std.Io, path: []const u8, name: []const u8, value: *const split.Split, environ: std.process.Environ) !output_save.Prepared {
    if (path.len == 0) return error.NoConfigPath;
    if (std.mem.indexOfAny(u8, name, "\"\\\r\n") != null) return error.InvalidOutputName;
    const original = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => try a.dupe(u8, ""),
        else => return err,
    };
    defer a.free(original);
    var checked = try loader.parse(a, original, path);
    defer checked.deinit();
    const bytes = try rewrite(a, original, name, value);
    defer a.free(bytes);
    return output_save.stage(a, io, path, bytes, environ);
}

fn rewrite(a: std.mem.Allocator, original: []const u8, name: []const u8, value: *const split.Split) ![]u8 {
    var result: std.Io.Writer.Allocating = .init(a);
    defer result.deinit();
    const w = &result.writer;
    var wrote_output = false;
    var wrote_screen: [split.max_monitors]bool = @splat(false);
    var start: usize = 0;
    var offset: usize = 0;
    var lines = std.mem.splitScalar(u8, original, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "[")) {
            try writeBlock(w, original[start..offset], name, value, &wrote_output, &wrote_screen);
            start = offset;
        }
        offset = @min(original.len, offset + line.len + 1);
    }
    try writeBlock(w, original[start..], name, value, &wrote_output, &wrote_screen);
    if (!value.custom and !wrote_output) {
        try w.print("\n[[outputs]]\nname = \"{s}\"\n", .{name});
        try writePattern(w, value);
    }
    for (0..value.count) |index| {
        if (!wrote_screen[index]) try writeScreen(w, name, value, index);
    }
    return result.toOwnedSlice();
}

fn clean(text: []const u8) []const u8 {
    return std.mem.trim(u8, theme.stripComment(text), " \t\r");
}

fn field(text: []const u8, wanted: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = clean(raw);
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t\""), wanted)) result = std.mem.trim(u8, line[eq + 1 ..], " \t");
    }
    return result;
}

fn matches(text: []const u8, key: []const u8, name: []const u8) bool {
    const raw = field(text, key) orelse return false;
    return std.mem.eql(u8, theme.unquote(raw) catch return false, name);
}

fn writeComment(w: *std.Io.Writer, line: []const u8) !void {
    const pos = std.mem.indexOfScalar(u8, line, '#') orelse return;
    try w.print("{s}\n", .{line[pos..]});
}

fn writeBlock(w: *std.Io.Writer, block: []const u8, name: []const u8, value: *const split.Split, wrote_output: *bool, wrote_screen: *[split.max_monitors]bool) !void {
    var lines = std.mem.splitScalar(u8, block, '\n');
    const header = clean(lines.next() orelse return);
    if (std.mem.eql(u8, header, "[[screens]]") and matches(block, "output", name)) {
        const index = try std.fmt.parseInt(usize, field(block, "index").?, 10) - 1;
        if (index < value.count) {
            try writeScreen(w, name, value, index);
            wrote_screen[index] = true;
        }
        lines.reset();
        while (lines.next()) |line| try writeComment(w, line);
    } else if (!value.custom and !wrote_output.* and std.mem.eql(u8, header, "[[outputs]]") and matches(block, "name", name)) {
        wrote_output.* = true;
        lines.reset();
        while (lines.next()) |line| {
            if (line.len == 0 and lines.peek() == null) break;
            if (field(line, "split") != null) {
                try writeComment(w, line);
            } else try w.print("{s}\n", .{line});
        }
        try writePattern(w, value);
        try w.writeByte('\n');
    } else try w.writeAll(block);
}

fn writePattern(w: *std.Io.Writer, value: *const split.Split) !void {
    try w.writeAll("split = \"");
    try split.writePercentages(value, w);
    try w.writeAll("\"\n");
}

fn writeScreen(w: *std.Io.Writer, name: []const u8, value: *const split.Split, index: usize) !void {
    if (value.count < 2) return;
    const options = value.options[index];
    if (!value.custom and value.scales[index] == null and std.meta.eql(options, split.ScreenOptions{})) return;
    try w.print("\n[[screens]]\noutput = \"{s}\"\nindex = {d}\n", .{ name, index + 1 });
    if (value.custom) {
        const rect = value.rects[index];
        try w.print("rect = \"{d}% {d}% {d}% {d}%\"\n", .{
            split.asPercent(rect.x), split.asPercent(rect.y), split.asPercent(rect.width), split.asPercent(rect.height),
        });
    }
    if (value.scales[index]) |scale| try w.print("scale = {d}\n", .{scale});
    if (options.layout) |layout| try w.print("layout = \"{s}\"\n", .{@tagName(layout)});
    if (options.taskbar) |enabled| try w.print("taskbar = {s}\n", .{if (enabled) "true" else "false"});
    if (options.dock) |enabled| try w.print("dock = {s}\n", .{if (enabled) "true" else "false"});
}
