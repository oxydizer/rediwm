//! Retained source selector. Visible rows use the shared source artwork;
//! selection is accepted only for a live model generation and actual backend.
const std = @import("std");
const ui = @import("ui");
const c = @import("c_gfx");
const Position = @import("config").types.TaskbarPosition;
const Box = @import("native.zig").Box;
const Inspection = ui.client_inspection;
const Model = @import("../input_sources/native.zig");
const view = @import("../input_sources/view.zig");
const Popup = @This();
const width: f32 = 300;
const padding: f32 = 8;
const row_h: f32 = 36;
const max_visible = 8;

model: ?*Model = null,
open: bool = false,
box: Box = .{},
factor: f32 = 1,
first: usize = 0,
visible: usize = 0,
generation: u64 = 0,
focused: ?usize = null,
hover: ?usize = null,
pointer: ?[2]f64 = null,
pressed: ?struct { index: usize, generation: u64 } = null,

pub fn show(self: *Popup) void {
    const model = self.model orelse return;
    if (model.list.len == 0) return;
    self.open = true;
    self.generation = model.generation;
    self.focused = if (model.activeIndex()) |index| if (model.enabled(index)) index else null else null;
    self.first = if (model.activeIndex()) |index| index -| (max_visible / 2) else 0;
}

pub fn dismiss(self: *Popup) void {
    self.open = false;
    self.box = .{};
    self.pointer = null;
    self.pressed = null;
    self.hover = null;
    self.focused = null;
    self.first = 0;
    self.visible = 0;
}

pub fn changed(self: *Popup) void {
    if (!self.open) return;
    const model = self.model orelse return self.dismiss();
    if (model.list.len == 0) return self.dismiss();
    self.visible = @min(self.visible, model.list.len);
    self.first = @min(self.first, model.list.len - self.visible);
    if (self.generation != model.generation) {
        self.generation = model.generation;
        self.pressed = null;
        self.focused = null;
        self.hover = null;
    }
    if (self.focused) |index| if (!model.enabled(index)) {
        self.focused = null;
    };
    if (self.pressed) |press| if (!model.enabled(press.index)) {
        self.pressed = null;
    };
}

pub fn layout(self: *Popup, work: Box, anchor: Box, position: Position) void {
    const previous = self.box;
    self.box = .{};
    if (!self.open or work.width <= 0 or work.height <= 0 or anchor.width <= 0) return;
    const model = self.model orelse return;
    self.visible = @min(max_visible, model.list.len);
    if (self.visible == 0) return self.dismiss();
    self.first = @min(self.first, model.list.len - self.visible);
    self.ensureFocus();
    const logical_h = 2 * padding + @as(f32, @floatFromInt(self.visible)) * row_h;
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width - 24))) / width, @as(f32, @floatFromInt(@max(1, work.height - 24))) / logical_h));
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(width * self.factor))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(logical_h * self.factor))));
    const ax = anchor.x + @divTrunc(anchor.width, 2);
    const ay = anchor.y + @divTrunc(anchor.height, 2);
    const x = switch (position) {
        .left => work.x + 12,
        .right => work.x + work.width - w - 12,
        else => ax - @divTrunc(w, 2),
    };
    const y = switch (position) {
        .top => work.y + 12,
        .bottom => work.y + work.height - h - 12,
        else => ay - @divTrunc(h, 2),
    };
    self.box = .{ .x = std.math.clamp(x, work.x, work.x + @max(0, work.width - w)), .y = std.math.clamp(y, work.y, work.y + @max(0, work.height - h)), .width = w, .height = h };
    if (!std.meta.eql(previous, self.box)) self.pressed = null;
    if (self.pointer) |point| _ = self.motion(point[0], point[1], true);
}

fn localY(self: *const Popup, index: usize) f32 {
    return padding + @as(f32, @floatFromInt(index - self.first)) * row_h;
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    const previous = self.hover;
    self.pointer = if (inside) .{ x, y } else null;
    self.hover = null;
    if (self.open and inside and self.box.contains(x, y)) {
        const lx = (x - @as(f64, @floatFromInt(self.box.x))) / self.factor;
        const ly = (y - @as(f64, @floatFromInt(self.box.y))) / self.factor;
        if (lx >= padding and lx < width - padding and ly >= padding) {
            const offset: usize = @intFromFloat((ly - padding) / row_h);
            if (offset < self.visible) self.hover = self.first + offset;
        }
    }
    return previous != self.hover;
}

pub fn button(self: *Popup, down: bool) void {
    if (down) {
        const point = self.pointer orelse return self.dismiss();
        if (!self.box.contains(point[0], point[1])) return self.dismiss();
        self.pressed = if (self.hover) |index| .{ .index = index, .generation = self.generation } else null;
        return;
    }
    const press = self.pressed orelse return;
    self.pressed = null;
    if (self.hover == press.index and self.generation == press.generation) self.select(press.index);
}

fn select(self: *Popup, index: usize) void {
    const model = self.model orelse return;
    if (model.generation != self.generation) return;
    if (model.select(index)) self.dismiss();
}

fn ensureFocus(self: *Popup) void {
    if (self.visible == 0) return;
    if (self.focused) |index| {
        if (index < self.first) self.first = index;
        if (index >= self.first + self.visible) self.first = index - self.visible + 1;
    }
}

