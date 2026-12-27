//! Native host of the production centered power cards.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const view = @import("../power_menu_view.zig");
const Power = @import("../session/native_power_actions.zig").Manager;
const Action = @import("config").keybinds.Action;
const Box = @import("native.zig").Box;
const Widget = ui.layout.Widget;
const Inspection = ui.client_inspection;
const Menu = @This();

open: bool = false,
// A new presentation is never identified by reusing the same rectangle.
presentation_epoch: u64 = 0,
allow_lock: bool = false,
service: ?*Power = null,
box: Box = .{},
factor: f32 = 1,
root: Widget = undefined,
root_children: [2]Widget = undefined,
cards: [view.tiles.len]Widget = undefined,
tile_pairs: [view.tiles.len][2]Widget = undefined,
header_children: [2]Widget = undefined,
uptime_text: [64]u8 = undefined,
uptime_minutes: ?i64 = null,
dispatch: ui.input.Dispatcher = .{},
pointer: ?[2]f32 = null,
focus: ?usize = null,
pending: ?Action = null,
available: [view.tiles.len]bool = @splat(false),
next_uptime: i64 = 0,

pub fn show(self: *Menu) void {
    self.presentation_epoch +%= 1;
    self.open = true;
    self.pending = null;
    self.pointer = null;
    self.focus = null;
    self.uptime_minutes = null;
    self.next_uptime = 0;
    self.dispatch.reset();
    view.buildTree(self, pick);
    if (self.service) |svc| svc.open();
    _ = self.refresh();
}

pub fn dismiss(self: *Menu) void {
    self.open = false;
    self.box = .{};
    self.pointer = null;
    self.focus = null;
    self.dispatch.reset();
}

fn can(self: *const Menu, index: usize) bool {
    const tile = view.tiles[index];
    if (tile.power_kind) |kind| return if (self.service) |svc| svc.canRequest(kind) else false;
    return switch (tile.action) {
        .lock_screen => self.allow_lock,
        .quit => true,
        else => false,
    };
}

fn refresh(self: *Menu) bool {
    if (!self.open) return false;
    const tokens = ui.theme.global;
    var changed = false;
    for (view.tiles, 0..) |tile, i| {
        const allowed = self.can(i);
        const state = self.cards[i].kind.row.state;
        const label = if (!allowed and tile.power_kind != null and self.service != null)
            self.service.?.unavailableExplanation(tile.power_kind.?) orelse tile.label.get()
        else
            tile.label.get();
        if (self.available[i] != allowed or !std.mem.eql(u8, label, self.tile_pairs[i][1].kind.text.content)) changed = true;
        self.available[i] = allowed;
        self.tile_pairs[i][1].kind.text.content = label;
        if (!allowed) {
            self.cards[i].kind.row.state = .disabled;
            if (self.focus == i) self.focus = null;
        } else if (state == .disabled) {
            self.cards[i].kind.row.state = .idle;
        }
        const color = if (allowed) tokens.fg else tokens.window_dim;
        self.tile_pairs[i][0].kind.icon.color = color;
        self.tile_pairs[i][1].kind.text.color = color;
    }
    return changed;
}

pub fn tick(self: *Menu, delay: *c_int) bool {
    if (!self.open) return false;
    const now = ui.anim.nowMs();
    var changed = self.refresh();
    if (now >= self.next_uptime) {
        self.next_uptime = now + 1000;
        if (view.updateUptime(self)) changed = true;
    }
    const wait: c_int = @intCast(@max(1, self.next_uptime - now));
    delay.* = if (delay.* <= 0) wait else @min(delay.*, wait);
    return changed;
}

