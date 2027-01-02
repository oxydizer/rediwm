//! Native host of shared battery details and confirmed PowerProfiles choices.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const i18n = @import("i18n");
const battery = @import("battery.zig");
const view = @import("../battery_view.zig");
const profiles = @import("../power_profiles.zig");
const Profile = profiles.Profile;
const Box = @import("native.zig").Box;
const placement = @import("native_popup.zig");
const Position = @import("config").types.TaskbarPosition;
const Inspection = ui.client_inspection;
const Popup = @This();
const width: f32 = 368;
const detail_height: f32 = 356;
const row_y: f32 = 366;
const row_h: f32 = 32;

open: bool = false,
box: Box = .{},
factor: f32 = 1,
tail: placement.Tail = .{},
pointer_inside: bool = false,
pointer: ?[2]f64 = null,
hover: ?Profile = null,
focused: ?Profile = null,
pressed: ?struct { profile: Profile, epoch: u64 } = null,
state: battery.State = .{},
manager: ?*profiles.Manager = null,
can_change: bool = false,
failure: ?[]const u8 = null,
epoch: u64 = 0,
rows: [3]Inspection.MenuRow = undefined,

pub fn show(self: *Popup) void {
    if (self.state.percent == null) return;
    self.open = true;
    self.failure = null;
    if (self.manager) |manager| {
        manager.refreshConnection();
        self.epoch = manager.owner_epoch;
    }
}

pub fn dismiss(self: *Popup) void {
    self.open = false;
    self.box = .{};
    self.pointer_inside = false;
    self.pointer = null;
    self.hover = null;
    self.focused = null;
    self.pressed = null;
    self.failure = null;
}

pub fn update(self: *Popup, state: battery.State) bool {
    if (std.meta.eql(self.state, state)) return false;
    self.state = state;
    if (state.percent == null) self.dismiss();
    return true;
}

pub fn changed(self: *Popup) void {
    const epoch = if (self.manager) |manager| manager.owner_epoch else 0;
    if (self.epoch != epoch) {
        self.epoch = epoch;
        self.pressed = null;
        self.failure = null;
    }
    if (self.hover) |profile| if (!self.enabled(profile)) {
        self.hover = null;
    };
    if (self.focused) |profile| if (!self.enabled(profile)) {
        self.focused = null;
    };
    if (self.pressed) |press| if (!self.enabled(press.profile)) {
        self.pressed = null;
    };
}

fn enabled(self: *const Popup, profile: Profile) bool {
    return self.can_change and if (self.manager) |manager| manager.supports(profile) else false;
}

fn height(self: *const Popup) f32 {
    if (self.manager == null) return detail_height;
    return if (self.failure == null) 474 else 514;
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: Position) void {
    const previous = self.box;
    self.box = .{};
    if (!self.open or work.width <= 0 or work.height <= 0 or anchor.width <= 0) return;
    self.tail = .on(position, 16);
    const h_logical = self.height() + self.tail.height;
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width - 24))) / width, @as(f32, @floatFromInt(@max(1, work.height - 24))) / h_logical));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(width * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(h_logical * self.factor))));
    self.box = placement.place(work, anchor, position, w, h, .halves);
    self.tail.aim(anchor, self.box, self.factor, width);
    // A press made against old geometry must not select a different row.
    if (!std.meta.eql(previous, self.box)) self.pressed = null;
    if (self.pointer) |point| _ = self.motion(point[0], point[1], true);
}

fn localRow(profile: Profile) ui.paint.ClipRect {
    return .{ .x = 20, .y = row_y + @as(f32, @floatFromInt(@backingInt(profile))) * row_h, .w = 328, .h = row_h };
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    const old_hover = self.hover;
    self.pointer = if (inside) .{ x, y } else null;
    self.pointer_inside = self.open and inside and self.box.contains(x, y);
    self.hover = null;
    if (self.pointer_inside) {
        const lx = (x - @as(f64, @floatFromInt(self.box.x))) / self.factor;
        const ly = (y - @as(f64, @floatFromInt(self.box.y))) / self.factor;
        for (std.enums.values(Profile)) |profile| {
            const row = localRow(profile);
            if (lx >= row.x and lx < row.x + row.w and ly >= row.y and ly < row.y + row.h and self.enabled(profile)) self.hover = profile;
        }
    }
    return old_hover != self.hover;
}

