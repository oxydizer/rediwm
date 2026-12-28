//! Compact numbered workspace selector. Every cell binds a real workspace
//! number; no index is derived from mutable taskbar window order.
const std = @import("std");
const native = @import("c_native");
const c = @import("c_gfx");
const ui = @import("ui");
const i18n = @import("i18n");
const Box = @import("native.zig").Box;
const Rect = ui.widgets.field.Rect;
const Menu = @This();
const columns = 8;
const rows = native.NATIVE_WORKSPACE_COUNT / columns;
const width: f32 = 352;
const height: f32 = 298;
pub const classic_id = native.NATIVE_WORKSPACE_COUNT + 1;
pub const tiling_id = classic_id + 1;
pub const floating_id = tiling_id + 1;
pub const scrolling_id = floating_id + 1;
pub const canvas_id = scrolling_id + 1;
const pitch: f32 = 41;
const cell: f32 = 35;
const top: f32 = 42;

open: bool = false,
box: Box = .{},
factor: f32 = 1,
hover: ?u32 = null,
pressed: ?u32 = null,
focus: u32 = 1,
state: native.struct_desktop_workspace_state = .{ .current = 1, .existing = 1 },

fn clampId(id: u32) u32 {
    return std.math.clamp(id, 1, native.NATIVE_WORKSPACE_COUNT);
}

fn cellRect(id: u32) Rect {
    if (id == canvas_id) return .{ .x = 15, .y = 254, .w = 320, .h = 30 };
    if (id >= classic_id) return .{ .x = 15 + @as(f32, @floatFromInt(id - classic_id)) * 81, .y = 218, .w = 77, .h = 30 };
    const index = clampId(id) - 1;
    return .{
        .x = 15 + @as(f32, @floatFromInt(index % columns)) * pitch,
        .y = top + @as(f32, @floatFromInt(index / columns)) * pitch,
        .w = cell,
        .h = cell,
    };
}

pub fn show(self: *Menu, state: native.struct_desktop_workspace_state) void {
    self.* = .{ .open = true, .state = state, .focus = clampId(state.current) };
}
pub fn dismiss(self: *Menu) void {
    self.open = false;
    self.box = .{};
    self.hover = null;
    self.pressed = null;
}

fn enabled(self: *const Menu, id: u32) bool {
    return switch (id) {
        floating_id => self.state.split_mode,
        scrolling_id => self.state.scroll_available,
        canvas_id => self.state.canvas_available,
        else => true,
    };
}

pub fn layout(self: *Menu, work: Box, anchor: Box, state: native.struct_desktop_workspace_state) void {
    if (self.state.current != state.current or self.state.split_mode != state.split_mode or self.state.split_active != state.split_active or self.state.scroll_mode != state.scroll_mode or self.state.scroll_available != state.scroll_available or self.state.canvas_available != state.canvas_available or self.state.canvas_mode != state.canvas_mode) {
        self.pressed = null;
        self.hover = null;
        if ((!state.split_mode and self.focus == floating_id) or (!state.scroll_available and self.focus == scrolling_id) or (!state.canvas_available and self.focus == canvas_id)) self.focus = tiling_id;
    }
    self.state = state;
    const previous = self.box;
    self.box = .{};
    defer if (!std.meta.eql(previous, self.box)) {
        self.hover = null;
        self.pressed = null;
    };
    if (!self.open or work.width <= 0 or work.height <= 0 or anchor.width <= 0) {
        self.dismiss();
        return;
    }
    self.factor = @min(1, @min(@as(f32, @floatFromInt(@max(1, work.width - 24))) / width, @as(f32, @floatFromInt(@max(1, work.height - 24))) / height));
    const w = @min(work.width, @max(1, @as(i32, @intFromFloat(@round(width * self.factor)))));
    const h = @min(work.height, @max(1, @as(i32, @intFromFloat(@round(height * self.factor)))));
    const ax = anchor.x + @divTrunc(anchor.width, 2);
    const ay = anchor.y + @divTrunc(anchor.height, 2);
    const x = if (anchor.x + anchor.width <= work.x) work.x + 12 else if (anchor.x >= work.x + work.width) work.x + work.width - w - 12 else ax - @divTrunc(w, 2);
    const y = if (anchor.y + anchor.height <= work.y) work.y + 12 else if (anchor.y >= work.y + work.height) work.y + work.height - h - 12 else ay - @divTrunc(h, 2);
    self.box = .{ .x = std.math.clamp(x, work.x, work.x + work.width - w), .y = std.math.clamp(y, work.y, work.y + work.height - h), .width = w, .height = h };
}

pub fn cellGlobal(self: *const Menu, id: u32) Box {
    const rect = cellRect(id);
    return .{
        .x = self.box.x + @as(i32, @intFromFloat(@round(rect.x * self.factor))),
        .y = self.box.y + @as(i32, @intFromFloat(@round(rect.y * self.factor))),
        .width = @max(1, @as(i32, @intFromFloat(@round(rect.w * self.factor)))),
        .height = @max(1, @as(i32, @intFromFloat(@round(rect.h * self.factor)))),
    };
}

