//! Deadline-owned native on-screen feedback. Uses the production OSD painter
//! and only confirmed hardware state, never estimates a requested level.
const std = @import("std");
const ui = @import("ui");
const painter = @import("../osd_paint.zig");
const audio = @import("../volume_snapshot.zig");
const Box = @import("native.zig").Box;
const Osd = @This();

const hold_ms = 1100;
const fade_ms = 180;
state: ?painter.State = null,
until: i64 = 0,
box: Box = .{},
factor: f32 = 1,
opacity: u8 = 255,
dirty: bool = false,

pub fn show(self: *Osd, state: painter.State, now: i64) void {
    self.state = state;
    self.until = now + hold_ms;
    self.dirty = true;
}

pub fn cancel(self: *Osd) void {
    if (self.state == null) return;
    self.state = null;
    self.dirty = true;
}

pub fn audioState(snapshot: *const audio.Snapshot, microphone: bool) ?painter.State {
    if (!snapshot.connected) return null;
    const devices = if (microphone) snapshot.inputs() else snapshot.outputs();
    const device = devices[audio.defaultDevice(devices) orelse return null];
    return .{ .kind = if (microphone) .microphone else .volume, .level = device.volume, .active = device.muted };
}

pub fn refreshAudio(self: *Osd, snapshot: *const audio.Snapshot) void {
    const current = self.state orelse return;
    if (current.kind != .volume and current.kind != .microphone) return;
    const next = audioState(snapshot, current.kind == .microphone) orelse return self.cancel();
    if (!std.meta.eql(current, next)) {
        self.state = next;
        self.dirty = true;
    }
}

pub fn step(self: *Osd, room: Box, now: i64, delay: *c_int) bool {
    const previous = self.box;
    const previous_opacity = self.opacity;
    if (self.state != null and now >= self.until + fade_ms) self.cancel();
    self.box = .{};
    if (self.state) |state| {
        if (room.width > 0 and room.height > 0) {
            const w: f32 = @floatFromInt(painter.width(state.kind));
            const h: f32 = @floatFromInt(painter.height(state.kind));
            self.factor = @min(1, @min(@as(f32, @floatFromInt(room.width)) / w, @as(f32, @floatFromInt(room.height)) / h));
            const width: i32 = @max(1, @as(i32, @intFromFloat(@round(w * self.factor))));
            const height: i32 = @max(1, @as(i32, @intFromFloat(@round(h * self.factor))));
            self.box = .{
                .x = room.x + @divTrunc(room.width - width, 2),
                .y = room.y + @max(0, room.height - height - 20),
                .width = width,
                .height = height,
            };
        }
        self.opacity = if (now < self.until) 255 else @intCast(@divTrunc(@max(0, self.until + fade_ms - now) * 255, fade_ms));
        const wait: c_int = if (now < self.until) @intCast(@max(1, self.until - now)) else @intCast(@min(16, @max(1, self.until + fade_ms - now)));
        delay.* = if (delay.* == 0) wait else @min(delay.*, wait);
    }
    const changed = self.dirty or !std.meta.eql(previous, self.box) or self.opacity != previous_opacity;
    self.dirty = false;
    return changed;
}

pub fn paint(self: *Osd, ptr: [*c]u32) bool {
    const state = self.state orelse return false;
    if (self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    painter.paint(&renderer, state);
    if (self.opacity != 255) {
        const alpha: u32 = self.opacity;
        for (pixels) |*pixel| {
            // The surface is premultiplied: scale every channel together.
            const value = pixel.*;
            pixel.* = 0;
            inline for (.{ 0, 8, 16, 24 }) |shift| {
                pixel.* |= (((value >> shift) & 255) * alpha + 127) / 255 << shift;
            }
        }
    }
    return true;
}

test "native OSD paints confirmed feedback, expires and has no idle timer" {
    var osd: Osd = .{};
    const room = Box{ .width = 800, .height = 600 };
    var delay: c_int = 0;
    try std.testing.expect(!osd.step(room, 0, &delay));
    try std.testing.expectEqual(@as(c_int, 0), delay);
    var snapshot: audio.Snapshot = .{};
    try std.testing.expect(audioState(&snapshot, false) == null);
    snapshot.connected = true;
    snapshot.sink_count = 1;
    snapshot.sinks[0] = .{ .index = 1, .key = .{}, .description = .{}, .volume = 0.5, .muted = false, .is_default = true };
    osd.show(audioState(&snapshot, false).?, 100);
    try std.testing.expect(osd.step(room, 100, &delay));
    try std.testing.expectEqual(@as(c_int, hold_ms), delay);
    const pixels = try std.testing.allocator.alloc(u32, @intCast(osd.box.width * osd.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(osd.paint(pixels.ptr));
    const center = pixels[pixels.len / 2 + @as(usize, @intCast(@divTrunc(osd.box.width, 2)))];
    try std.testing.expect(center != 0);
    snapshot.sinks[0].volume = 0.8;
    osd.refreshAudio(&snapshot);
    try std.testing.expectEqual(@as(f32, 0.8), osd.state.?.level);
    delay = 0;
    try std.testing.expect(osd.step(room, 1200 + 90, &delay));
    try std.testing.expect(osd.opacity > 0 and osd.opacity < 255);
    try std.testing.expect(delay <= 16);
    delay = 0;
    try std.testing.expect(osd.step(room, 1200 + fade_ms, &delay));
    try std.testing.expectEqual(@as(c_int, 0), delay);
    try std.testing.expect(osd.state == null and osd.box.width == 0);
    try std.testing.expect(!osd.step(room, 2000, &delay));
}
