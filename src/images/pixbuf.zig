//! GdkPixbuf, for FreeBSD only: it has no isolated image worker yet
//! (`svg_client.zig`). Linux builds neither import nor link this.
const std = @import("std");
const c = @import("c_gfx");
const png = @import("../png.zig");
const decode = @import("decode.zig");
const Box = decode.Box;
const Image = decode.Image;
const a = std.heap.c_allocator;
const Pixbuf = opaque {};
const GError = opaque {};
const PixbufLoader = opaque {};
extern fn gdk_pixbuf_loader_new() *PixbufLoader;
extern fn gdk_pixbuf_loader_write(*PixbufLoader, [*]const u8, usize, ?*?*GError) c_int;
extern fn gdk_pixbuf_loader_close(*PixbufLoader, ?*?*GError) c_int;
extern fn gdk_pixbuf_loader_get_pixbuf(*PixbufLoader) ?*Pixbuf;
extern fn gdk_pixbuf_loader_set_size(*PixbufLoader, c_int, c_int) void;
extern fn g_signal_connect_data(*PixbufLoader, [*:0]const u8, *const fn (*PixbufLoader, c_int, c_int, *SizeState) callconv(.c) void, *SizeState, ?*anyopaque, c_uint) c_ulong;
const SizeState = struct { box: ?Box, limit: i64, too_large: bool = false, src_w: i32 = 0, src_h: i32 = 0 };
fn sizePrepared(loader: *PixbufLoader, w: c_int, h: c_int, state: *SizeState) callconv(.c) void {
    state.src_w = w;
    state.src_h = h;
    if (w <= 0 or h <= 0 or w > 32768 or h > 32768 or @as(i64, w) * h > state.limit) {
        state.too_large = true;
        // The signal precedes pixel allocation. Limit this chunk's allocation,
        // then stop feeding the decoder immediately after write returns.
        gdk_pixbuf_loader_set_size(loader, 1, 1);
    } else if (state.box) |box| {
        const scale = @min(1, @min(@as(f64, @floatFromInt(box.w)) / @as(f64, @floatFromInt(w)), @as(f64, @floatFromInt(box.h)) / @as(f64, @floatFromInt(h))));
        gdk_pixbuf_loader_set_size(loader, @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(w)) * scale)))), @max(1, @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(h)) * scale)))));
    }
}
extern fn gdk_pixbuf_apply_embedded_orientation(*Pixbuf) ?*Pixbuf;
extern fn gdk_pixbuf_get_width(*Pixbuf) c_int;
extern fn gdk_pixbuf_get_height(*Pixbuf) c_int;
extern fn gdk_pixbuf_get_rowstride(*Pixbuf) c_int;
extern fn gdk_pixbuf_get_n_channels(*Pixbuf) c_int;
extern fn gdk_pixbuf_get_pixels(*Pixbuf) [*]const u8;
extern fn g_object_unref(*anyopaque) void;
extern fn g_error_free(*GError) void;

// The native decoder intentionally handles only plain RGB/RGBA PNG pixels.
// Let GdkPixbuf honor color-key transparency and EXIF orientation as it does
// for the filmstrip, so preview and saved pixels agree.
fn plainPng(bytes: []const u8) bool {
    if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return false;
    var offset: usize = 8;
    while (bytes.len - offset >= 12) {
        const length: usize = std.mem.readInt(u32, bytes[offset..][0..4], .big);
        if (length > bytes.len - offset - 12) return false;
        const kind = bytes[offset + 4 ..][0..4];
        if (std.mem.eql(u8, kind, "tRNS") or std.mem.eql(u8, kind, "eXIf")) return false;
        if (std.mem.eql(u8, kind, "IEND")) return true;
        offset += length + 12;
    }
    return false;
}