pub fn motion(self: *Menu, x: f64, y: f64, inside: bool) bool {
    var next: ?u32 = null;
    if (self.open and inside and self.box.contains(x, y)) {
        const lx = (x - @as(f64, @floatFromInt(self.box.x))) / self.factor;
        const ly = (y - @as(f64, @floatFromInt(self.box.y))) / self.factor;
        for (1..@as(usize, canvas_id) + 1) |n| {
            const id: u32 = @intCast(n);
            if (!self.enabled(id)) continue;
            const rect = cellRect(id);
            if (lx >= rect.x and lx < rect.x + rect.w and ly >= rect.y and ly < rect.y + rect.h) {
                next = id;
                break;
            }
        }
    }
    const changed = self.hover != next;
    self.hover = next;
    return changed;
}

pub fn button(self: *Menu, pressed: bool) ?u32 {
    if (!self.open) return null;
    if (pressed) {
        self.pressed = self.hover;
        if (self.hover) |id| self.focus = id else self.dismiss();
        return null;
    }
    const previous = self.pressed orelse return null;
    self.pressed = null;
    return if (self.hover == previous) previous else null;
}

pub fn key(self: *Menu, sym: u32, shift: bool) ?u32 {
    if (!self.open) return null;
    const last: u32 = if (self.state.canvas_available) canvas_id else if (self.state.scroll_available) scrolling_id else if (self.state.split_mode) floating_id else tiling_id;
    if (sym == c.XKB_KEY_Home or sym == c.XKB_KEY_End) {
        self.focus = if (sym == c.XKB_KEY_Home) 1 else native.NATIVE_WORKSPACE_COUNT;
        return null;
    }
    if (sym == c.XKB_KEY_Tab or sym == c.XKB_KEY_ISO_Left_Tab) {
        const backward = shift or sym == c.XKB_KEY_ISO_Left_Tab;
        self.focus = if (backward) (if (self.focus <= 1) last else self.focus - 1) else (if (self.focus >= last) 1 else self.focus + 1);
        while (!self.enabled(self.focus)) self.focus = if (backward) self.focus - 1 else self.focus + 1;
        return null;
    }
    if (self.focus >= classic_id) {
        switch (sym) {
            c.XKB_KEY_Left => {
                self.focus = if (self.focus == classic_id) last else self.focus - 1;
                while (!self.enabled(self.focus)) self.focus -= 1;
            },
            c.XKB_KEY_Right => {
                self.focus = if (self.focus == last) classic_id else self.focus + 1;
                while (!self.enabled(self.focus)) self.focus += 1;
            },
            c.XKB_KEY_Up, c.XKB_KEY_Down => self.focus = clampId(self.state.current),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => return self.focus,
            c.XKB_KEY_Escape => self.dismiss(),
            else => {},
        }
        return null;
    }
    const n: i32 = @intCast(self.focus);
    switch (sym) {
        c.XKB_KEY_Left => self.focus = @intCast(@mod(n - 2, native.NATIVE_WORKSPACE_COUNT) + 1),
        c.XKB_KEY_Right => self.focus = @intCast(@mod(n, native.NATIVE_WORKSPACE_COUNT) + 1),
        c.XKB_KEY_Up => self.focus = @intCast(@mod(n - columns - 1, native.NATIVE_WORKSPACE_COUNT) + 1),
        c.XKB_KEY_Down => self.focus = @intCast(@mod(n + columns - 1, native.NATIVE_WORKSPACE_COUNT) + 1),
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => return self.focus,
        c.XKB_KEY_Escape => self.dismiss(),
        else => {},
    }
    return null;
}

