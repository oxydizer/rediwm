//! Per-request storage. Optional sources return no data on missing tools,
//! permissions or hardware. Only structured rows cross the helper boundary.
const std = @import("std");
const platform = @import("platform");
const protocol = @import("protocol.zig");
const Context = @This();
pub const Text = []const u8;
pub const Rows = std.ArrayList(protocol.Row);
pub const unknown = "Unavailable";

a: std.mem.Allocator,
io: std.Io,
env: std.process.Environ,
tools: *const std.process.Environ.Map,
request: protocol.Request,

pub fn fmt(ctx: Context, comptime pattern: Text, args: anytype) !Text {
    return std.fmt.allocPrint(ctx.a, pattern, args);
}

pub fn row(label: Text, value: Text) protocol.Row {
    return .{ .label = clean(label), .value = clean(value) };
}

fn clean(raw: Text) Text {
    const value = trim(raw);
    if (value.len == 0 or value.len > 2048 or !std.unicode.utf8ValidateSlice(value)) return unknown;
    for (value) |char| if (std.ascii.isControl(char)) return unknown;
    return value;
}

pub fn group(ctx: Context, title: Text, rows: []const protocol.Row) !protocol.Group {
    return .{ .title = title, .rows = try ctx.a.dupe(protocol.Row, rows) };
}

pub fn trim(bytes: Text) Text {
    return std.mem.trim(u8, bytes, " \t\r\n");
}

pub fn number(raw: Text) u64 {
    return std.fmt.parseInt(u64, trim(raw), 10) catch 0;
}

pub fn read(ctx: Context, path: Text) !Text {
    var scratch: [1024]u8 = undefined;
    const bytes = trim(std.Io.Dir.cwd().readFile(ctx.io, path, &scratch) catch return "");
    if (!std.unicode.utf8ValidateSlice(bytes)) return "";
    return ctx.a.dupe(u8, bytes);
}

pub fn entries(ctx: Context, root: Text) ![]const Text {
    var dir = std.Io.Dir.cwd().openDir(ctx.io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(ctx.io);
    var names: std.ArrayList(Text) = .empty;
    var iterator = dir.iterate();
    while (iterator.next(ctx.io) catch null) |entry| {
        if (names.items.len == 4096) break;
        if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
        try names.append(ctx.a, try ctx.a.dupe(u8, entry.name));
    }
    std.mem.sort(Text, names.items, {}, struct {
        fn less(_: void, left: Text, right: Text) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    return names.items;
}

pub fn tool(ctx: Context, comptime name: Text) ?Text {
    return platform.tool.system(ctx.io, name);
}

pub fn run(ctx: Context, comptime name: Text, args: []const Text) !Text {
    const executable = ctx.tool(name) orelse return "";
    const argv = try ctx.a.alloc(Text, args.len + 1);
    argv[0] = executable;
    @memcpy(argv[1..], args);
    const result = std.process.run(ctx.a, ctx.io, .{
        .argv = argv,
        .environ_map = ctx.tools,
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } },
        .stdout_limit = .limited(2 << 20),
        .stderr_limit = .limited(128 << 10),
    }) catch return "";
    if (result.term != .exited) return "";
    if (result.term.exited != 0 and !std.mem.eql(u8, name, "eglinfo") and !std.mem.eql(u8, name, "vulkaninfo")) return "";
    // Xwayland writes its version to stderr. Never forward arbitrary stderr.
    return trim(if (comptime std.mem.eql(u8, name, "Xwayland")) result.stderr else result.stdout);
}

/// Extract only the requested field from tool output or os-release.
pub fn field(bytes: Text, key: Text, separator: u8) Text {
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        const split = std.mem.indexOfScalar(u8, line, separator) orelse continue;
        if (std.ascii.eqlIgnoreCase(trim(line[0..split]), key)) return std.mem.trim(u8, line[split + 1 ..], " \t\"'");
    }
    return "";
}