fn move(self: *Popup, backward: bool) void {
    const model = self.model orelse return;
    const count = model.list.len;
    if (count == 0) return;
    var index = self.focused orelse if (backward) 0 else count - 1;
    for (0..count) |_| {
        index = if (backward) (index + count - 1) % count else (index + 1) % count;
        if (model.enabled(index)) {
            self.focused = index;
            self.ensureFocus();
            self.pressed = null;
            if (self.pointer) |point| _ = self.motion(point[0], point[1], true);
            return;
        }
    }
}

pub fn key(self: *Popup, sym: u32, shift: bool) void {
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Tab => self.move(shift),
        c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Up => self.move(true),
        c.XKB_KEY_Down => self.move(false),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.focused) |index| self.select(index),
        else => {},
    }
}

pub fn scroll(self: *Popup, delta: f32) bool {
    const model = self.model orelse return false;
    if (!self.open or delta == 0 or !std.math.isFinite(delta) or self.visible == 0) return false;
    const max_first = model.list.len -| self.visible;
    const previous = self.first;
    const steps: usize = @intFromFloat(@min(@as(f32, @floatFromInt(model.list.len)), @max(1, @abs(delta) / row_h)));
    self.first = if (delta > 0) @min(max_first, self.first + steps) else self.first -| steps;
    if (self.first == previous) return false;
    self.focused = null;
    self.pressed = null;
    if (self.pointer) |point| _ = self.motion(point[0], point[1], true);
    return true;
}

pub fn paint(self: *Popup, pixels: [*c]u32) bool {
    const model = self.model orelse return false;
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const buffer = pixels[0..@intCast(self.box.width * self.box.height)];
    @memset(buffer, 0);
    var renderer = ui.paint.Renderer.init(buffer, self.box.width, self.box.height, self.factor);
    const tokens = ui.theme.shellPalette();
    renderer.palette = tokens;
    const logical_h = 2 * padding + @as(f32, @floatFromInt(self.visible)) * row_h;
    renderer.fillRect(0, 0, width, logical_h, .{ .color = tokens.popup_bg orelse tokens.window_bg, .radius = tokens.calendar_radius, .border_width = 1, .border_color = tokens.border });
    const end = @min(model.list.len, self.first + self.visible);
    for (model.list[self.first..end], self.first..) |source, index| {
        const y = self.localY(index);
        if (self.hover == index or self.focused == index) renderer.fillRect(padding, y, width - 2 * padding, row_h, .{ .color = tokens.surface_hover, .radius = 5 });
        view.row(&renderer, width, y, row_h, source, model.activeIndex() == index, model.enabled(index), tokens);
    }
    return true;
}

pub fn snapshot(self: *const Popup, mem: std.mem.Allocator) ?Inspection.MenuState {
    const model = self.model orelse return null;
    if (!self.open or self.box.width <= 0) return null;
    const count = @min(self.visible, model.list.len -| self.first);
    const rows = mem.alloc(Inspection.MenuRow, count) catch return null;
    for (rows, self.first..) |*row, index| {
        row.* = .{ .id = std.fmt.allocPrint(mem, "source_{d}", .{index}) catch return null, .rect = .{
            .x = @as(f64, @floatFromInt(self.box.x)) + padding * self.factor,
            .y = @as(f64, @floatFromInt(self.box.y)) + self.localY(index) * self.factor,
            .w = (width - 2 * padding) * self.factor,
            .h = row_h * self.factor,
        }, .enabled = model.enabled(index) };
    }
    return .{ .kind = "input_sources", .rows = rows };
}

test "native input source model selector cancels stale row presses and accepts confirmed keyboard changes" {
    const t = std.testing;
    const xkb_context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.Context;
    defer c.xkb_context_unref(xkb_context);
    const names: c.struct_xkb_rule_names = .{ .layout = "us,de" };
    const map = c.xkb_keymap_new_from_names(xkb_context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.Keymap;
    defer c.xkb_keymap_unref(map);
    const Fixture = struct {
        requested: ?u32 = null,
        fn changed(_: *anyopaque) void {}
        fn select(ctx: *anyopaque, group: u32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requested = group;
            return true;
        }
    };
    var fixture: Fixture = .{};
    var model: Model = .{ .port = .{ .context = &fixture, .changed = Fixture.changed, .change_group = Fixture.select } };
    defer model.deinit();
    const configured = @import("config").input_sources.split(.{ .xkb_layout = "us,de", .xkb_variant = "", .xkb_labels = "EN,DE" });
    model.setKeymap(map, true, configured);
    model.observe(0);
    model.authorize(true);
    var popup: Popup = .{ .model = &model };
    popup.show();
    const work: Box = .{ .width = 900, .height = 650 };
    popup.layout(work, .{ .x = 500, .y = 635, .width = 30, .height = 24 }, .bottom);
    const pixels = try t.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer t.allocator.free(pixels);
    try t.expect(popup.paint(pixels.ptr));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const menu = popup.snapshot(arena.allocator()).?;
    try t.expectEqual(@as(usize, 2), menu.rows.len);
    const second = menu.rows[1].rect;
    _ = popup.motion(second.x + 20, second.y + 10, true);
    popup.button(true);
    model.generation += 1;
    popup.changed();
    popup.button(false);
    try t.expect(fixture.requested == null);
    popup.key(c.XKB_KEY_Tab, false);
    popup.key(c.XKB_KEY_Down, false);
    popup.key(c.XKB_KEY_Return, false);
    try t.expectEqual(@as(?u32, 1), fixture.requested);
    try t.expectEqualStrings("EN", model.activeLabel());
    try t.expect(!popup.open);
}
