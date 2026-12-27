//! Output configuration, device identity and pointer preferences.

const std = @import("std");
const c = @import("c_gfx");
const native = @import("c_native");
const ui = @import("ui");
const kit = @import("app_kit");
const config = @import("config");
const wl = kit.wayland.server.wl;
const a = std.heap.c_allocator;
const Host = @import("native_desktop.zig").Host;
const from = Host.from;
const notificationChanged = Host.notificationChanged;

/// A change being tried, then the settings kept after a refused file, then
/// the file.
pub fn monitor(self: *Host, name: [*c]const u8) ?config.loader.OutputConfig {
    const outputs: []const config.loader.OutputConfig = self.output_trial orelse
        if (self.config_reload.fallback) |*kept| kept.outputs else if (self.preferences) |*prefs| prefs.outputs else return null;
    for (outputs) |output| {
        if (std.mem.eql(u8, output.name, std.mem.span(name))) return output;
    }
    return null;
}

pub fn monitorSettings(context: ?*anyopaque, name: [*c]const u8, result: [*c]native.struct_monitor_settings) callconv(.c) void {
    const output = from(context).monitor(name) orelse config.loader.OutputConfig{};
    result.* = .{
        .width = output.width orelse 0,
        .height = output.height orelse 0,
        .refresh_mhz = output.refresh_mhz orelse 0,
        .hdr_white = if (output.hdr == .on) output.sdr_white else 0,
        .primary = output.primary,
        .transform = switch (output.transform) {
            inline else => |value| @intCast(@backingInt(@field(wl.Output.Transform, @tagName(value)))),
        },
        .positioned = output.x != null or output.y != null,
        .x = output.x orelse 0,
        .y = output.y orelse 0,
        .enabled = output.enabled,
    };
}

pub fn outputScale(context: ?*anyopaque, name: [*c]const u8, width: c_int, height: c_int, width_mm: c_int, height_mm: c_int) callconv(.c) u32 {
    const output = from(context).monitor(name) orelse config.loader.OutputConfig{};
    const scale = output.scale orelse @import("output_scale.zig").calculate(width, height, width_mm, height_mm);
    return @intFromFloat(@round(std.math.clamp(scale, 1, 3) * 120));
}

pub fn inputSettings(context: ?*anyopaque, result: [*c]native.struct_input_settings) callconv(.c) bool {
    const self = from(context);
    const input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
    self.accel_profile = input.accel_profile;
    self.accel_curve = config.types.AccelCurve.init(input.accel_p1, input.accel_p2, input.accel_max_speed);
    const map = if (self.preferences) |*prefs| prefs.keyboard_keymap else null;
    const keyboard_map: *c.xkb_keymap = if (map) |loaded|
        c.xkb_keymap_ref(@ptrCast(loaded)) orelse return false
    else
        @ptrCast(config.keymap.compile(a, input) catch return false);
    if (self.cursor_theme == null) {
        var options = ui.xcursor.Theme.Options.environment();
        const cursor = @import("native_session.zig").cursorSelection(self.env, if (self.preferences) |*prefs| prefs else null);
        options.name = cursor.name;
        options.size = cursor.size;
        self.cursor_theme = ui.xcursor.Theme.init(a, options) catch null;
    }
    const arrow = if (self.cursor_theme) |*theme| theme.get("default") orelse ui.client_cursor.arrow else ui.client_cursor.arrow;
    const frame = arrow.frames[0];
    result.* = .{
        .keymap = @ptrCast(keyboard_map),
        .rate = @intCast(input.key_repeat_rate),
        .delay = @intCast(input.key_repeat_delay),
        .arrow = frame.pixels.ptr,
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .hotspot_x = @intCast(frame.hotspot_x),
        .hotspot_y = @intCast(frame.hotspot_y),
    };
    const grab_cursor = @import("grab_cursor.zig");
    comptime std.debug.assert(grab_cursor.count == native.NATIVE_GRAB_CURSOR_COUNT);
    if (self.cursor_theme) |*theme| {
        // Preload on input start/reload only, never on a cursor movement.
        for (std.meta.tags(grab_cursor.Shape)) |shape| {
            const named = theme.get(shape.name()) orelse continue;
            const raster = named.frames[0];
            result.*.grab_cursors[@backingInt(shape)] = .{
                .pixels = raster.pixels.ptr,
                .width = @intCast(raster.width),
                .height = @intCast(raster.height),
                .hotspot_x = @intCast(raster.hotspot_x),
                .hotspot_y = @intCast(raster.hotspot_y),
            };
        }
    }
    return true;
}

pub fn pointerInfo(_: ?*anyopaque, device: ?*anyopaque, result: [*c]native.struct_pointer_info) callconv(.c) void {
    result.* = std.mem.zeroes(native.struct_pointer_info);
    if (comptime @import("native_options").kms) {
        const libinput = @import("c_libinput");
        const backend = @import("libinput_identity.zig");
        const identity = @import("pointer_identity.zig");
        const handle: *libinput.libinput_device = @ptrCast(device orelse return);
        result.*.touchpad = backend.kind(handle) == .touchpad;
        const stable_id = backend.get(handle, identity.pointer_prefix) orelse return;
        const text = stable_id.text();
        if (text.len >= result.*.id.len) return;
        @memcpy(result.*.id[0..text.len], text);
    }
}

