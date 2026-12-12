//! Publish only complete PNGs: file browsers may inspect a path at IN_CREATE.
//! All I/O runs on the capture worker, never on the compositor event loop.
const std = @import("std");
const platform = @import("platform");
const destination = @import("../capture/destination.zig");
const c = @import("c");

const path_len = 4096;

/// Writes `bytes` to a fresh staging file in `directory` and returns its
/// path (in `name_buf`, not owned). The file is complete and closed: only
/// the publish step is left to the caller.
fn stagePng(name_buf: []u8, directory: []const u8, bytes: []const u8) ![:0]u8 {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.InvalidPng;
    const temporary = try std.fmt.bufPrintSentinel(name_buf, "{s}/.rediwm-screenshot-XXXXXX", .{directory}, 0);
    const fd = c.mkostemp(temporary.ptr, c.O_CLOEXEC);
    if (fd < 0) return error.CreateFailed;
    var closed = false;
    defer if (!closed) {
        _ = c.close(fd);
    };
    // The staged file exists from here: a failed write or sync removes it,
    // a successful return hands the name to the caller's publish step.
    errdefer _ = c.unlink(temporary.ptr);

    var written: usize = 0;
    while (written < bytes.len) {
        const wrote = c.write(fd, bytes.ptr + written, bytes.len - written);
        if (wrote < 0 and std.posix.errno(wrote) == .INTR) continue;
        if (wrote <= 0) return error.WriteFailed;
        written += @intCast(wrote);
    }
    while (c.fsync(fd) != 0) {
        if (std.posix.errno(@as(c_int, -1)) != .INTR) return error.SyncFailed;
    }
    // close() must not be retried on Linux, even after EINTR.
    const close_result = c.close(fd);
    closed = true;
    if (close_result != 0) return error.CloseFailed;
    return temporary;
}

/// Writes a PNG to an explicitly chosen `path` (an IPC caller's), which must
/// not exist: the publish is a no-replace rename, so an occupied path — a
/// symlink or another writer winning the race after queueRequest checked —
/// fails the capture instead of overwriting it.
pub fn writePngFile(path: []const u8, bytes: []const u8) !void {
    var name_buf: [path_len]u8 = undefined;
    const temporary = try stagePng(&name_buf, std.fs.path.dirname(path) orelse ".", bytes);
    var path_buf: [path_len]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0);
    platform.fs.renameNoReplace(temporary.ptr, target.ptr) catch return error.PublishFailed;
}

/// Writes a PNG to the first free candidate of `base` — the shared default
/// destination, collision suffix included — and returns the actual path
/// (allocated with `a`), the name every consumer must report.
pub fn writePngAuto(a: std.mem.Allocator, base: []const u8, bytes: []const u8) ![]u8 {
    var name_buf: [path_len]u8 = undefined;
    const temporary = try stagePng(&name_buf, std.fs.path.dirname(base) orelse ".", bytes);
    return destination.publishStaged(a, temporary.ptr, base);
}
