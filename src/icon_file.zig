//! Icon files that an app names: in a notification, a tray entry or a launcher.
//! They are decoded by the isolated image worker, never in the compositor, so a
//! file made to break a decoder cannot end the session. Theme icons, which the
//! user installed, stay in `icon_cache.zig`. Call from a worker thread: one icon
//! costs a few milliseconds, a hostile one a few seconds.
const std = @import("std");
const worker = @import("images/svg_client.zig");
const c = std.c;

const log = std.log.scoped(.icon);

const max_file_bytes = 16 << 20;
const max_pixels = 16 << 20;

/// Fits the icon into a `size` square. Null when the file is missing or is no
/// usable icon; an error when trying again may help. The caller frees `pixels`
/// with the C allocator.
pub fn load(io: std.Io, path: [:0]const u8, size: u32) !?worker.Result {
    // Not blocking: an app may name a pipe that nobody writes to.
    const fd = c.open(path, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (fd < 0) return switch (c.errno(fd)) {
        .NOENT, .NOTDIR, .NAMETOOLONG, .LOOP => null,
        else => error.IconUnreadable,
    };
    defer _ = c.close(fd);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size == 0 or stat.size > max_file_bytes) return null;

    var header: [12]u8 = undefined;
    const count = c.pread(fd, &header, header.len, 0);
    if (count <= 0) return null;
    const format = worker.Format.sniff(header[0..@intCast(count)]) orelse
        if (worker.isSvg(path)) .svg_icon else return null;
    switch (format) {
        .png, .jpeg, .webp, .gif, .bmp, .ico, .svg_icon => {},
        .svg, .tiff, .pnm, .heif => return null,
    }
    return worker.load(io, fd, format, .{ .width = size, .height = size }, max_pixels) catch |err| switch (err) {
        error.UnsupportedImage, error.UnsupportedFormat, error.InvalidImage, error.ImageTooLarge, error.DecodeFailed, error.Timeout => {
            log.warn("the image worker refused the icon {s}: {}", .{ path, err });
            return null;
        },
        else => return err,
    };
}
