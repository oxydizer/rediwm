//! Per-request storage. Optional sources return no data on missing tools,
//! permissions or hardware. Only structured rows cross the helper boundary.
const std = @import("std");
const c = @import("c");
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
deadline_ms: i64,
command_limit_ms: i64 = 3000,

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
    const now = platform.clock.monotonicMs();
    if (now >= ctx.deadline_ms) return "";
    const deadline = @min(ctx.deadline_ms, now + ctx.command_limit_ms);
    const executable = ctx.tool(name) orelse return "";
    const argv = try ctx.a.alloc(Text, args.len + 1);
    argv[0] = executable;
    @memcpy(argv[1..], args);
    // Xwayland writes its version to stderr. Discard the unused stream.
    const version = comptime std.mem.eql(u8, name, "Xwayland");
    const limit = if (version) 128 << 10 else 2 << 20;
    var child = std.process.spawn(ctx.io, .{
        .argv = argv,
        .environ_map = ctx.tools,
        .stdin = .ignore,
        .stdout = if (version) .ignore else .pipe,
        .stderr = if (version) .pipe else .ignore,
    }) catch return "";
    const pipe = if (version) child.stderr.? else child.stdout.?;
    // Child.kill sends SIGTERM and waits. A stuck probe may ignore SIGTERM.
    defer if (child.id) |pid| {
        pipe.close(ctx.io);
        platform.child.killAndReap(pid);
    };
    const handle = platform.child.Handle.open(child.id.?) catch return "";
    defer handle.close();

    const fd = pipe.handle;
    var output: std.ArrayList(u8) = .empty;
    var buffer: [16384]u8 = undefined;
    while (waitReadable(fd, deadline)) {
        const got = c.read(fd, &buffer, buffer.len);
        if (got < 0 and std.posix.errno(got) == .INTR) continue;
        if (got < 0) return "";
        if (got == 0) break;
        const count: usize = @intCast(got);
        if (output.items.len + count > limit) return "";
        try output.appendSlice(ctx.a, buffer[0..count]);
    } else return "";
    // EOF alone does not mean the tool exited. Keep the same absolute
    // deadline even if it closes its pipes early or writes continuously.
    if (!waitReadable(handle.fd, deadline)) return "";
    const term = child.wait(ctx.io) catch return "";
    if (term != .exited) return "";
    if (term.exited != 0 and !std.mem.eql(u8, name, "eglinfo") and !std.mem.eql(u8, name, "vulkaninfo")) return "";
    return trim(output.items);
}

fn waitReadable(fd: c_int, deadline: i64) bool {
    var pollfd = c.pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
    while (true) {
        const remaining = deadline - platform.clock.monotonicMs();
        if (remaining <= 0) return false;
        const result = c.poll(&pollfd, 1, @intCast(remaining));
        if (result < 0 and std.posix.errno(result) == .INTR) continue;
        return result > 0 and pollfd.revents & (c.POLLIN | c.POLLHUP) != 0;
    }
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
