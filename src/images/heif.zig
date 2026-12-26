//! HEIC and AVIF through libheif, which is optional: it is opened when such a
//! file comes, before the sandbox closes and before any of the file is parsed.
//! Without it these files are unsupported. Hand-declared from libheif's stable C
//! interface (1.12 and later).
const std = @import("std");
const wire = @import("svg_protocol.zig");
const Whole = @import("photo.zig").Whole;

const Failure = extern struct { code: c_int, subcode: c_int, message: ?[*:0]const u8 };
const Context = opaque {};
const Handle = opaque {};
const Bitmap = opaque {};
/// The part of `heif_decoding_options` that every version starts with.
const DecodingOptions = extern struct {
    version: u8,
    ignore_transformations: u8,
    start_progress: ?*anyopaque,
    on_progress: ?*anyopaque,
    end_progress: ?*anyopaque,
    progress_user_data: ?*anyopaque,
    convert_hdr_to_8bit: u8,
};
const colorspace_rgb = 1;
const chroma_interleaved_rgba = 11;
const channel_interleaved = 10;

pub const Library = struct {
    heif_context_alloc: *const fn () callconv(.c) ?*Context,
    heif_context_free: *const fn (*Context) callconv(.c) void,
    heif_context_read_from_memory_without_copy: *const fn (*Context, [*]const u8, usize, ?*anyopaque) callconv(.c) Failure,
    heif_context_get_primary_image_handle: *const fn (*Context, *?*Handle) callconv(.c) Failure,
    heif_image_handle_get_width: *const fn (*Handle) callconv(.c) c_int,
    heif_image_handle_get_height: *const fn (*Handle) callconv(.c) c_int,
    heif_image_handle_get_number_of_thumbnails: *const fn (*Handle) callconv(.c) c_int,
    heif_image_handle_get_list_of_thumbnail_IDs: *const fn (*Handle, [*]u32, c_int) callconv(.c) c_int,
    heif_image_handle_get_thumbnail: *const fn (*Handle, u32, *?*Handle) callconv(.c) Failure,
    heif_image_handle_get_raw_color_profile_size: *const fn (*Handle) callconv(.c) usize,
    heif_image_handle_get_raw_color_profile: *const fn (*Handle, [*]u8) callconv(.c) Failure,
    heif_image_handle_is_premultiplied_alpha: *const fn (*Handle) callconv(.c) c_int,
    heif_image_handle_release: *const fn (*Handle) callconv(.c) void,
    heif_decoding_options_alloc: *const fn () callconv(.c) ?*DecodingOptions,
    heif_decoding_options_free: *const fn (*DecodingOptions) callconv(.c) void,
    heif_decode_image: *const fn (*Handle, *?*Bitmap, c_int, c_int, ?*DecodingOptions) callconv(.c) Failure,
    heif_image_get_width: *const fn (*Bitmap, c_int) callconv(.c) c_int,
    heif_image_get_height: *const fn (*Bitmap, c_int) callconv(.c) c_int,
    heif_image_get_plane_readonly: *const fn (*Bitmap, c_int, *c_int) callconv(.c) ?[*]const u8,
    heif_image_release: *const fn (*Bitmap) callconv(.c) void,
    /// Newer than the rest. Tiles then decode one after another.
    set_threads: ?*const fn (*Context, c_int) callconv(.c) void,

    /// Loads libheif and its decoder plugins. Never closed: the worker exits.
    pub fn open() ?Library {
        var library = std.DynLib.open("libheif.so.1") catch return null;
        var self: Library = undefined;
        inline for (comptime std.meta.fieldNames(Library)) |name| {
            if (comptime std.mem.eql(u8, name, "set_threads")) continue;
            @field(self, name) = library.lookup(@FieldType(Library, name), name) orelse return null;
        }
        self.set_threads = library.lookup(*const fn (*Context, c_int) callconv(.c) void, "heif_context_set_max_decoding_threads");
        if (library.lookup(*const fn (?*anyopaque) callconv(.c) Failure, "heif_init")) |init| _ = init(null);
        return self;
    }

    /// The main picture, upright: libheif applies the file's own rotation, and
    /// by the standard the EXIF one then does not count. `source` receives its
    /// size; the raster is smaller when the file has a preview that is enough.
    pub fn load(self: *const Library, a: std.mem.Allocator, bytes: []const u8, box: ?wire.Size, limit: usize, source: *wire.Size) !Whole {
        const context = self.heif_context_alloc() orelse return error.OutOfMemory;
        defer self.heif_context_free(context);
        if (self.set_threads) |set| set(context, 0);
        try check(self.heif_context_read_from_memory_without_copy(context, bytes.ptr, bytes.len, null));
        var primary: ?*Handle = null;
        try check(self.heif_context_get_primary_image_handle(context, &primary));
        const main = primary orelse return error.InvalidImage;
        defer self.heif_image_handle_release(main);
        source.* = try self.handleSize(main);
        if (source.area() > limit) return error.ImageTooLarge;

        const small = if (box) |bounds| self.preview(main, source.*, bounds) else null;
        defer if (small) |handle| self.heif_image_handle_release(handle);
        if (small) |handle| {
            // A preview that does not decode is no reason to show nothing.
            if (self.decode(a, handle, main)) |whole| return whole else |_| {}
        }
        // Reduced afterwards, so the whole raster has to fit in memory.
        return self.decode(a, main, main);
    }

    /// A phone stores a small copy; decoding it takes a fraction of the time.
    fn preview(self: *const Library, main: *Handle, source: wire.Size, box: wire.Size) ?*Handle {
        const wanted = wire.fit(source, box);
        var ids: [8]u32 = undefined;
        const count = self.heif_image_handle_get_list_of_thumbnail_IDs(main, &ids, ids.len);
        if (count <= 0) return null;
        for (ids[0..@min(ids.len, @as(usize, @intCast(count)))]) |id| {
            var found: ?*Handle = null;
            if (self.heif_image_handle_get_thumbnail(main, id, &found).code != 0) continue;
            const handle = found orelse continue;
            if (self.handleSize(handle)) |size| {
                // Large enough, and the same shape within a pixel of rounding.
                const across: i64 = @intCast(@as(u64, size.width) * source.height);
                const down: i64 = @intCast(@as(u64, size.height) * source.width);
                if (size.width >= wanted.width and size.height >= wanted.height and size.area() <= source.area() and
                    @abs(across - down) <= 2 * @max(source.width, source.height)) return handle;
            } else |_| {}
            self.heif_image_handle_release(handle);
        }
        return null;
    }

    fn handleSize(self: *const Library, handle: *Handle) !wire.Size {
        const w = self.heif_image_handle_get_width(handle);
        const h = self.heif_image_handle_get_height(handle);
        if (w <= 0 or h <= 0) return error.InvalidImage;
        if (w > wire.max_edge or h > wire.max_edge) return error.ImageTooLarge;
        return .{ .width = @intCast(w), .height = @intCast(h) };
    }

    /// `described` carries the profile: a preview may leave its own out.
    fn decode(self: *const Library, a: std.mem.Allocator, handle: *Handle, described: *Handle) !Whole {
        const options = self.heif_decoding_options_alloc() orelse return error.OutOfMemory;
        defer self.heif_decoding_options_free(options);
        if (options.version >= 2) options.convert_hdr_to_8bit = 1;
        var decoded: ?*Bitmap = null;
        try check(self.heif_decode_image(handle, &decoded, colorspace_rgb, chroma_interleaved_rgba, options));
        const bitmap = decoded orelse return error.InvalidImage;
        defer self.heif_image_release(bitmap);
        const width = self.heif_image_get_width(bitmap, channel_interleaved);
        const height = self.heif_image_get_height(bitmap, channel_interleaved);
        var stride: c_int = 0;
        const plane = self.heif_image_get_plane_readonly(bitmap, channel_interleaved, &stride) orelse return error.InvalidImage;
        if (width <= 0 or height <= 0 or width > wire.max_edge or height > wire.max_edge or stride < width * 4) return error.InvalidImage;
        const w: usize = @intCast(width);
        const h: usize = @intCast(height);
        const ready = self.heif_image_handle_is_premultiplied_alpha(handle) != 0;

        const pixels = try a.alloc(u32, w * h);
        errdefer a.free(pixels);
        for (0..h) |y| {
            const row = plane[y * @as(usize, @intCast(stride)) ..][0 .. w * 4];
            for (pixels[y * w ..][0..w], 0..) |*pixel, x| {
                const rgba = row[x * 4 ..][0..4];
                const value = @as(u32, rgba[3]) << 24 | @as(u32, rgba[0]) << 16 | @as(u32, rgba[1]) << 8 | rgba[2];
                pixel.* = if (ready) clampToAlpha(value) else @import("bmp.zig").premultiply(value);
            }
        }
        var whole: Whole = .{ .pixels = pixels, .w = w, .h = h };
        const profile_len = self.heif_image_handle_get_raw_color_profile_size(described);
        if (profile_len > 0 and profile_len <= 4 << 20) {
            const profile = try a.alloc(u8, profile_len);
            if (self.heif_image_handle_get_raw_color_profile(described, profile.ptr).code == 0) whole.icc = profile else a.free(profile);
        }
        return whole;
    }
};

fn clampToAlpha(pixel: u32) u32 {
    const alpha = pixel >> 24;
    return alpha << 24 | @min((pixel >> 16) & 0xff, alpha) << 16 | @min((pixel >> 8) & 0xff, alpha) << 8 | @min(pixel & 0xff, alpha);
}

fn check(failure: Failure) !void {
    return switch (failure.code) {
        0 => {},
        3, 4 => error.UnsupportedFormat, // Unsupported file type, unsupported feature.
        6 => error.ImageTooLarge, // Out of memory, or over libheif's own limits.
        else => error.InvalidImage,
    };
}
