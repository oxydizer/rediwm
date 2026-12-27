//! The session's cursor theme for `native_cursor_pictures.zig`: one shape at
//! one output scale. Animated cursors show their first frame.
const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const wp = @import("app_kit").wayland.server.wp;
const Host = @import("native_desktop.zig").Host;
const Theme = ui.xcursor.Theme;
const a = std.heap.c_allocator;
const unit: u32 = native.CURSOR_SCALE_UNIT;

/// Larger than any theme needs; scales come and go while one is chosen.
const max_scales = 8;
pub const Scaled = struct { scale: u32, theme: Theme };

fn options(self: *Host) Theme.Options {
    var wanted = Theme.Options.environment();
    const cursor = @import("native_session.zig").cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null);
    wanted.name = cursor.name;
    wanted.size = cursor.size;
    return wanted;
}

/// At the configured size, for outputs without scaling.
pub fn base(self: *Host) ?*Theme {
    if (self.cursor_theme == null) self.cursor_theme = Theme.init(a, options(self)) catch return null;
    return &self.cursor_theme.?;
}

fn at(self: *Host, scale: u32) ?*Theme {
    if (scale == unit) return base(self);
    for (self.cursor_scaled.items) |*known| if (known.scale == scale) return &known.theme;
    if (self.cursor_scaled.items.len == max_scales) return base(self);
    self.cursor_scaled.ensureUnusedCapacity(a, 1) catch return null;
    var wanted = options(self);
    wanted.size = @intCast((@as(u64, wanted.size) * scale + unit / 2) / unit);
    const theme = Theme.init(a, wanted) catch return null;
    self.cursor_scaled.appendAssumeCapacity(.{ .scale = scale, .theme = theme });
    return &self.cursor_scaled.items[self.cursor_scaled.items.len - 1].theme;
}

pub fn shape(context: ?*anyopaque, value: u32, scale: u32, result: [*c]native.struct_cursor_picture) callconv(.c) bool {
    const self = Host.from(context);
    const tag = std.enums.fromInt(wp.CursorShapeDeviceV1.Shape, value) orelse return false;
    var buffer: [32]u8 = undefined;
    const text = @tagName(tag);
    if (text.len > buffer.len) return false;
    const name = buffer[0..text.len];
    _ = std.mem.replace(u8, text, "_", "-", name);
    const plain = (base(self) orelse return false).get(name) orelse return false;
    const cursor = (at(self, scale) orelse return false).get(name) orelse plain;
    const frame = cursor.frames[0];
    // A theme may lack the exact size, or have it for one scale only.
    const ratio = @as(f64, @floatFromInt(plain.nominal)) / @as(f64, @floatFromInt(cursor.nominal));
    result.* = .{
        .pixels = frame.pixels.ptr,
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .hotspot_x = @intCast(frame.hotspot_x),
        .hotspot_y = @intCast(frame.hotspot_y),
        .density = ratio * @as(f64, @floatFromInt(scale)) / unit,
    };
    return true;
}

/// Hands the themes over to be freed once nothing draws from them.
pub fn retire(self: *Host, retired: *std.ArrayList(Theme)) !void {
    try retired.ensureUnusedCapacity(a, 1 + self.cursor_scaled.items.len);
    if (self.cursor_theme) |theme| retired.appendAssumeCapacity(theme);
    self.cursor_theme = null;
    for (self.cursor_scaled.items) |known| retired.appendAssumeCapacity(known.theme);
    self.cursor_scaled.clearRetainingCapacity();
}

pub fn deinit(self: *Host) void {
    if (self.cursor_theme) |*theme| theme.deinit();
    self.cursor_theme = null;
    for (self.cursor_scaled.items) |*known| known.theme.deinit();
    self.cursor_scaled.deinit(a);
}