pub fn layout(self: *Menu, output: Box) void {
    if (!self.open or output.width <= 0 or output.height <= 0) {
        self.box = .{};
        return;
    }
    const size = view.arrange(self, @max(320, output.width), @max(500, output.height));
    self.factor = @min(1, @min(
        @as(f32, @floatFromInt(@max(1, output.width - 16))) / @max(1, size.width),
        @as(f32, @floatFromInt(@max(1, output.height - 16))) / @max(1, size.height),
    ));
    const width: i32 = @max(1, @as(i32, @intFromFloat(@round(size.width * self.factor))));
    const height: i32 = @max(1, @as(i32, @intFromFloat(@round(size.height * self.factor))));
    const next = Box{ .x = output.x + @divTrunc(output.width - width, 2), .y = output.y + @divTrunc(output.height - height, 2), .width = width, .height = height };
    if (!std.meta.eql(self.box, next)) {
        self.dispatch.reset();
        self.pointer = null;
    }
    self.box = next;
}

fn pick(owner: ?*anyopaque, index: usize) void {
    const self: *Menu = @ptrCast(@alignCast(owner orelse return));
    if (!self.open or index >= view.tiles.len or !self.can(index)) return;
    self.pending = view.tiles[index].action;
}

pub fn take(self: *Menu) ?Action {
    const action = self.pending orelse return null;
    self.pending = null;
    self.dismiss();
    return action;
}

fn point(self: *const Menu, x: f64, y: f64) ?[2]f32 {
    if (!self.open or x < @as(f64, @floatFromInt(self.box.x)) or y < @as(f64, @floatFromInt(self.box.y)) or
        x >= @as(f64, @floatFromInt(self.box.x + self.box.width)) or y >= @as(f64, @floatFromInt(self.box.y + self.box.height))) return null;
    return .{
        @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor,
        @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor,
    };
}

pub fn motion(self: *Menu, x: f64, y: f64, inside: bool) bool {
    if (!self.open) return false;
    const next = if (inside) self.point(x, y) else null;
    if (std.meta.eql(next, self.pointer)) return false;
    self.pointer = next;
    self.focus = null;
    if (next) |p| self.dispatch.pointerMotion(&self.root, p[0], p[1]) else {
        self.dispatch.pointerLeave(&self.root);
        self.dispatch.setHovered(null);
    }
    return true;
}

pub fn button(self: *Menu, pressed: bool) void {
    if (!self.open) return;
    const p = self.pointer orelse {
        if (!pressed) self.dismiss();
        return;
    };
    self.focus = null;
    if (pressed) self.dispatch.pointerButtonDownWithMods(&self.root, p[0], p[1], .{}) else self.dispatch.pointerButtonUp(&self.root, p[0], p[1]);
}

fn move(self: *Menu, backward: bool) void {
    self.dispatch.reset();
    var index = if (self.focus) |focused| focused else if (backward) 0 else view.tiles.len - 1;
    for (0..view.tiles.len) |_| {
        index = if (backward) (index + view.tiles.len - 1) % view.tiles.len else (index + 1) % view.tiles.len;
        if (self.can(index)) {
            self.focus = index;
            return;
        }
    }
    self.focus = null;
}

pub fn key(self: *Menu, sym: u32, shift: bool) bool {
    if (!self.open) return false;
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Right, c.XKB_KEY_Down, c.XKB_KEY_Left, c.XKB_KEY_Up => self.move(shift or sym == c.XKB_KEY_ISO_Left_Tab or sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Up),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.focus) |index| pick(self, index),
        else => {},
    }
    return true;
}

pub fn paint(self: *Menu, ptr: [*c]u32) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    renderer.palette = ui.theme.shellPalette();
    const previous = ui.input.active_dispatcher;
    ui.input.active_dispatcher = &self.dispatch;
    defer ui.input.active_dispatcher = previous;
    ui.paint.paintTree(&self.root, &renderer);
    const tokens = renderer.palette.?;
    for (&self.cards, 0..) |*card, i| {
        if (self.can(i) and (self.focus == i or card.kind.row.state == .hover or card.kind.row.state == .press))
            renderer.fillRect(@floatCast(card.computed_x), @floatCast(card.computed_y), @floatCast(card.computed_width), @floatCast(card.computed_height), .{
                .color = .{ 0, 0, 0, 0 },
                .radius = 12,
                .bevel = view.tileBevel(),
                .border_width = 2.5,
                .border_color = tokens.accent,
            });
    }
    return true;
}

