//! Native Xcursor files. Theme pack validation and client cursors use the
//! same metadata pass. Only the client reads pixels, for one nominal size.
const std = @import("std");
const c = @import("c_gfx");
const Allocator = std.mem.Allocator;

pub const Theme = @import("xcursor_theme.zig");
pub const max_file_bytes = 40 << 20;
const max_entries = 65536;
const max_frames = 256; // Per nominal size, not per file.
const max_dimension = 512;
const missing_delay_ms = 100;
const image_type = 0xfffd0002;

pub const Frame = struct {
    width: u32,
    height: u32,
    hotspot_x: u32,
    hotspot_y: u32,
    delay_ms: u32,
    /// Premultiplied native-endian ARGB8888, in row order.
    pixels: []const u32,

    fn duration(self: Frame) i64 {
        // Some animated themes omit delays. Never arm a zero-length timer.
        return if (self.delay_ms == 0) missing_delay_ms else self.delay_ms;
    }
};

pub const Cursor = struct {
    nominal: u32,
    frames: []const Frame,
    cycle_ms: i64,

    pub fn deinit(self: Cursor, a: Allocator) void {
        for (self.frames) |frame| a.free(frame.pixels);
        a.free(self.frames);
    }

    pub const Phase = struct { index: usize, remaining_ms: ?i64 };

    /// Use elapsed time rather than counting ticks. A late wake skips missed
    /// frames without shifting the rest of the animation.
    pub fn phase(self: Cursor, elapsed_ms: i64) Phase {
        if (self.frames.len == 1) return .{ .index = 0, .remaining_ms = null };
        var offset = @mod(elapsed_ms, self.cycle_ms);
        for (self.frames, 0..) |frame, i| {
            const duration = frame.duration();
            if (offset < duration) return .{ .index = i, .remaining_ms = duration - offset };
            offset -= duration;
        }
        unreachable;
    }
};

/// Follow ordinary cursor symlinks (many names are aliases). Open nonblocking
/// before checking the descriptor so a FIFO cannot stall a client.
pub const File = struct {
    fd: c_int,
    length: usize,

    pub fn open(path: [*:0]const u8, limit: usize) !File {
        const fd = c.open(path, c.O_RDONLY | c.O_CLOEXEC | c.O_NONBLOCK | c.O_NOCTTY);
        if (fd < 0) return error.Unreadable;
        errdefer _ = c.close(fd);
        var stat: c.struct_stat = undefined;
        if (c.fstat(fd, &stat) != 0 or stat.st_mode & std.c.S.IFMT != std.c.S.IFREG or
            stat.st_size <= 0 or stat.st_size > limit) return error.InvalidFile;
        return .{ .fd = fd, .length = @intCast(stat.st_size) };
    }

    pub fn close(self: File) void {
        _ = c.close(self.fd);
    }

    pub fn read(self: File, at: usize, bytes: []u8) !void {
        if (at > self.length or bytes.len > self.length - at) return error.Truncated;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const count = c.pread(self.fd, bytes.ptr + offset, bytes.len - offset, @intCast(at + offset));
            if (count < 0 and std.posix.errno(count) == .INTR) continue;
            if (count <= 0) return error.Truncated;
            offset += @intCast(count);
        }
    }

    fn words(self: File, at: usize, out: []u32) !void {
        try self.read(at, std.mem.sliceAsBytes(out));
        if (@import("builtin").cpu.arch.endian() == .big) {
            for (out) |*word| word.* = @byteSwap(word.*);
        }
    }
};

const Image = struct {
    offset: usize,
    width: u32,
    height: u32,
    hotspot_x: u32,
    hotspot_y: u32,
    delay_ms: u32,
};

const Selection = struct {
    nominal: u32 = 0,
    count: usize = 0,
    images: [max_frames]Image = undefined,
};

fn distance(size: u32, requested: u32) u32 {
    return @max(size, requested) - @min(size, requested);
}

