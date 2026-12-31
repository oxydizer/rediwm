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

fn themeOptions(self: *Host) Theme.Options {
    var wanted = Theme.Options.environment();
    const cursor = loaded(self);
    wanted.name = cursor.name;
    wanted.size = cursor.size;
    return wanted;
}

/// At the configured size, for outputs without scaling.
pub fn base(self: *Host) ?*Theme {
    if (self.cursor_theme == null) self.cursor_theme = Theme.init(a, themeOptions(self)) catch return null;
    return &self.cursor_theme.?;
}

fn at(self: *Host, scale: u32) ?*Theme {
    if (scale == unit) return base(self);
    for (self.cursor_scaled.items) |*known| if (known.scale == scale) return &known.theme;
    if (self.cursor_scaled.items.len == max_scales) return base(self);
    self.cursor_scaled.ensureUnusedCapacity(a, 1) catch return null;
    var wanted = themeOptions(self);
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

const session = @import("native_session.zig");
const log = std.log.scoped(.cursor);

const Args = @FieldType(@import("ipc/protocol.zig").Action, "set_cursor_theme");

/// Saved selection, or the live request when one is installed.
pub fn loaded(self: *const Host) session.CursorSelection {
    if (self.cursor_request) |name| return session.cursorChoice(self.env, name, self.cursor_request_size);
    return session.cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null);
}

/// Name and size `get_input_state` reports. A live request keeps the caller's
/// string, including `default`, rather than the inherited directory.
pub fn shown(self: *const Host) session.CursorSelection {
    if (self.cursor_request) |name| return .{ .name = name, .size = self.cursor_request_size };
    return session.cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null);
}

/// Classic's manager name fits a 128-byte buffer, including the sentinel.
fn acceptableName(name: []const u8) bool {
    if (name.len == 0 or name.len > 127) return false;
    if (std.mem.indexOfAny(u8, name, "/\x00") != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

const Prepared = struct {
    theme: ui.xcursor.Theme,
    width: u32,
    height: u32,
    hotspot_x: u32,
    hotspot_y: u32,
    pixel: u32,
};

fn prepare(self: *Host, name: []const u8, size: u32) !Prepared {
    var options = ui.xcursor.Theme.Options.environment();
    const resolved = session.cursorChoice(self.env, name, size);
    options.name = resolved.name;
    options.size = size;
    // A missing/broken explicit theme must not silently publish the implicit
    // system default as if the requested theme loaded. Explicit Inherits
    // entries are still followed by the normal loader.
    options.include_default_fallback = false;
    var theme = ui.xcursor.Theme.init(a, options) catch return error.OutOfMemory;
    errdefer theme.deinit();
    const cursor = theme.get("default") orelse return error.CursorThemeNotLoaded;
    if (cursor.frames.len == 0) return error.CursorThemeNotLoaded;
    const frame = cursor.frames[0];
    if (frame.pixels.len == 0) return error.CursorThemeNotLoaded;
    return .{
        .theme = theme,
        .width = frame.width,
        .height = frame.height,
        .hotspot_x = frame.hotspot_x,
        .hotspot_y = frame.hotspot_y,
        .pixel = frame.pixels[0],
    };
}

fn restore(self: *Host, had_theme: bool, previous: ?[]u8, previous_size: u32, was_pending: bool) void {
    if (self.cursor_theme) |*theme| theme.deinit();
    self.cursor_theme = if (had_theme) self.config_reload.retired_cursors.pop() else null;
    if (self.cursor_request) |name| a.free(name);
    self.cursor_request = previous;
    self.cursor_request_size = previous_size;
    self.keyboard_refresh_pending = was_pending;
}

/// Apply `args` to the running cursor. The config file is not written.
/// Hyprcursor ids are refused: this desktop has no Hyprcursor loader.
/// A refused load, an unusable name, or a seat that cannot refresh leaves
/// the previous theme installed.
pub fn apply(self: *Host, args: Args) !void {
    if (args.hyprcursor) |id| if (id.len != 0) return error.Unsupported;
    const current = shown(self);
    const size = args.size orelse current.size;
    if (size < 1 or size > 256) return error.InvalidRequest;
    if (!acceptableName(args.xcursor)) return error.CursorThemeNotLoaded;
    if (!args.force and self.cursor_theme != null and size == current.size and std.mem.eql(u8, args.xcursor, current.name)) return;
    const scene: *@import("native_scene").struct_server = @ptrCast(@alignCast(self.server));
    if (!self.managed_seat or !native.desktop_hardware_active(self.server) or scene.direct_input_owner == null or scene.refresh_keyboard == null) return error.Unavailable;

    var prepared = try prepare(self, args.xcursor, size);
    const request = a.dupe(u8, args.xcursor) catch {
        prepared.theme.deinit();
        return error.OutOfMemory;
    };
    // Preserve all output scales until the seat accepts the new theme.
    self.config_reload.retired_cursors.ensureUnusedCapacity(a, 1 + self.cursor_scaled.items.len) catch {
        prepared.theme.deinit();
        a.free(request);
        return error.OutOfMemory;
    };
    const scaled = self.cursor_scaled;
    self.cursor_scaled = .empty;
    const had_theme = self.cursor_theme != null;
    if (had_theme) {
        self.config_reload.retired_cursors.appendAssumeCapacity(self.cursor_theme.?);
        self.cursor_theme = null;
    }
    const previous = self.cursor_request;
    const previous_size = self.cursor_request_size;
    const was_pending = self.keyboard_refresh_pending;
    self.cursor_theme = prepared.theme;
    self.cursor_request = request;
    self.cursor_request_size = size;
    self.keyboard_refresh_pending = true;
    @import("native_config_reload.zig").refreshKeyboard(self);
    if (self.keyboard_refresh_pending) {
        for (self.cursor_scaled.items) |*known| known.theme.deinit();
        self.cursor_scaled.deinit(a);
        self.cursor_scaled = scaled;
        restore(self, had_theme, previous, previous_size, was_pending);
        return error.Busy;
    }
    for (scaled.items) |*known| known.theme.deinit();
    var old_scales = scaled;
    old_scales.deinit(a);
    if (previous) |name| a.free(name);
    if (self.preferences != null) @import("native_config_reload.zig").updateChildEnv(self) catch |err|
        log.warn("launch environment: {t}", .{err});
    native.desktop_repaint(self.server);
    log.info("loaded cursor theme '{s}' size {d} image {d}x{d} hotspot {d},{d} pixel {x:0>8}", .{
        args.xcursor, self.cursor_theme.?.size, prepared.width, prepared.height, prepared.hotspot_x, prepared.hotspot_y, prepared.pixel,
    });
}

test "native cursor theme names match the loader's limits" {
    try std.testing.expect(acceptableName("default"));
    try std.testing.expect(acceptableName("phinger-cursors-dark"));
    try std.testing.expect(!acceptableName(""));
    const too_long: [128]u8 = @splat('z');
    try std.testing.expect(!acceptableName(&too_long));
    try std.testing.expect(!acceptableName("a/b"));
    try std.testing.expect(!acceptableName("."));
    try std.testing.expect(!acceptableName(".."));
}
