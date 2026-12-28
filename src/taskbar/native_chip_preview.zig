//! Clint's live preview of a taskbar window, by Classic's rules in
//! `preview.zig`: the shared hover policy decides when, the shared frame
//! decides where. This model keeps window IDs only. The shell binds the
//! window's retained pictures inside `card`; the seat decides whether a
//! window may be shown or focused. Deadlines ride on the shell's own timer.
//!
//! Classic also grows the panel out of the chip with light. Clint has no
//! projection yet, so the panel appears and goes at once, as Classic's does
//! when that motion is off.
const std = @import("std");
const ui = @import("ui");
const native = @import("c_native");
const hover = @import("preview_hover.zig");
const frame = @import("preview_frame.zig");
const CompositorConfig = @import("config").loader.CompositorConfig;
const Bar = @import("native.zig");
const Box = Bar.Box;
const Preview = @This();

const Settings = struct {
    enabled: bool = true,
    size: @FieldType(CompositorConfig, "preview_size") = .balanced,
    opacity: f32 = 0.92,
};
const Painted = struct { id: u64, box: Box, title: ?u64 };

settings: Settings = .{},
policy: hover.Policy = .{},
/// The chip under the pointer, or zero, and whether the pointer is on the
/// preview instead. Only a change of these acts, as in Classic: a pointer
/// that rests on a clicked chip does not bring the preview back.
hovered: u64 = 0,
over: bool = false,
shown: u64 = 0,
/// When the preview goes after the pointer left; zero while it stays.
leave_at: i64 = 0,
source: [2]c_int = .{ 0, 0 },
box: Box = .{},
/// The window of a held press on the preview, focused when it ends. The seat
/// drops the release when it loses the input, so this never outlives `cancel`.
pressed: u64 = 0,
painted: ?Painted = null,

/// Clint's taskbar is on the primary display only.
fn target(id: u64) hover.Target {
    return .{ .output_id = 0, .window_id = id };
}

pub fn configure(self: *Preview, compositor: *const CompositorConfig) void {
    const next: Settings = .{
        .enabled = compositor.taskbar_previews,
        .size = compositor.preview_size,
        .opacity = frame.opacity(compositor.projection_surface_opacity),
    };
    if (!std.meta.eql(self.settings, next)) self.close();
    self.settings = next;
    self.painted = null;
}

fn usable(self: *const Preview, bar: *const Bar) bool {
    return self.settings.enabled and bar.visible and !bar.menuOpen();
}

fn chipOf(bar: *const Bar, id: u64) ?*const Bar.Chip {
    for (bar.chips.items) |*chip| if (chip.id == id) return if (chip.box.width > 0 and chip.box.height > 0) chip else null;
    return null;
}

fn sourceOf(server: *anyopaque, id: u64) ?[2]c_int {
    var size: [2]c_int = .{ 0, 0 };
    return if (native.desktop_chip_preview_source(server, id, &size[0], &size[1])) size else null;
}

pub fn contains(self: *const Preview, x: f64, y: f64) bool {
    return self.shown != 0 and self.box.contains(x, y);
}

/// `chip` is the window chip under the pointer, or zero. True when the shell
/// has to look at its deadlines or pictures again.
pub fn motion(self: *Preview, bar: *const Bar, server: *anyopaque, chip: u64, over: bool, now: i64) bool {
    if (chip == self.hovered and over == self.over) return false;
    self.hovered = chip;
    self.over = over;
    if (over) {
        self.policy.leave();
        self.leave_at = 0;
    } else if (chip == 0) {
        self.policy.leave();
        if (self.shown != 0 and self.leave_at == 0) self.leave_at = now + hover.close_delay_ms;
    } else if (!self.usable(bar) or bar.pressed != 0 or sourceOf(server, chip) == null) {
        self.close();
    } else if (self.policy.enter(target(chip), now, self.shown != 0) == .open) {
        self.show(bar, server, chip);
    }
    return true;
}

fn show(self: *Preview, bar: *const Bar, server: *anyopaque, id: u64) void {
    self.leave_at = 0;
    if (self.shown == id) return;
    self.shown = id;
    if (!self.layout(bar, server)) self.close();
}

