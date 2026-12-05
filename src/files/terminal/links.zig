//! Resolve links from the terminal grid and launch them through the desktop.
const std = @import("std");
const platform = @import("platform");
const model = @import("model.zig");
const tc = model.c;
const Point = model.Point;

pub const buffer_size = 4096;

pub fn at(session: *tc.FT, point: Point, buffer: *[buffer_size]u8) ?[]const u8 {
    if (tc.ft_link_at(session, point.line, point.col)) |uri| return webUri(std.mem.span(uri));
    const hit = byteAt(session, point) orelse return null;

    // Keep the clicked cell within a bounded run of printable URL characters.
    var first = buffer.len / 2;
    var end = first + 1;
    buffer[first] = hit;
    var before = point;
    while (first > 0) {
        before = previous(session, before) orelse break;
        const char = byteAt(session, before) orelse break;
        first -= 1;
        buffer[first] = char;
    }
    var after = point;
    while (end < buffer.len) {
        after = next(session, after) orelse break;
        buffer[end] = byteAt(session, after) orelse break;
        end += 1;
    }
    // Reject a truncated run instead of launching a different URL.
    if (end == buffer.len and next(session, after) != null) return null;
    const token = buffer[first..end];
    const hit_offset = buffer.len / 2 - first;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, token, from, "http")) |start| {
        from = start + 4;
        if (start > hit_offset) break;
        if (start != 0 and std.mem.indexOfScalar(u8, "([{,;=", token[start - 1]) == null) continue;
        const uri = trimEnd(token[start..]);
        if (hit_offset - start < uri.len) if (webUri(uri)) |valid| return valid;
    }
    return null;
}

/// The link whose first cell is `point`, to list every link on screen. A
/// plain URL starts with `http` after a cell that may precede one, so most
/// cells are rejected without reading the run around them.
pub fn startingAt(session: *tc.FT, point: Point, buffer: *[buffer_size]u8) ?[]const u8 {
    if (tc.ft_link_at(session, point.line, point.col)) |raw| {
        const uri = webUri(std.mem.span(raw)) orelse return null;
        const before = previous(session, point) orelse return uri;
        const earlier = tc.ft_link_at(session, before.line, before.col) orelse return uri;
        return if (std.mem.eql(u8, std.mem.span(earlier), std.mem.span(raw))) null else uri;
    }
    var position = point;
    for ("http") |expected| {
        if (byteAt(session, position) != expected) return null;
        position = next(session, position) orelse return null;
    }
    if (previous(session, point)) |before| if (byteAt(session, before)) |char|
        if (std.mem.indexOfScalar(u8, "([{,;=", char) == null) return null;
    const uri = at(session, point, buffer) orelse return null;
    return if (uri.ptr == buffer[buffer.len / 2 ..].ptr) uri else null;
}

fn trimEnd(input: []const u8) []const u8 {
    var uri = input;
    while (uri.len > 0) {
        const last = uri[uri.len - 1];
        const opening: u8 = switch (last) {
            ')' => '(',
            ']' => '[',
            '}' => '{',
            '.', ',', ';', ':', '!', '?' => 0,
            else => break,
        };
        if (opening != 0 and std.mem.count(u8, uri, &.{opening}) >= std.mem.count(u8, uri, &.{last})) break;
        uri = uri[0 .. uri.len - 1];
    }
    return uri;
}

fn webUri(uri: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, uri, "https://") and !std.mem.startsWith(u8, uri, "http://")) return null;
    if (!std.unicode.utf8ValidateSlice(uri)) return null;
    for (uri) |char| if (char <= ' ' or char == 127 or char == '\\') return null;
    const parsed = std.Uri.parse(uri) catch return null;
    const host = parsed.host orelse return null;
    if (host.isEmpty() or parsed.user != null or parsed.password != null) return null;
    return uri;
}

fn byteAt(session: *tc.FT, point: Point) ?u8 {
    var cell: tc.FT_Cell = undefined;
    if (!tc.ft_cell_at(session, point.line, point.col, &cell) or cell.width != 1 or cell.chars[1] != 0 or cell.attrs & tc.FT_CONCEAL != 0) return null;
    const chars = cell.chars[0];
    if (chars <= ' ' or chars >= 127 or std.mem.indexOfScalar(u8, "<>\"'\\|\x60", @intCast(chars)) != null) return null;
    return @intCast(chars);
}

fn previous(session: *tc.FT, point: Point) ?Point {
    if (point.col > 0) return .{ .line = point.line, .col = point.col - 1 };
    if (!tc.ft_wrapped_at(session, point.line - 1)) return null;
    return .{ .line = point.line - 1, .col = tc.ft_cols(session) - 1 };
}

fn next(session: *tc.FT, point: Point) ?Point {
    if (point.col + 1 < tc.ft_cols(session)) return .{ .line = point.line, .col = point.col + 1 };
    if (!tc.ft_wrapped_at(session, point.line)) return null;
    return .{ .line = point.line + 1, .col = 0 };
}

pub fn launch(a: std.mem.Allocator, io: std.Io, directory: []const u8, scope: bool, children: *platform.child.Set, uri: []const u8) !void {
    var helper_buf: [4096]u8 = undefined;
    const helper = platform.exe.sibling(&helper_buf, "rediwm-files-terminal") orelse return error.NoExecutable;
    var child = try std.process.spawn(io, .{ .argv = &.{ helper, if (scope) "1" else "0", directory, "--external", "xdg-open", uri } });
    children.add(a, child.id.?) catch |err| {
        child.kill(io);
        return err;
    };
}

pub fn scopes(environ: std.process.Environ) bool {
    const policy = @import("../../session/launch_policy.zig");
    const flag = environ.getPosix("REDIWM_APP_SCOPES");
    if (policy.isTruthy(flag)) return true;
    if (policy.isFalsy(flag)) return false;
    var view = policy.viewFromEnviron(environ);
    view.host_display = null;
    return policy.isTruthy(view.login_session) and !policy.isNested(view);
}
