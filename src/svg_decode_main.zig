//! One-shot isolated image worker. The caller gives it the already-open image on stdin;
//! it can write pixels only to stdout and cannot open paths or sockets.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const svg = @import("ui/svg.zig");
const avif = @import("images/avif.zig");
const bmp = @import("images/bmp.zig");
const gif = @import("images/gif.zig");
const tiff = @import("images/tiff.zig");
const webp = @import("images/webp.zig");
const wire = @import("images/svg_protocol.zig");
const a = std.heap.c_allocator;
const c = std.c;

pub fn main(init: std.process.Init.Minimal) u8 {
    return @backingInt(run(init));
}

fn run(init: std.process.Init.Minimal) wire.Exit {
    if (builtin.os.tag != .linux) return .unavailable;
    var args = init.args.iterate();
    _ = args.next();
    const width = std.fmt.parseInt(u32, args.next() orelse return .bad_image, 10) catch return .bad_image;
    const height = std.fmt.parseInt(u32, args.next() orelse return .bad_image, 10) catch return .bad_image;
    const limit = std.fmt.parseInt(usize, args.next() orelse return .bad_image, 10) catch return .bad_image;
    const format = if (args.next()) |arg|
        std.meta.stringToEnum(wire.Format, arg) orelse return .bad_image
    else
        .svg;
    if (args.next() != null or width > wire.max_edge or height > wire.max_edge or
        (width == 0) != (height == 0) or limit == 0 or limit > wire.max_pixels)
        return .bad_image;

    const memory_limit = 768 * 1024 * 1024;
    if (c.setrlimit(.AS, &.{ .cur = memory_limit, .max = memory_limit }) != 0) return .unavailable;
    // Also cap the worker when invoked without the parent-side pipe deadline.
    _ = c.alarm(5);
    sandbox() catch return .unavailable;

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(a);
    var buffer: [32 * 1024]u8 = undefined;
    while (true) {
        const n = c.read(0, &buffer, buffer.len);
        if (n == 0) break;
        if (n < 0) return .bad_image;
        const len: usize = @intCast(n);
        if (len > wire.max_input_bytes - input.items.len) return .too_large;
        input.appendSlice(a, buffer[0..len]) catch return .too_large;
    }

    const box: ?wire.Size = if (width == 0) null else .{ .width = width, .height = height };
    return switch (format) {
        .svg => decodeSvg(input.items, box, limit),
        .webp => decodeWebp(input.items, box, limit),
        .bmp, .gif, .tiff, .avif => decodeRaster(format, input.items, box, limit),
    };
}

fn decodeSvg(input: []const u8, box: ?wire.Size, limit: usize) wire.Exit {
    const tree = svg.Tree.parse(input) catch return .bad_image;
    defer tree.deinit();
    const natural_size = tree.dimensions();
    const source: wire.Size = .{ .width = natural_size.width, .height = natural_size.height };
    if ((source.pixelCount() orelse return .too_large) > limit) return .too_large;
    const raster = wire.fit(source, box);
    const pixels = tree.renderSize(a, .{ .width = raster.width, .height = raster.height }) catch return .bad_image;
    defer a.free(pixels);
    return emit(source, raster, pixels);
}

fn decodeWebp(input: []const u8, box: ?wire.Size, limit: usize) wire.Exit {
    const codec_box: ?webp.Box = if (box) |b| .{ .w = @intCast(b.width), .h = @intCast(b.height) } else null;
    const decoded = webp.load(input, codec_box, @intCast(limit)) catch |err| return switch (err) {
        error.ImageTooLarge, error.OutOfMemory => .too_large,
        else => .bad_image,
    };
    const image = decoded orelse return .unsupported_format;
    defer image.deinit();
    return emit(
        .{ .width = @intCast(image.src_w), .height = @intCast(image.src_h) },
        .{ .width = @intCast(image.w), .height = @intCast(image.h) },
        image.pixels,
    );
}