pub fn button(self: *Popup, down: bool) void {
    if (down) {
        if (!self.pointer_inside) return self.dismiss();
        self.pressed = if (self.hover) |profile| .{ .profile = profile, .epoch = self.epoch } else null;
        return;
    }
    const press = self.pressed orelse return;
    self.pressed = null;
    if (self.hover == press.profile and self.epoch == press.epoch and self.manager.?.owner_epoch == press.epoch) self.select(press.profile);
}

fn select(self: *Popup, profile: Profile) void {
    if (!self.enabled(profile)) return;
    self.failure = null;
    self.manager.?.select(profile);
}

fn moveFocus(self: *Popup, backward: bool) void {
    const count = @typeInfo(Profile).@"enum".field_names.len;
    var index: usize = if (self.focused) |profile| @backingInt(profile) else if (backward) 0 else count - 1;
    for (0..count) |_| {
        index = if (backward) (index + count - 1) % count else (index + 1) % count;
        const profile: Profile = @fromBackingInt(@intCast(index));
        if (self.enabled(profile)) {
            self.focused = profile;
            return;
        }
    }
    self.focused = null;
}

pub fn key(self: *Popup, sym: u32, shift: bool) void {
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Tab => self.moveFocus(shift),
        c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Up => self.moveFocus(true),
        c.XKB_KEY_Down => self.moveFocus(false),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.focused) |profile| self.select(profile),
        else => {},
    }
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    return self.paintLayer(ptr, false);
}

pub fn paintControls(self: *Popup, ptr: [*c]u32) bool {
    return self.paintLayer(ptr, true);
}

fn paintLayer(self: *Popup, ptr: [*c]u32, material: bool) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    const palette = ui.theme.shellPalette();
    renderer.palette = palette;
    const full_height = self.height() + self.tail.height;
    if (material) {
        // Classic popup_style.background replaces the entire footprint,
        // including the tail reservation. Controls keep their layout.
        @import("preview_frame.zig").paintEdge(&renderer, width, full_height, .{ 0, 0, 0, 0 });
    } else {
        self.tail.paint(&renderer, width, full_height);
    }
    view.drawDetails(&renderer, self.state, palette);
    if (self.manager) |manager| {
        renderer.fillRect(20, detail_height, 328, 1, .{ .color = palette.border });
        if (manager.isAvailable()) {
            for (std.enums.values(Profile)) |profile| {
                const row = localRow(profile);
                if (self.hover == profile or self.focused == profile) renderer.fillRect(row.x, row.y, row.w, row.h, .{ .color = palette.surface_hover, .radius = 5 });
                ui.widgets.checkbox.paint(&renderer, .{ .x = 28, .y = row.y, .w = 310, .h = row.h }, profile.label(), .{
                    .checked = manager.active == profile,
                    .focused = self.focused == profile,
                    .disabled = !self.enabled(profile),
                });
            }
        } else {
            renderer.drawText(28, 378, 310, 28, .{ .content = i18n.tr("Power profiles unavailable"), .font_size = palette.font_size, .color = palette.fg, .weight = 700 });
            renderer.drawText(28, 408, 310, 40, .{ .content = i18n.tr("No power profile service is running."), .font_size = palette.font_size - 1, .color = palette.faint });
        }
        if (self.failure) |message| renderer.drawText(28, 474, 310, 32, .{ .content = message, .font_size = palette.font_size - 1, .color = palette.faint });
    }
    return true;
}

pub fn snapshot(self: *Popup) ?Inspection.MenuState {
    if (!self.open or self.box.width <= 0) return null;
    if (self.manager == null or !self.manager.?.isAvailable()) return .{ .kind = "battery", .rows = &.{} };
    for (std.enums.values(Profile), 0..) |profile, i| {
        const row = localRow(profile);
        self.rows[i] = .{ .id = profile.wireName(), .rect = .{
            .x = @as(f32, @floatFromInt(self.box.x)) + row.x * self.factor,
            .y = @as(f32, @floatFromInt(self.box.y)) + row.y * self.factor,
            .w = row.w * self.factor,
            .h = row.h * self.factor,
        }, .enabled = self.enabled(profile) };
    }
    return .{ .kind = "battery", .rows = &self.rows };
}

