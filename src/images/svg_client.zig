//! Run the sibling decoder with a pre-opened input descriptor. Neither a path
//! nor shell syntax crosses the decode boundary. This runs on app workers.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const wire = @import("svg_protocol.zig");
const a = std.heap.c_allocator;
const c = std.c;

pub const Size = wire.Size;
pub const Format = wire.Format;

const helper_name = "rediwm-image-decode";

pub const Result = struct { pixels: []u32, header: wire.Header };

pub fn isSvg(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".svg") or
        std.ascii.endsWithIgnoreCase(path, ".svgz") or std.ascii.endsWithIgnoreCase(path, ".svg.gz");
}

/// The decoder beside this program. Unit tests run from the build cache, so the
/// build tells them where it is.
fn helperPath(buf: *[platform.exe.max_path]u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    if (builtin.is_test) if (std.c.getenv("REDIWM_TEST_IMAGE_DECODE")) |path| return std.mem.span(path);
    return platform.exe.sibling(buf, helper_name);
}

/// No error is a reason to decode the file elsewhere: a hostile file may have
/// caused it.
pub fn load(io: std.Io, fd: std.posix.fd_t, format: Format, box: ?wire.Size, max_pixels: usize) !Result {
    var exe_buf: [platform.exe.max_path]u8 = undefined;
    const helper = helperPath(&exe_buf) orelse return error.NotInstalled;
    return loadUsing(io, helper, fd, format, box, max_pixels);
}

/// `load` at full size, for the largest pictures: the answer comes in a memfd
/// that the worker fills, so no pipe buffer grows beside it. The worker's own
/// alarm and file size limit hold even if a hostile file takes it over.
pub fn loadFull(allocator: std.mem.Allocator, io: std.Io, fd: std.posix.fd_t, format: Format, max_pixels: usize) !Result {
    if (builtin.os.tag != .linux) return error.NotInstalled;
    var exe_buf: [platform.exe.max_path]u8 = undefined;
    const helper = helperPath(&exe_buf) orelse return error.NotInstalled;
    const answer = c.memfd_create("rediwm-image", std.os.linux.MFD.CLOEXEC);
    if (answer < 0) return error.SystemResources;
    defer _ = c.close(answer);
    var limit: [24]u8 = undefined;
    {
        var child = std.process.spawn(io, .{
            .argv = &.{ helper, "0", "0", try std.fmt.bufPrint(&limit, "{d}", .{max_pixels}), @tagName(format) },
            .stdin = .{ .file = .{ .handle = fd, .flags = .{ .nonblocking = false } } },
            .stdout = .{ .file = .{ .handle = answer, .flags = .{ .nonblocking = false } } },
            .stderr = .ignore,
        }) catch |err| switch (err) {
            error.FileNotFound => return error.NotInstalled,
            else => |failure| return failure,
        };
        defer child.kill(io);
        try checkExit(try child.wait(io));
    }
    // The worker is gone, so nothing changes the file any more.
    var head: [wire.header_len]u8 = undefined;
    try readAt(answer, &head, 0);
    const header = try wire.Header.parseSizes(&head, null, max_pixels);
    if (c.lseek(answer, 0, c.SEEK.END) != @as(i64, @intCast(header.packetLen()))) return error.InvalidImage;
    const pixels = try allocator.alloc(u32, @intCast(header.raster.area()));
    errdefer allocator.free(pixels);
    try readAt(answer, std.mem.sliceAsBytes(pixels), wire.header_len);
    return .{ .pixels = pixels, .header = header };
}

fn readAt(fd: std.posix.fd_t, bytes: []u8, start: usize) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = c.pread(fd, bytes[offset..].ptr, bytes.len - offset, @intCast(start + offset));
        if (n <= 0) return error.InvalidImage;
        offset += @intCast(n);
    }
}

fn checkExit(term: std.process.Child.Term) !void {
    if (term != .exited) return error.DecodeFailed;
    return switch (term.exited) {
        @backingInt(wire.Exit.success) => {},
        @backingInt(wire.Exit.unavailable) => error.Unavailable,
        @backingInt(wire.Exit.too_large) => error.ImageTooLarge,
        @backingInt(wire.Exit.unsupported_format) => error.UnsupportedFormat,
        else => error.UnsupportedImage,
    };
}

fn loadUsing(io: std.Io, helper: []const u8, fd: std.posix.fd_t, format: Format, box: ?wire.Size, max_pixels: usize) !Result {
    var width: [12]u8 = undefined;
    var height: [12]u8 = undefined;
    var limit: [24]u8 = undefined;
    const w = if (box) |bounds| bounds.width else 0;
    const h = if (box) |bounds| bounds.height else 0;
    var child = std.process.spawn(io, .{
        .argv = &.{
            helper,
            try std.fmt.bufPrint(&width, "{d}", .{w}),
            try std.fmt.bufPrint(&height, "{d}", .{h}),
            try std.fmt.bufPrint(&limit, "{d}", .{max_pixels}),
            @tagName(format),
        },
        .stdin = .{ .file = .{ .handle = fd, .flags = .{ .nonblocking = true } } },
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.NotInstalled,
        else => |failure| return failure,
    };
    defer child.kill(io);

    var streams: std.Io.File.MultiReader.Buffer(1) = undefined;
    var output: std.Io.File.MultiReader = undefined;
    output.init(a, io, streams.toStreams(), &.{child.stdout.?});
    defer output.deinit();

    const timeout: std.Io.Timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(format.seconds(max_pixels, box != null) + 1) }) };
    const pixel_limit = if (box) |bounds| @min(max_pixels, bounds.pixelCount() orelse max_pixels) else max_pixels;
    const byte_limit = wire.header_len + pixel_limit * 4;
    const reader = output.reader(0);
    while (output.fill(32 * 1024, timeout)) |_| {
        if (reader.buffered().len > byte_limit) return error.InvalidImage;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |failure| return failure,
    }
    try output.checkAnyError();
    try checkExit(try child.wait(io));

    const bytes = reader.buffered();
    const header = try wire.Header.parse(bytes, box, max_pixels);
    const pixels = try a.alloc(u32, header.raster.pixelCount().?);
    @memcpy(std.mem.sliceAsBytes(pixels), bytes[wire.header_len..]);
    return .{ .pixels = pixels, .header = header };
}