fn layout(self: *Preview, bar: *const Bar, server: *anyopaque) bool {
    const chip = chipOf(bar, self.shown) orelse return false;
    self.source = sourceOf(server, self.shown) orelse return false;
    self.box = frame.place(Box, self.settings.size, .{ @floatFromInt(self.source[0]), @floatFromInt(self.source[1]) }, bar.icons_only, bar.outputBox(chip.box), bar.position, bar.work, bar.work, bar.output) orelse return false;
    return true;
}

/// The preview and any pending one go now, and the next hover waits again.
pub fn close(self: *Preview) void {
    self.policy.reset();
    self.hide();
}

/// Also forgets a held press: the input or the screen went to something else.
pub fn cancel(self: *Preview) void {
    self.pressed = 0;
    self.close();
}

fn hide(self: *Preview) void {
    self.shown = 0;
    self.over = false;
    self.leave_at = 0;
    self.box = .{};
}

/// After the taskbar's own step. True when the panel has to be painted,
/// moved or hidden.
pub fn step(self: *Preview, bar: *const Bar, server: *anyopaque, now: i64, delay: *c_int) bool {
    if (!self.usable(bar)) self.cancel();
    if (self.pressed != 0 and sourceOf(server, self.pressed) == null) self.pressed = 0;
    if (self.policy.expire(now)) |due| {
        if (self.hovered == due.window_id and bar.pressed == 0) self.show(bar, server, due.window_id);
    }
    if (self.policy.pending != null) wake(delay, self.policy.deadline - now);
    if (self.shown != 0) {
        if (!self.layout(bar, server)) {
            self.policy.invalidateMatching(null, self.shown);
            self.hide();
        } else if (self.leave_at != 0) {
            if (now >= self.leave_at) {
                self.policy.naturallyDismissed(target(self.shown), now);
                self.hide();
            } else wake(delay, self.leave_at - now);
        }
    }
    const wanted: ?Painted = if (self.shown == 0) null else .{ .id = self.shown, .box = self.box, .title = if (self.title(bar)) |label| std.hash.Wyhash.hash(0, label) else null };
    if (std.meta.eql(self.painted, wanted)) return false;
    self.painted = wanted;
    return true;
}

fn wake(delay: *c_int, wait: i64) void {
    const ms: c_int = @intCast(@max(1, wait));
    delay.* = if (delay.* <= 0) ms else @min(delay.*, ms);
}

fn title(self: *const Preview, bar: *const Bar) ?[]const u8 {
    if (!bar.icons_only) return null;
    return if (chipOf(bar, self.shown)) |chip| chip.title else null;
}

pub fn paint(self: *const Preview, bar: *const Bar, pixels: [*c]u32, width: i32, height: i32, scale: f32) bool {
    if (self.shown == 0 or width <= 0 or height <= 0) return false;
    const out = pixels[0..@intCast(width * height)];
    @memset(out, 0);
    var renderer = ui.paint.Renderer.init(out, width, height, scale);
    renderer.palette = ui.theme.shellPalette();
    frame.paintBody(&renderer, @floatFromInt(self.box.width), @floatFromInt(self.box.height), self.settings.opacity);
    if (self.title(bar)) |label| frame.paintTitle(&renderer, self.box.width, label);
    return true;
}

pub const Card = struct { id: u64, box: Box, stale: bool };

/// Asked at every scene pass, so nothing outlives the seat's permission.
/// `stale`: the window has another size than the panel was laid out for.
pub fn card(self: *const Preview, bar: *const Bar, server: *anyopaque) ?Card {
    if (self.shown == 0 or self.painted == null or !self.usable(bar)) return null;
    const size = sourceOf(server, self.shown) orelse return null;
    var box = frame.content(Box, self.box, bar.icons_only);
    box.x += self.box.x;
    box.y += self.box.y;
    return .{ .id = self.shown, .box = box, .stale = !std.meta.eql(size, self.source) };
}

/// True when the button was the preview's. Any press on the taskbar ends a
/// preview; one on the preview focuses its window, which never minimizes it.
pub fn button(self: *Preview, bar: *const Bar, server: *anyopaque, primary: bool, down: bool) bool {
    if (down) {
        self.pressed = 0;
        if (!self.over or self.shown == 0) {
            self.close();
            return false;
        }
        if (primary) {
            self.pressed = self.shown;
            self.close();
        }
        return true;
    }
    if (self.pressed == 0) return self.over;
    if (primary) {
        const id = self.pressed;
        self.pressed = 0;
        if (self.usable(bar)) _ = native.desktop_chip_preview_activate(server, id);
    }
    return true;
}