test "native battery profile rows authorize stable private-bus selection only on release" {
    const t = std.testing;
    const dbus = @import("dbus");
    const wl = @import("wayland").server.wl;
    const Fixture = struct {
        fn callback(_: *anyopaque) void {}
        fn failed(_: *anyopaque, _: []const u8) void {}
        fn profile(_: *anyopaque, _: Profile) void {}
    };
    var context: u8 = 0;
    const display = try wl.Server.create();
    defer display.destroy();
    const entries = [_:null]?[*:0]const u8{"DBUS_SYSTEM_BUS_ADDRESS=unix:path=/dev/null/profile-fixture"};
    const manager = try profiles.Manager.create(.{
        .loop = display.getEventLoop(),
        .env = .{ .block = .{ .slice = entries[0..1 :null] } },
        .context = &context,
        .manual = Fixture.callback,
        .refresh = Fixture.callback,
        .failed = Fixture.failed,
        .ready = Fixture.callback,
        .confirmed = Fixture.profile,
        .announce = Fixture.profile,
        .async_connect = true,
    }, t.allocator);
    defer manager.deinit();
    var fds: [2]c_int = undefined;
    try t.expectEqual(@as(c_int, 0), std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0, &fds));
    defer _ = std.posix.system.close(fds[1]);
    manager.conn = try dbus.Connection.adoptAuthenticated(t.allocator, display.getEventLoop(), fds[0], false);
    manager.conn.?.unique_name = try t.allocator.dupe(u8, ":1.42");
    manager.service_owner = try t.allocator.dupe(u8, ":1.9");
    manager.active = .balanced;
    manager.available = .initMany(&.{ .power_saver, .balanced });

    var popup: Popup = .{ .manager = manager, .can_change = true, .state = .{ .valid = true, .percent = 60 } };
    popup.show();
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 200, .y = 620, .width = 60, .height = 30 };
    // Near the corner of the display the panel stays 12 px off its edge.
    popup.layout(work, .{ .x = 860, .y = 620, .width = 30, .height = 30 }, .bottom);
    try t.expectEqual(work.width - 12, popup.box.x + popup.box.width);
    try t.expectEqual(work.height - 12, popup.box.y + popup.box.height);
    popup.layout(work, anchor, .bottom);
    const pixels = try t.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer t.allocator.free(pixels);
    try t.expect(popup.paint(pixels.ptr));
    const menu = popup.snapshot().?;
    try t.expectEqual(@as(usize, 3), menu.rows.len);
    try t.expect(menu.rows[0].enabled and menu.rows[1].enabled and !menu.rows[2].enabled);
    const row = menu.rows[0].rect;
    _ = popup.motion(row.x + row.w / 2, row.y + row.h / 2, true);
    popup.button(true);
    manager.owner_epoch += 1;
    popup.changed();
    popup.button(false);
    try t.expectEqual(@as(usize, 0), manager.pending_sets);
    popup.can_change = false;
    popup.changed();
    popup.key(c.XKB_KEY_Down, false);
    popup.key(c.XKB_KEY_Return, false);
    try t.expectEqual(@as(usize, 0), manager.pending_sets);
    popup.can_change = true;
    popup.key(c.XKB_KEY_Tab, false);
    try t.expectEqual(@as(?Profile, .power_saver), popup.focused);
    popup.key(c.XKB_KEY_Return, false);
    try t.expectEqual(@as(usize, 1), manager.pending_sets);
    try t.expectEqual(@as(?Profile, .balanced), manager.active);
    try manager.conn.?.flush();
    var bytes: [4096]u8 = undefined;
    const size = std.posix.system.recv(fds[1], &bytes, bytes.len, 0);
    try t.expect(size > 0);
    var request = try dbus.wire.decode(bytes[0..@intCast(size)]);
    try t.expectEqualStrings(":1.9", request.headers.destination.?);
    try t.expectEqualStrings("Set", request.headers.member.?);
    _ = try request.body.string();
    try t.expectEqualStrings("ActiveProfile", try request.body.string());
    _ = try request.body.variant();
    try t.expectEqualStrings("power-saver", try request.body.string());
    popup.key(c.XKB_KEY_Escape, false);
    try t.expect(!popup.open);
}