fn scan(a: Allocator, file: File, requested: u32) !Selection {
    var header: [4]u32 = undefined;
    try file.words(0, &header);
    const magic, const header_len, const version, const entries = header;
    if (magic != 0x72756358 or header_len < @sizeOf(@TypeOf(header)) or version >> 16 != 1 or
        entries == 0 or entries > max_entries) return error.InvalidHeader;

    const toc_words = 3;
    const toc_bytes = entries * toc_words * @sizeOf(u32);
    if (header_len > file.length or toc_bytes > file.length - header_len) return error.Truncated;
    const toc = try a.alloc(u32, toc_words * entries);
    defer a.free(toc);
    try file.words(header_len, toc);
    const toc_end = header_len + toc_bytes;
    const sizes = try a.alloc(u32, entries);
    defer a.free(sizes);
    var image_count: usize = 0;
    var selected: Selection = .{};
    for (0..entries) |i| {
        const kind, const size, const at = toc[i * toc_words ..][0..toc_words].*;
        if (at < toc_end) return error.InvalidOffset;
        var chunk: [9]u32 = undefined;
        const words: usize = if (kind == image_type) 9 else 4;
        try file.words(at, chunk[0..words]);
        const length = chunk[0];
        if (length < words * @sizeOf(u32) or length > file.length - at or
            chunk[1] != kind or chunk[2] != size) return error.InvalidChunk;
        if (kind != image_type) continue; // Comments and future chunk types.
        const width, const height, const xhot, const yhot, const delay = chunk[4..9].*;
        if (size == 0 or chunk[3] == 0 or width == 0 or height == 0 or
            width > max_dimension or height > max_dimension or xhot >= width or yhot >= height or
            width * height * 4 > file.length - at - length) return error.InvalidImage;

        sizes[image_count] = size;
        image_count += 1;
        // First in table order wins equal distances. The actual image can be
        // rectangular, and successive frames can have different dimensions.
        if (selected.nominal == 0 or distance(size, requested) < distance(selected.nominal, requested)) {
            selected.nominal = size;
            selected.count = 0;
        }
        if (size != selected.nominal) continue;
        if (selected.count == max_frames) return error.TooManyFrames;
        selected.images[selected.count] = .{
            .offset = at + length,
            .width = width,
            .height = height,
            .hotspot_x = xhot,
            .hotspot_y = yhot,
            .delay_ms = delay,
        };
        selected.count += 1;
    }
    if (image_count == 0) return error.NoImages;
    // Check even unselected sizes. The table need not group them together.
    if (image_count > max_frames) {
        std.mem.sortUnstable(u32, sizes[0..image_count], {}, std.sort.asc(u32));
        for (max_frames..image_count) |i| {
            if (sizes[i] == sizes[i - max_frames]) return error.TooManyFrames;
        }
    }
    return selected;
}

pub fn validate(a: Allocator, path: [*:0]const u8) !void {
    const file = try File.open(path, max_file_bytes);
    defer file.close();
    _ = try scan(a, file, 0);
}

/// The caller owns the returned cursor. Bound decoded data separately from
/// file size because multiple TOC entries can refer to the same pixels.
pub fn load(a: Allocator, path: [*:0]const u8, requested: u32, pixel_budget: usize) !Cursor {
    const file = try File.open(path, max_file_bytes);
    defer file.close();
    const selected = try scan(a, file, requested);
    const images = selected.images[0..selected.count];
    var remaining: usize = @min(pixel_budget, max_file_bytes);
    for (images) |image| {
        const bytes = image.width * image.height * 4;
        if (bytes > remaining) return error.PixelLimit;
        remaining -= bytes;
    }
    const frames = try a.alloc(Frame, images.len);
    errdefer a.free(frames);
    var loaded: usize = 0;
    errdefer for (frames[0..loaded]) |frame| a.free(frame.pixels);
    var cycle_ms: i64 = 0;
    for (frames, images) |*frame, image| {
        const pixels = try a.alloc(u32, image.width * image.height);
        errdefer a.free(pixels);
        try file.words(image.offset, pixels);
        frame.* = .{
            .width = image.width,
            .height = image.height,
            .hotspot_x = image.hotspot_x,
            .hotspot_y = image.hotspot_y,
            .delay_ms = image.delay_ms,
            .pixels = pixels,
        };
        cycle_ms += frame.duration();
        loaded += 1;
    }
    return .{ .nominal = selected.nominal, .frames = frames, .cycle_ms = cycle_ms };
}

test {
    _ = @import("xcursor_tests.zig");
}