fn decodeRaster(format: wire.Format, input: []const u8, box: ?wire.Size, limit: usize) wire.Exit {
    const w: i32 = if (box) |bounds| @intCast(bounds.width) else 0;
    const h: i32 = if (box) |bounds| @intCast(bounds.height) else 0;
    const budget: i64 = @intCast(limit);
    switch (format) {
        .avif => {
            const decoded = avif.load(input, if (box != null) .{ .w = w, .h = h } else null, budget) catch |err| return rasterError(err);
            const image = decoded orelse return .unsupported_format;
            defer image.deinit();
            return emitRaster(image.src_w, image.src_h, image.w, image.h, box, image.pixels);
        },
        .bmp => {
            const decoded = bmp.load(a, input, if (box != null) .{ .w = w, .h = h } else null, budget) catch |err| return rasterError(err);
            const image = decoded orelse return .unsupported_format;
            defer a.free(image.pixels);
            return emitRaster(image.src_w, image.src_h, image.w, image.h, box, image.pixels);
        },
        .gif => {
            const decoded = gif.load(input, w, h, budget) catch |err| return rasterError(err);
            const image = decoded orelse return .unsupported_format;
            defer a.free(image.pixels);
            return emitRaster(image.src_w, image.src_h, image.w, image.h, box, image.pixels);
        },
        .tiff => {
            const decoded = tiff.load(input, if (box != null) .{ .w = w, .h = h } else null, budget) catch |err| return rasterError(err);
            const image = decoded orelse return .unsupported_format;
            if (image.w <= 0 or image.h <= 0) return .bad_image;
            const image_size = (wire.Size{ .width = @intCast(image.w), .height = @intCast(image.h) }).pixelCount() orelse return .bad_image;
            const pixels = (image.pixels orelse return .bad_image)[0..image_size];
            defer a.free(pixels);
            return emitRaster(image.src_w, image.src_h, image.w, image.h, box, pixels);
        },
        else => unreachable,
    }
}

fn rasterError(err: anyerror) wire.Exit {
    return switch (err) {
        error.ImageTooLarge, error.OutOfMemory => .too_large,
        else => .bad_image,
    };
}

fn emitRaster(sw: i32, sh: i32, w: i32, h: i32, box: ?wire.Size, pixels: []const u32) wire.Exit {
    if (sw <= 0 or sh <= 0 or w <= 0 or h <= 0) return .bad_image;
    const source: wire.Size = .{ .width = @intCast(sw), .height = @intCast(sh) };
    const raster: wire.Size = .{ .width = @intCast(w), .height = @intCast(h) };
    const fit = wire.fit(source, box);
    if (raster.width != fit.width or raster.height != fit.height or
        pixels.len != (raster.pixelCount() orelse return .bad_image)) return .bad_image;
    return emit(source, raster, pixels);
}

fn emit(source: wire.Size, raster: wire.Size, pixels: []const u32) wire.Exit {
    const header = (wire.Header{ .source = source, .raster = raster }).encode();
    if (!writeAll(&header) or !writeAll(std.mem.sliceAsBytes(pixels))) return .bad_image;
    return .success;
}

fn writeAll(bytes: []const u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = c.write(1, bytes[offset..].ptr, bytes.len - offset);
        if (n <= 0) return false;
        offset += @intCast(n);
    }
    return true;
}

fn sandbox() !void {
    const seccomp = platform.seccomp;
    var buffer: [128]seccomp.Insn = undefined;
    var filter = try seccomp.Builder.init(&buffer);
    try filter.ruleArg(seccomp.number("read").?, seccomp.allow, .{ .index = 0, .value = 0 });
    try filter.ruleArg(seccomp.number("write").?, seccomp.allow, .{ .index = 0, .value = 1 });
    // The Rust and libc allocators use anonymous memory, never mapped files.
    const anonymous = 1 << @bitOffsetOf(std.os.linux.MAP, "ANONYMOUS");
    try filter.ruleArg(seccomp.number("mmap").?, seccomp.allow, .{ .index = 3, .mask = anonymous, .value = anonymous });
    inline for (.{ "brk", "munmap", "mremap", "madvise", "futex", "getrandom", "clock_gettime", "exit", "exit_group", "rt_sigreturn" }) |name| {
        if (seccomp.number(name)) |number| try filter.rule(number, seccomp.allow);
    }
    try platform.process.noNewPrivileges();
    try seccomp.install(try filter.finish(seccomp.errno(.PERM)));
}