test "native chip preview waits, follows its chip, survives the way over and focuses without minimizing" {
    const scene = @import("native_scene");
    const t = std.testing;
    const image = scene.pixman_image_create_bits(scene.PIXMAN_x8r8g8b8, 1600, 900, null, 0) orelse return error.OutOfMemory;
    defer _ = scene.pixman_image_unref(image);
    var word: u64 align(16) = 0;
    const resource: *scene.struct_wl_resource = @ptrCast(&word);
    const host: scene.struct_desktop_host = .{};
    var seat: scene.struct_seat = .{ .active = true };
    var server: scene.struct_server = .{ .desktop_input = &host, .seat = &seat };
    seat.server = &server;
    scene.wl_list_init(&server.surfaces);
    scene.wl_list_init(&server.popups);
    var buffers: [2]scene.struct_rediwm_buffer = @splat(.{ .image = image, .dst_width = 1600, .dst_height = 900 });
    const root: *scene.struct_rediwm_scene = scene.rediwm_scene_create(null, null) orelse return error.OutOfMemory;
    defer scene.rediwm_scene_destroy(root);
    var windows: [2]scene.struct_surface = @splat(.{});
    for (&windows, &buffers, 1..) |*window, *buffer, id| {
        window.* = .{ .server = &server, .base = resource, .top = resource, .map_id = id, .workspace_id = 1 };
        window.visual.buffer = buffer;
        window.tree = scene.rediwm_tree_create(&root.tree) orelse return error.OutOfMemory;
        scene.wl_list_insert(server.surfaces.prev, &window.link);
    }
    windows[1].minimized = true;

    var bar: Bar = .{ .visible = true, .output = .{ .width = 1920, .height = 1080 }, .work = .{ .width = 1920, .height = 1040 }, .box = .{ .y = 1040, .width = 1920, .height = 40 } };
    defer bar.chips.deinit(t.allocator);
    for (0..2) |i| try bar.chips.append(t.allocator, .{ .id = i + 1, .box = .{ .x = 800 + @as(i32, @intCast(i)) * 130, .width = 120, .height = 40 }, .active = false, .minimized = i == 1, .title = "", .app_id = "" });
    const preview = &bar.chip_preview;
    var delay: c_int = 0;
    // Cold: one deadline, and moving within the chip does not extend it.
    try t.expect(preview.motion(&bar, &server, 1, false, 1000));
    try t.expect(!preview.motion(&bar, &server, 1, false, 1200));
    try t.expect(!preview.step(&bar, &server, 1200, &delay));
    try t.expectEqual(@as(c_int, 200), delay);
    delay = 0;
    try t.expect(preview.step(&bar, &server, 1400, &delay));
    try t.expect(preview.shown == 1 and delay == 0);
    const first = preview.box;
    try t.expectEqual(@as(i32, 1040 - 12), first.y + first.height);
    try t.expect(!preview.step(&bar, &server, 1500, &delay) and delay == 0);
    // Another chip, a minimized window's: at once.
    try t.expect(preview.motion(&bar, &server, 2, false, 1600));
    try t.expect(preview.step(&bar, &server, 1600, &delay));
    try t.expect(preview.shown == 2 and preview.box.x == first.x + 130);
    // Across the gap onto the preview, where it stays.
    try t.expect(preview.motion(&bar, &server, 0, false, 1700));
    try t.expect(!preview.step(&bar, &server, 1750, &delay));
    try t.expectEqual(@as(c_int, 50), delay);
    delay = 0;
    const x: f64 = @floatFromInt(preview.box.x + 5);
    const y: f64 = @floatFromInt(preview.box.y + 5);
    try t.expect(preview.contains(x, y) and preview.motion(&bar, &server, 0, true, 1760));
    try t.expect(!preview.step(&bar, &server, 9000, &delay) and preview.shown == 2 and delay == 0);
    // Away: gone after the grace, and a hover soon after opens at once.
    _ = preview.motion(&bar, &server, 0, false, 9000);
    try t.expect(preview.step(&bar, &server, 9100, &delay));
    try t.expect(preview.shown == 0 and preview.card(&bar, &server) == null);
    _ = preview.motion(&bar, &server, 1, false, 9399);
    try t.expect(preview.shown == 1);
    _ = preview.step(&bar, &server, 9399, &delay);
    const shown = preview.card(&bar, &server).?;
    try t.expect(shown.id == 1 and !shown.stale and shown.box.x == preview.box.x + 8);
    buffers[0].dst_width = 900;
    try t.expect(preview.card(&bar, &server).?.stale);
    buffers[0].dst_width = 1600;
    // A click on the chip ends it, and resting there does not bring it back.
    try t.expect(!preview.button(&bar, &server, true, true));
    delay = 0;
    try t.expect(preview.step(&bar, &server, 9400, &delay));
    try t.expect(!preview.motion(&bar, &server, 1, false, 9900));
    try t.expect(!preview.step(&bar, &server, 9900, &delay) and preview.shown == 0 and delay == 0);
    // A click on the preview ends it and brings its minimized window back.
    // The next click there is the taskbar's, press and release.
    preview.shown = 2;
    preview.over = true;
    try t.expect(preview.button(&bar, &server, true, true) and preview.shown == 0 and windows[1].minimized);
    try t.expect(preview.button(&bar, &server, true, false) and !windows[1].minimized and seat.selected == &windows[1]);
    try t.expect(!preview.button(&bar, &server, true, true) and !preview.button(&bar, &server, true, false));
    // Whoever takes the input or the screen also takes the preview.
    const Refusal = enum { menu, hidden, off, protected, popup };
    for (std.enums.values(Refusal), 0..) |refusal, i| {
        const now: i64 = 20_000 + @as(i64, @intCast(i)) * 5000;
        _ = preview.motion(&bar, &server, 0, false, now);
        _ = preview.step(&bar, &server, now + 200, &delay);
        _ = preview.motion(&bar, &server, 1, false, now + 1000);
        _ = preview.step(&bar, &server, now + 1400, &delay);
        try t.expect(preview.shown == 1);
        switch (refusal) {
            .menu => bar.window_menu.open = true,
            .hidden => bar.visible = false,
            .off => preview.settings.enabled = false,
            .protected => server.capture_suspended = true,
            .popup => seat.switcher.count = 1,
        }
        try t.expect(preview.card(&bar, &server) == null);
        try t.expect(preview.step(&bar, &server, now + 1401, &delay) and preview.shown == 0);
        bar.window_menu.open = false;
        bar.visible = true;
        preview.settings.enabled = true;
        server.capture_suspended = false;
        seat.switcher.count = 0;
    }

    // A press on the preview ends with whatever takes the input from it. The
    // seat then drops the real release, so the next click must be only itself.
    const Lost = enum { release, touch, hidden, menu, protected, closed, chord };
    var failed = false;
    for (std.enums.values(Lost)) |lost| {
        for (&windows) |*window| window.minimized = true;
        preview.shown = 1;
        preview.over = true;
        var app: @import("../desktop/app.zig").App = undefined;
        var changed = false;
        try t.expectEqual(0, bar.button(&server, 0x110, true, &app));
        const id = windows[0].map_id;
        switch (lost) {
            .release => {},
            .touch => _ = bar.motion(&server, 0, 0, false, &changed),
            .hidden => bar.visible = false,
            .menu => bar.window_menu.open = true,
            .protected => server.capture_suspended = true,
            .closed => windows[0].map_id = 0,
            .chord => _ = bar.button(&server, 0x111, true, &app),
        }
        if (lost != .release) _ = preview.step(&bar, &server, 90_000, &delay);
        bar.visible = true;
        bar.window_menu.open = false;
        server.capture_suspended = false;
        windows[0].map_id = id;
        var clicked: u64 = 0;
        if (lost == .release) {
            _ = bar.motion(&server, 940, 1050, true, &changed);
            _ = bar.button(&server, 0x110, true, &app);
            clicked = 2;
        }
        const got = bar.button(&server, 0x110, false, &app);
        if (got != clicked or !windows[0].minimized) {
            std.debug.print("{t}: clicked {d}, got {d}, old window minimized: {}\n", .{ lost, clicked, got, windows[0].minimized });
            failed = true;
        }
    }
    try t.expect(!failed);
}