pub fn paint(self: *Menu, ptr: [*c]u32) bool {
    if (!self.open or self.box.width <= 0 or self.box.height <= 0) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    const palette = ui.theme.shellPalette();
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    renderer.palette = palette;
    renderer.fillRect(0, 0, width, height, .{ .color = palette.popup_bg orelse palette.window_bg, .radius = palette.popup_radius });
    renderer.drawText(18, 8, width - 36, 28, .{ .content = i18n.tr("Workspace"), .font_size = 18, .weight = 700, .color = palette.window_fg });
    for (1..native.NATIVE_WORKSPACE_COUNT + 1) |n| {
        const id: u32 = @intCast(n);
        const rect = cellRect(id);
        const mask = @as(u32, 1) << @intCast(id - 1);
        const occupied = self.state.occupied & mask != 0;
        const existing = self.state.existing & mask != 0;
        const current = id == self.state.current;
        if (existing and !current) renderer.fillRect(rect.x, rect.y, rect.w, rect.h, .{ .color = palette.surface_hover, .radius = palette.radius });
        var label: [3]u8 = undefined;
        const text = std.fmt.bufPrint(&label, "{d}", .{id}) catch "";
        ui.widgets.button.paint(&renderer, rect, .{ .variant = if (current) .primary else .ghost, .size = .sm, .label = text }, .{
            .focused = self.focus == id,
            .pointer = if (self.pressed == id) .press else if (self.hover == id) .hover else .idle,
        });
        if (occupied) renderer.fillRect(rect.x + rect.w / 2 - 2, rect.y + rect.h - 5, 4, 4, .{ .color = if (current) palette.window_fg else palette.accent, .radius = 2 });
    }
    for ([_]u32{ classic_id, tiling_id, floating_id, scrolling_id, canvas_id }, [_][]const u8{ i18n.tr("Classic"), i18n.tr("Tiling"), i18n.tr("Floating"), i18n.tr("Scrolling"), i18n.tr("Canvas") }) |id, label| {
        const available = self.enabled(id);
        const selected = switch (id) {
            classic_id => !self.state.split_mode and !self.state.canvas_mode,
            canvas_id => self.state.canvas_mode,
            tiling_id => self.state.split_mode and !self.state.scroll_mode,
            scrolling_id => self.state.scroll_mode,
            else => self.state.split_mode and !self.state.split_active,
        };
        ui.widgets.button.paint(&renderer, cellRect(id), .{ .variant = if (selected) .primary else .ghost, .size = .sm, .label = label }, .{
            .focused = self.focus == id,
            .pointer = if (!available) .disabled else if (self.pressed == id) .press else if (self.hover == id) .hover else .idle,
        });
    }
    return true;
}

test "native workspace selector depicts real occupied numbers and accepts only stable cells" {
    const t = std.testing;
    var menu: Menu = .{};
    const state: native.struct_desktop_workspace_state = .{ .enabled = true, .current = 4, .existing = 9, .occupied = 8 };
    menu.show(state);
    const work: Box = .{ .width = 600, .height = 450 };
    const anchor: Box = .{ .x = 32, .y = 450, .width = 28, .height = 32 };
    menu.layout(work, anchor, state);
    const pixels = try t.allocator.alloc(u32, @intCast(menu.box.width * menu.box.height));
    defer t.allocator.free(pixels);
    try t.expect(menu.paint(pixels.ptr) and pixels[pixels.len / 2] != 0);
    const cell_17 = menu.cellGlobal(17);
    try t.expect(menu.motion(@floatFromInt(cell_17.x + 6), @floatFromInt(cell_17.y + 6), true));
    try t.expect(menu.button(true) == null);
    try t.expectEqual(@as(?u32, 17), menu.button(false));
    _ = menu.key(c.XKB_KEY_End, false);
    try t.expectEqual(@as(?u32, 32), menu.key(c.XKB_KEY_Return, false));
    _ = menu.motion(@floatFromInt(cell_17.x + 6), @floatFromInt(cell_17.y + 6), true);
    _ = menu.button(true);
    menu.layout(.{ .width = 300, .height = 270 }, anchor, state);
    try t.expect(menu.button(false) == null);
}

test "native workspace layout controls select explicit mode and retire stale floating presses" {
    const t = std.testing;
    var menu: Menu = .{};
    var state: native.struct_desktop_workspace_state = .{ .current = 1, .existing = 1 };
    const work: Box = .{ .width = 600, .height = 450 };
    const anchor: Box = .{ .x = 32, .y = 450, .width = 28, .height = 32 };
    menu.show(state);
    menu.layout(work, anchor, state);
    const tiling = menu.cellGlobal(tiling_id);
    _ = menu.motion(@floatFromInt(tiling.x + 6), @floatFromInt(tiling.y + 6), true);
    try t.expect(menu.button(true) == null);
    try t.expectEqual(@as(?u32, tiling_id), menu.button(false));
    state.split_mode = true;
    state.split_active = true;
    menu.layout(work, anchor, state);
    const floating = menu.cellGlobal(floating_id);
    _ = menu.motion(@floatFromInt(floating.x + 6), @floatFromInt(floating.y + 6), true);
    _ = menu.button(true);
    state.current = 2;
    menu.layout(work, anchor, state);
    try t.expect(menu.button(false) == null);
    _ = menu.key(c.XKB_KEY_End, false);
    _ = menu.key(c.XKB_KEY_Tab, false);
    _ = menu.key(c.XKB_KEY_Tab, false);
    _ = menu.key(c.XKB_KEY_Tab, false);
    try t.expectEqual(@as(?u32, floating_id), menu.key(c.XKB_KEY_Return, false));
    state.split_mode = false;
    menu.layout(work, anchor, state);
    try t.expectEqual(@as(?u32, tiling_id), menu.key(c.XKB_KEY_Return, false));
}