pub fn snapshot(self: *const Menu, a: std.mem.Allocator) ?Inspection.MenuState {
    if (!self.open) return null;
    var rows: std.ArrayList(Inspection.MenuRow) = .empty;
    for (&self.cards, 0..) |*card, i| {
        const id = std.fmt.allocPrint(a, "power/{s}", .{view.tiles[i].name}) catch return null;
        rows.append(a, .{ .id = id, .enabled = self.can(i), .rect = .{
            .x = @as(f64, @floatFromInt(self.box.x)) + card.computed_x * self.factor,
            .y = @as(f64, @floatFromInt(self.box.y)) + card.computed_y * self.factor,
            .w = card.computed_width * self.factor,
            .h = card.computed_height * self.factor,
        } }) catch return null;
    }
    return .{ .kind = "power", .rows = rows.items };
}

test "native power menu keeps production tiles and disables global actions when nested" {
    var menu: Menu = .{ .allow_lock = true };
    menu.show();
    menu.layout(.{ .width = 800, .height = 600 });
    try std.testing.expectEqual(@as(usize, 5), menu.cards.len);
    try std.testing.expect(menu.available[0] and menu.available[1]);
    try std.testing.expect(!menu.available[2] and !menu.available[3] and !menu.available[4]);
    const pixels = try std.testing.allocator.alloc(u32, @intCast(menu.box.width * menu.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(menu.paint(pixels.ptr));
    try std.testing.expect(pixels[@intCast(menu.box.width * @divTrunc(menu.box.height, 2) + @divTrunc(menu.box.width, 2))] != 0);
    try std.testing.expect(menu.key(c.XKB_KEY_Tab, false));
    try std.testing.expectEqual(@as(?usize, 0), menu.focus);
    try std.testing.expect(menu.key(c.XKB_KEY_Tab, false));
    try std.testing.expectEqual(@as(?usize, 1), menu.focus);
    try std.testing.expect(menu.key(c.XKB_KEY_Tab, false));
    try std.testing.expectEqual(@as(?usize, 0), menu.focus);
    try std.testing.expect(menu.key(c.XKB_KEY_Return, false));
    const action = menu.take().?;
    try std.testing.expect(action == .lock_screen and !menu.open);
}

test "native power menu fits small outputs and pointer cannot activate a disabled card" {
    var menu: Menu = .{};
    menu.show();
    menu.layout(.{ .width = 320, .height = 240 });
    try std.testing.expect(menu.box.x >= 0 and menu.box.y >= 0);
    try std.testing.expect(menu.box.width <= 320 and menu.box.height <= 240);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = menu.snapshot(arena.allocator()).?;
    const disabled = m.rows[4];
    _ = menu.motion(disabled.rect.x + disabled.rect.w / 2, disabled.rect.y + disabled.rect.h / 2, true);
    menu.button(true);
    menu.button(false);
    try std.testing.expect(menu.take() == null and menu.open);
    const logout = m.rows[1];
    _ = menu.motion(logout.rect.x + logout.rect.w / 2, logout.rect.y + logout.rect.h / 2, true);
    menu.button(true);
    menu.button(false);
    try std.testing.expect(menu.take().? == .quit);
}

test "native power menu reopening at matching geometry gets a new presentation epoch" {
    const t = std.testing;
    var menu: Menu = .{};
    const output = Box{ .width = 800, .height = 600 };
    menu.show();
    menu.layout(output);
    const prior_epoch = menu.presentation_epoch;
    const prior_box = menu.box;
    menu.dismiss();
    menu.show();
    menu.layout(output);
    try t.expectEqual(prior_box, menu.box);
    try t.expect(menu.presentation_epoch != prior_epoch);
    menu.dismiss();
}
