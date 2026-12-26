//! Shared bounded publication receipt from the recorder process.
const std = @import("std");
const c = @import("c");

/// Parse exactly one complete newline-terminated path receipt. The child
/// already published the file; failure here must never remove or republish it.
pub fn parsePublishedReceipt(receipt: []const u8, base: []const u8) ?[]const u8 {
    const destination = @import("destination.zig");
    if (receipt.len < 2 or receipt.len > destination.max_path + 1) return null;
    if (receipt[receipt.len - 1] != '\n') return null;
    const line = receipt[0 .. receipt.len - 1];
    if (std.mem.indexOfScalar(u8, line, '\n') != null or
        std.mem.indexOfScalar(u8, line, '\r') != null or
        std.mem.indexOfScalar(u8, line, 0) != null) return null;
    if (std.mem.eql(u8, line, base)) return line;
    const extension = std.fs.path.extension(base);
    if (extension.len == 0 or !std.mem.endsWith(u8, line, extension)) return null;
    const stem = base[0 .. base.len - extension.len];
    if (!std.mem.startsWith(u8, line, stem)) return null;
    const suffix = line[stem.len .. line.len - extension.len];
    if (suffix.len != 4 or suffix[0] != '-') return null;
    const number = std.fmt.parseInt(u16, suffix[1..], 10) catch return null;
    if (number == 0 or number > destination.max_suffix) return null;
    for (suffix[1..]) |digit| if (digit < '0' or digit > '9') return null;
    return line;
}

/// The recorder's stdout has one bounded line. Read after child exit; reject
/// missing, truncated or extra data. No stdout contents are trusted as paths
/// unless they match the frozen capture base plus an allowed collision suffix.
pub fn readPublished(allocator: std.mem.Allocator, fd: c_int, base: []const u8) ?[]u8 {
    if (fd < 0) return null;
    // A helper descendant must not hold the UI event loop in a blocking
    // read after the recorder itself has exited. Require actual EOF.
    const flags = c.fcntl(fd, c.F_GETFL);
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return null;
    const destination = @import("destination.zig");
    var buf: [destination.max_path + 2]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const count = c.read(fd, buf[len..].ptr, buf.len - len);
        if (count < 0) {
            if (std.posix.errno(count) == .INTR) continue;
            return null;
        }
        if (count == 0) break;
        len += @intCast(count);
    }
    // An oversized or unterminated receipt is not a successful report.
    if (len == buf.len) return null;
    const line = parsePublishedReceipt(buf[0..len], base) orelse return null;
    return allocator.dupe(u8, line) catch null;
}

test "recording receipt requires one complete path matching the frozen base" {
    const testing = std.testing;
    const base = "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00.mp4";
    try testing.expectEqualStrings(base, parsePublishedReceipt(base ++ "\n", base).?);
    try testing.expectEqualStrings(
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-001.mp4",
        parsePublishedReceipt("/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-001.mp4\n", base).?,
    );
    for ([_][]const u8{
        "",
        base,
        base ++ "\n\n",
        base ++ "\n" ++ base ++ "\n",
        base ++ "\r\n",
        base ++ "other\n",
        "/tmp/Videos/Recordings/other.mp4\n",
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-000.mp4\n",
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-1000.mp4\n",
        "/tmp/Videos/Recordings/Recording-2026-12-12_16-46-00-abc.mp4\n",
        "/tmp/Videos/Recordings/sub/Recording-2026-12-12_16-46-00.mp4\n",
    }) |invalid| try testing.expect(parsePublishedReceipt(invalid, base) == null);
}

test "recording receipt pipe never blocks on a retained writer" {
    const a = std.testing.allocator;
    const base = "/tmp/Recording-2026-12-12_16-46-00.mp4";
    var pipe: [2]c_int = undefined;
    try std.testing.expect(c.pipe2(&pipe, c.O_CLOEXEC) == 0);
    defer _ = c.close(pipe[0]);
    const line = base ++ "\n";
    try std.testing.expectEqual(@as(isize, @intCast(line.len)), c.write(pipe[1], line, line.len));
    // A writer retained by someone other than the exited child is not EOF.
    try std.testing.expect(readPublished(a, pipe[0], base) == null);
    try std.testing.expectEqual(@as(isize, @intCast(line.len)), c.write(pipe[1], line, line.len));
    _ = c.close(pipe[1]);
    const published = readPublished(a, pipe[0], base).?;
    defer a.free(published);
    try std.testing.expectEqualStrings(base, published);
}