pub fn pointerSettings(context: ?*anyopaque, id: [*c]const u8, touchpad: bool, result: [*c]native.struct_pointer_settings) callconv(.c) void {
    const self = from(context);
    const input = self.pointerInput();
    const records: []const config.input_device.Record = if (self.preferences) |*prefs| prefs.input_devices else &.{};
    const effective = config.input_device.resolve(input, records, if (id == null) null else std.mem.span(id), touchpad);
    result.* = .{
        .speed = effective.pointer_speed,
        .natural_scroll = effective.natural_scroll,
        .left_handed = effective.left_handed,
        .tap = effective.tap_to_click,
        .tap_drag = effective.tap_drag,
        .click_lock = effective.click_lock,
        .tap_map = switch (effective.tap_button_map) {
            .device_default => native.DESKTOP_TAP_MAP_DEFAULT,
            .lrm => native.DESKTOP_TAP_MAP_LRM,
            .lmr => native.DESKTOP_TAP_MAP_LMR,
            .lrn => native.DESKTOP_TAP_MAP_LRN,
        },
        .tap_drag_fingers = switch (effective.tap_drag_fingers) {
            .device_default => native.DESKTOP_TAP_DRAG_DEFAULT,
            .single => native.DESKTOP_TAP_DRAG_SINGLE,
            .single_two => native.DESKTOP_TAP_DRAG_SINGLE_TWO,
            .single_two_three => native.DESKTOP_TAP_DRAG_SINGLE_TWO_THREE,
        },
        .disable_while_typing = effective.disable_while_typing,
        .strict_disable_while_typing = touchpad and input.strict_disable_while_typing,
    };
}

pub fn pointerMultiplier(context: ?*anyopaque, dx: f64, dy: f64) callconv(.c) f64 {
    const self = from(context);
    return self.accel_curve.multiplier(self.accel_profile, dx, dy);
}

pub fn touchInfo(_: ?*anyopaque, device: ?*anyopaque, result: [*c]native.struct_touch_info) callconv(.c) void {
    result.* = std.mem.zeroes(native.struct_touch_info);
    if (comptime @import("native_options").kms) {
        const libinput = @import("c_libinput");
        const backend = @import("libinput_identity.zig");
        const identity = @import("pointer_identity.zig");
        const handle: *libinput.libinput_device = @ptrCast(device orelse return);
        if (libinput.libinput_device_get_output_name(handle)) |name| {
            const text = std.mem.span(name);
            result.*.reported = text.len != 0;
            if (text.len < result.*.reported_output.len) @memcpy(result.*.reported_output[0..text.len], text);
        }
        const stable_id = backend.get(handle, identity.touch_prefix) orelse return;
        const text = stable_id.text();
        if (text.len < result.*.id.len) @memcpy(result.*.id[0..text.len], text);
    }
}

pub fn touchOutput(context: ?*anyopaque, id: [*c]const u8, name: [*c]u8, capacity: usize) callconv(.c) bool {
    const prefs = if (from(context).preferences) |*settings_config| settings_config else return false;
    const wanted = config.input_device.findOutput(prefs.input_devices, if (id == null) return false else std.mem.span(id)) orelse return false;
    // A configured name that cannot fit a DRM connector name must not
    // silently become an automatic mapping.
    if (capacity != 0) name[0] = 0;
    if (wanted.len < capacity) {
        @memcpy(name[0..wanted.len], wanted);
        name[wanted.len] = 0;
    }
    return true;
}

pub fn pointerInput(self: *Host) config.loader.InputConfig {
    var input = if (self.preferences) |*prefs| prefs.input else config.loader.InputConfig{};
    if (self.pointer_override) |saved| saved.apply(&input);
    return input;
}

pub fn settingsPointer(context: *anyopaque) @import("taskbar/native_settings.zig").PointerState {
    const self = from(context);
    return .{
        .values = @import("native_pointer_preference.zig").Snapshot.fromInput(self.pointerInput()),
        .available = self.managed_seat and native.desktop_pointer_settings_available(self.server),
        .pending = self.pointer_pref_pending,
        .applying = self.pointer_refresh_pending,
        .failed = self.pointer_pref_failed,
    };
}

pub fn setSettingsPointer(context: *anyopaque, change: @import("native_pointer_preference.zig").Change) void {
    const self = from(context);
    self.queuePointerPreference(change) catch {
        self.pointer_pref_failed = true;
        notificationChanged(self);
    };
}

pub fn queuePointerPreference(self: *Host, change: @import("native_pointer_preference.zig").Change) !void {
    if (self.pointer_pref_pending or !settingsPointer(self).available) return error.Unavailable;
    if (!change.valid()) return error.InvalidPreference;
    self.pointer_pref_failed = false;
    if (change.matches(&self.pointerInput())) return;
    const path = try config.path.resolvePath(self.env, a);
    errdefer a.free(path);
    try self.ensureCaptureDisk();
    try self.capture_disk.?.submit(@import("native_pointer_preference.zig").Task(Host), .{ .path = path, .change = change });
    self.pointer_pref_pending = true;
    notificationChanged(self);
}

pub fn pointerPreferenceSaved(self: *Host, change: @import("native_pointer_preference.zig").Change, failure: ?anyerror) void {
    self.pointer_pref_pending = false;
    self.pointer_pref_failed = failure != null;
    if (failure == null) {
        const pref = @import("native_pointer_preference.zig");
        self.pointer_override = pref.Snapshot.fromInput(self.pointerInput()).changed(change);
        if (self.preferences) |*prefs| change.apply(&prefs.input);
        self.pointer_refresh_pending = true;
    } else std.log.warn("native pointer defaults: {t}", .{failure.?});
    notificationChanged(self);
}