/// Decodes the regular file open at `fd`, `stat_size` bytes long.
pub fn load(fd: c_int, stat_size: usize, options: decode.Options) !Image {
    const file_size = stat_size;
    const map = c.mmap(null, file_size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (map == c.MAP_FAILED) return error.UnsupportedImage;
    defer _ = c.munmap(map, file_size);
    const data: [*]const u8 = @ptrCast(map);
    const bytes = data[0..file_size];

    // Try fast native Zig decoder for PNG truecolor images
    if (options.box == null and plainPng(bytes)) {
        if (png.decode(a, bytes)) |pimg| {
            return .{
                .pixels = pimg.pixels,
                .w = pimg.width,
                .h = pimg.height,
            };
        } else |err| {
            if (err == error.ImageTooLarge) return error.ImageTooLarge;
            // Fall back to GdkPixbuf for palette or interlaced PNG
        }
    }

    const loader = gdk_pixbuf_loader_new();
    defer g_object_unref(loader);
    var closed = false;
    defer if (!closed) {
        _ = gdk_pixbuf_loader_close(loader, null);
    };
    const jpeg = bytes.len > 2 and bytes[0] == 0xff and bytes[1] == 0xd8;
    var state = SizeState{ .box = options.box, .limit = if (jpeg) options.max_pixels_jpeg else options.max_pixels };
    _ = g_signal_connect_data(loader, "size-prepared", sizePrepared, &state, null, 0);
    var err: ?*GError = null;
    defer if (err) |failure| g_error_free(failure);

    const head_len = @min(bytes.len, 4096);
    var ok = gdk_pixbuf_loader_write(loader, bytes.ptr, head_len, &err);
    if (state.too_large) return error.ImageTooLarge;
    if (ok == 0) return error.UnsupportedImage;

    if (bytes.len > head_len) {
        ok = gdk_pixbuf_loader_write(loader, bytes.ptr + head_len, bytes.len - head_len, &err);
        if (state.too_large) return error.ImageTooLarge;
        if (ok == 0) return error.UnsupportedImage;
    }

    closed = true;
    const close_ok = gdk_pixbuf_loader_close(loader, &err);
    if (state.too_large) return error.ImageTooLarge;
    if (close_ok == 0) return error.UnsupportedImage;
    const raw = gdk_pixbuf_loader_get_pixbuf(loader) orelse return error.UnsupportedImage;
    if (options.meta) |meta| {
        meta.* = .{ .src_w = state.src_w, .src_h = state.src_h };
    }
    const pixbuf = gdk_pixbuf_apply_embedded_orientation(raw) orelse return error.DecodeFailed;
    defer g_object_unref(pixbuf);
    const w = gdk_pixbuf_get_width(pixbuf);
    const h = gdk_pixbuf_get_height(pixbuf);
    const stride = gdk_pixbuf_get_rowstride(pixbuf);
    const channels = gdk_pixbuf_get_n_channels(pixbuf);
    if (w <= 0 or h <= 0 or w > 32768 or h > 32768 or @as(i64, w) * h > 32 * 1024 * 1024 or (channels != 3 and channels != 4) or stride < w * channels) return error.InvalidImage;
    const pixels = try a.alloc(u32, @intCast(@as(i64, w) * h));
    const raw_pixels = gdk_pixbuf_get_pixels(pixbuf);
    const w_usize: usize = @intCast(w);
    const h_usize: usize = @intCast(h);
    const stride_usize: usize = @intCast(stride);

    if (channels == 3) {
        for (0..h_usize) |y| {
            const row = raw_pixels + y * stride_usize;
            const dest = pixels[y * w_usize ..][0..w_usize];
            var off: usize = 0;
            for (dest) |*pixel| {
                const r: u32 = row[off];
                const g: u32 = row[off + 1];
                const b: u32 = row[off + 2];
                pixel.* = 0xff00_0000 | (r << 16) | (g << 8) | b;
                off += 3;
            }
        }
    } else {
        for (0..h_usize) |y| {
            const row = raw_pixels + y * stride_usize;
            const dest = pixels[y * w_usize ..][0..w_usize];
            var off: usize = 0;
            for (dest) |*pixel| {
                const alpha: u32 = row[off + 3];
                if (alpha == 255) {
                    const r: u32 = row[off];
                    const g: u32 = row[off + 1];
                    const b: u32 = row[off + 2];
                    pixel.* = 0xff00_0000 | (r << 16) | (g << 8) | b;
                } else if (alpha == 0) {
                    pixel.* = 0;
                } else {
                    const r: u32 = (@as(u32, row[off]) * alpha + 127) / 255;
                    const g: u32 = (@as(u32, row[off + 1]) * alpha + 127) / 255;
                    const b: u32 = (@as(u32, row[off + 2]) * alpha + 127) / 255;
                    pixel.* = (alpha << 24) | (r << 16) | (g << 8) | b;
                }
                off += 4;
            }
        }
    }
    return .{ .pixels = pixels, .w = w, .h = h };
}
