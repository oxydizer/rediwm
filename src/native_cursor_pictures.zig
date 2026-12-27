//! Theme images for the shapes that clients ask for, each at the scale of the
//! output that shows it. The host owns the theme and its pixels.
const std = @import("std");
const c = @import("native_scene");
const alloc = std.heap.c_allocator;
const Self = @This();
const Box = c.struct_rediwm_snap;
const default_shape = c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT;

const Key = struct { shape: u32, scale: u32 };
/// Misses are kept too, so a theme's gaps are not searched at every frame.
known: std.AutoHashMapUnmanaged(Key, ?Picture) = .empty,

pub const Picture = struct {
    image: *c.pixman_image_t,
    source: c.struct_cursor_picture,

    fn pixels(self: *const Picture, length: c_int) i32 {
        return @intFromFloat(@round(@as(f64, @floatFromInt(length)) * self.source.density));
    }

    /// Relative to `area`, which `density` stretches to an output's pixels.
    /// The size never depends on the position, so moving uploads nothing new.
    pub fn place(self: *const Picture, revision: u64, seat: *const c.struct_seat, area: Box, density: ?Box) c.struct_direct_cursor {
        const span = density orelse area;
        if (area.width <= 0 or area.height <= 0) return .{};
        const box: Box = .{
            .x = anchor(seat.x, area.x, area.width, span.width) - self.pixels(self.source.hotspot_x),
            .y = anchor(seat.y, area.y, area.height, span.height) - self.pixels(self.source.hotspot_y),
            .width = @max(1, self.pixels(self.source.width)),
            .height = @max(1, self.pixels(self.source.height)),
        };
        if (box.x >= span.width or box.y >= span.height or box.x <= -box.width or box.y <= -box.height) return .{};
        return .{
            .image = self.image,
            .stamp = .{ .position = box, .revision = revision },
            .source = .{ .width = self.source.width, .height = self.source.height },
        };
    }

    fn anchor(at: c.wl_fixed_t, origin: i32, length: i32, span: i32) i32 {
        const offset: f64 = @floatFromInt(@as(i64, c.wl_fixed_to_int(at)) - origin);
        return c.rediwm_node_coordinate(@intFromFloat(@round(offset * @as(f64, @floatFromInt(span)) / @as(f64, @floatFromInt(length)))));
    }
};

/// The theme's image, its arrow if it lacks the shape, or null without either.
pub fn get(self: *Self, host: ?*const c.struct_desktop_host, shape: u32, scale: u32) ?Picture {
    const load = (host orelse return null).cursor_shape orelse return null;
    const slot = self.known.getOrPut(alloc, .{ .shape = shape, .scale = scale }) catch return null;
    if (!slot.found_existing) slot.value_ptr.* = open(host.?, load, shape, scale);
    if (slot.value_ptr.*) |picture| return picture;
    return if (shape == default_shape) null else self.get(host, default_shape, scale);
}

fn open(host: *const c.struct_desktop_host, load: anytype, shape: u32, scale: u32) ?Picture {
    var source: c.struct_cursor_picture = .{};
    if (!load(host.context, shape, scale, &source)) return null;
    const image = c.pixman_image_create_bits(c.PIXMAN_a8r8g8b8, source.width, source.height, @constCast(source.pixels), source.width * 4) orelse return null;
    // Only when a theme lacks the exact size. Cropped images reach their edges,
    // which must not fade into nothing.
    _ = c.pixman_image_set_filter(image, c.PIXMAN_FILTER_BILINEAR, null, 0);
    c.pixman_image_set_repeat(image, c.PIXMAN_REPEAT_PAD);
    return .{ .image = image, .source = source };
}

/// Before the host frees the theme.
pub fn clear(self: *Self) void {
    var pictures = self.known.valueIterator();
    while (pictures.next()) |picture| if (picture.*) |loaded| {
        _ = c.pixman_image_unref(loaded.image);
    };
    self.known.clearAndFree(alloc);
}
