//! Window grid inside the existing head-local, seat-owned window popup.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const i18n = @import("i18n");
const model = @import("desktop_model").window_grid;
const Slot = ui.window_chrome.Slot;
const Cells = model.Grid(Slot);
const Menu = @import("native_window_menu.zig");
const Box = @import("native.zig").Box;
const State = native.struct_desktop_window_state;
const Grid = @This();

frame: Cells.Frame,
actions: bool = false,
hover: ?Slot = null,
pressed: ?Slot = null,
pointer: ?[2]f64 = null,
armed: bool = false,
last: [2]f64 = .{ 0, 0 },

pub fn init(anchor: Box, work: Box) ?Grid {
    const cell: i32 = @intFromFloat(@round(std.math.clamp(ui.theme.global.window_grid_cell, 40, 120)));
    const frame = Cells.Frame.at(@floatFromInt(anchor.x), @floatFromInt(anchor.y), cell, .{
        .x = work.x, .y = work.y, .width = work.width, .height = work.height,
    });
    if (frame.box.width > work.width or frame.box.height > work.height) return null;
    return .{ .frame = frame };
}

pub fn motion(self: *Grid, x: f64, y: f64, inside: bool) bool {
    // Focus sync also reports a stationary pointer after every key.
    const next: ?[2]f64 = if (inside) .{ x, y } else null;
    if (std.meta.eql(self.pointer, next)) return false;
    self.pointer = next;
    self.hover = if (inside) self.frame.slotAt(x, y) else null;
    return true;
}

fn exit(self: *Grid, x: f64, y: f64, initial: bool, enabled: bool) ?Slot {
    const previous = self.last;
    self.last = .{ x, y };
    if (initial) {
        self.armed = self.frame.inCenter(x, y);
        return null;
    }
    if (self.frame.inCenter(x, y)) self.armed = true;
    if (!enabled or !self.armed) return null;
    return self.frame.leavesBy(previous[0], previous[1], x, y);
}

pub fn flick(self: *Grid, menu: *Menu, server: *anyopaque, x: f64, y: f64, initial: bool, enabled: bool) bool {
    const slot = self.exit(x, y, initial, enabled) orelse return false;
    // Classic closes even when the crossed cell has no available command.
    if (self.command(menu.state, slot) == null) menu.dismiss() else self.choose(menu, server, slot);
    return true;
}

fn turnPage(self: *Grid) void {
    self.actions = !self.actions;
    self.armed = false;
    self.hover = .center;
}

fn command(self: *const Grid, state: State, slot: Slot) ?native.enum_desktop_window_action {
    if (!self.actions) {
        const index: u32 = @intCast(@backingInt(slot));
        if (state.grid_slots & (@as(u32, 1) << @intCast(index)) == 0) return null;
        return @intCast(@as(u32, native.WINDOW_GRID_FIRST) + index);
    }
    return switch (Cells.actionAt(slot) orelse return null) {
        .always_on_top => native.WINDOW_TOGGLE_ALWAYS_ON_TOP,
        .fullscreen => native.WINDOW_GRID_FULLSCREEN,
        .close => native.WINDOW_CLOSE,
        .float_toggle => if (state.tiling and state.can_float) native.WINDOW_TOGGLE_FLOATING else null,
        .always_float_app => if (state.tiling and state.can_save)
            (if (state.app_choice > 0) native.WINDOW_ALWAYS_TILE_APP else native.WINDOW_ALWAYS_FLOAT_APP)
        else
            null,
        .workspace_prev, .workspace_next, .undo => null,
    };
}

fn choose(self: *Grid, menu: *Menu, server: *anyopaque, slot: Slot) void {
    if (!menu.valid(server)) return menu.dismiss();
    if (slot == .center) {
        self.turnPage();
        return;
    }
    const action = self.command(menu.state, slot) orelse return;
    const id = menu.id;
    menu.dismiss();
    native.desktop_window_action(server, id, action);
}

pub fn button(self: *Grid, menu: *Menu, server: *anyopaque, code: u32, down: bool) void {
    const pos = self.pointer orelse return menu.dismiss();
    if (code == 0x111 or !self.frame.box.containsPoint(pos[0], pos[1])) return menu.dismiss();
    if (code != 0x110) return;
    const slot = self.frame.slotAt(pos[0], pos[1]);
    if (down) {
        self.pressed = slot;
        return;
    }
    const held = self.pressed orelse return;
    self.pressed = null;
    if (held == slot) self.choose(menu, server, held);
}

pub fn key(self: *Grid, menu: *Menu, server: *anyopaque, sym: u32) void {
    if (sym == 0xff1b) return menu.dismiss();
    if (self.selection(sym)) |slot| self.choose(menu, server, slot);
}

fn selection(self: *Grid, sym: u32) ?Slot {
    if (Cells.slotForKey(sym)) |slot| return slot;
    switch (sym) {
        0xff0d, 0xff8d, 0x20 => return self.hover,
        0xff51...0xff54 => self.hover = Cells.step(self.hover orelse .center, sym),
        else => {},
    }
    return null;
}

test "window grid keyboard and pointer share head-local slots and refuse unavailable commands" {
    const expect = std.testing.expect;
    var grid: Grid = .{ .frame = Cells.Frame.at(260, 210, 60, .{ .x = 0, .y = 20, .width = 600, .height = 400 }) };
    _ = grid.motion(260, 210, true);
    try expect(grid.hover == .center and grid.selection('5') == .center);
    try expect(grid.selection(0xff52) == null);
    try expect(!grid.motion(260, 210, true));
    try expect(grid.selection(0xff0d) == .top and grid.selection('8') == .top);
    const state: State = .{};
    try expect(grid.command(state, .top) == null);
    grid.actions = true;
    try expect(grid.command(state, grid.selection(0xffb8).?) == native.WINDOW_GRID_FULLSCREEN);
    try expect(grid.command(state, grid.selection('9').?) == native.WINDOW_CLOSE);
    try expect(grid.command(state, .left) == null);
}

test "grid flick arms from center and commits the crossed edge before repaint" {
    const expect = std.testing.expect;
    var grid: Grid = .{ .frame = Cells.Frame.at(260, 210, 60, .{ .x = 0, .y = 20, .width = 600, .height = 400 }) };
    try expect(grid.exit(260, 210, true, true) == null);
    try expect(grid.exit(290, 210, false, true) == null); // center boundary
    try expect(grid.exit(292, 210, false, true) == null); // gap
    try expect(grid.exit(354, 210, false, true) == null); // outer edge inclusive
    try expect(grid.exit(354.25, 210, false, true) == .right);
    grid.turnPage();
    _ = grid.motion(260, 210, true); // focus sync alone cannot rearm
    try expect(grid.exit(360, 210, false, true) == null);
    try expect(grid.exit(260, 240, false, true) == null);
    try expect(grid.exit(260, 116, false, true) == null);
    // Endpoint is far to the right, but the segment exits at top middle.
    const crossed = grid.exit(460, 60, false, true).?;
    try expect(grid.command(.{}, crossed) == native.WINDOW_GRID_FULLSCREEN);
    try expect(grid.exit(260, 210, true, false) == null);
    try expect(grid.exit(380, 210, false, false) == null);
    grid.frame = Cells.Frame.at(0, 0, 60, .{ .x = 0, .y = 0, .width = 600, .height = 400 });
    try expect(grid.exit(0, 0, true, true) == null);
    try expect(grid.exit(220, 128, false, true) == null);
    try expect(grid.exit(102, 128, false, true) == null);
    try expect(grid.exit(220, 128, false, true) == .right);
}

fn label(self: *const Grid, state: State, slot: Slot) []const u8 {
    if (slot == .center) return if (self.actions) i18n.tr("Back") else i18n.tr("More");
    if (!self.actions) return switch (slot) {
        .top => i18n.tr("Maximize"),
        .bottom => i18n.tr("Minimize"),
        .left, .right => i18n.tr("Half"),
        else => i18n.tr("Quarter"),
    };
    return switch (Cells.actionAt(slot).?) {
        .always_on_top => if (state.always_on_top) i18n.tr("Not on top") else i18n.tr("On top"),
        .fullscreen => i18n.tr("Fullscreen"),
        .close => i18n.tr("Close"),
        .float_toggle => if (state.floats) i18n.tr("Tile") else i18n.tr("Float"),
        .always_float_app => if (state.app_choice > 0) i18n.tr("Always tile") else i18n.tr("Always float"),
        .workspace_prev, .workspace_next => i18n.tr("Workspace"),
        .undo => i18n.tr("Undo"),
    };
}

pub fn paint(self: *const Grid, renderer: *ui.paint.Renderer, state: State) void {
    const palette = ui.theme.global;
    const cell: f32 = @floatFromInt(self.frame.cell);
    renderer.drawTextCentered(0, 4, @floatFromInt(self.frame.box.width), model.header - 4, .{ .content = i18n.tr("Window Grid"), .font_size = palette.title_size, .color = palette.window_fg });
    for (Cells.slots, 0..) |slot, index| {
        const x = model.padding + @as(f32, @floatFromInt(index % 3)) * (cell + model.gap);
        const y = model.header + model.padding + @as(f32, @floatFromInt(index / 3)) * (cell + model.gap);
        const enabled = slot == .center or self.command(state, slot) != null;
        const danger = self.actions and slot == .top_right;
        ui.widgets.button.paintBackground(renderer, .{ .x = x, .y = y, .w = cell, .h = cell }, .{
            .radius = palette.radius_md,
            .destructive = danger,
        }, .{
            .pointer = if (!enabled) .disabled else if (self.hover == slot) .hover else .idle,
            .selected = enabled and self.hover == slot,
        });
        const ink = if (!enabled) withAlpha(palette.window_fg, 0.35) else if (danger) palette.danger else palette.window_fg;
        renderer.drawText(x + 5, y + 2, 12, 14, .{ .content = Cells.digits[index .. index + 1], .font_size = palette.font_size * 0.8, .color = ink });
        if (!self.actions and slot != .center) {
            drawScreen(renderer, partOf(slot), x + cell / 2, y + cell * 0.42, ink);
        } else {
            const icon: ui.layout.IconId = switch (slot) {
                .center => if (self.actions) .grid else .more,
                .top_left => .layers,
                .top => .maximize,
                .top_right => .close,
                .left => .chevron_left,
                .right => .chevron_right,
                .bottom_left => .desktop_tiles,
                .bottom => .pin,
                .bottom_right => .undo,
            };
            renderer.drawIcon(x + cell / 2 - 9, y + cell * 0.42 - 9, 18, 18, .{ .id = icon, .color = ink });
        }
        renderer.drawTextCentered(x + 2, y + cell * 0.66, cell - 4, cell * 0.3, .{ .content = self.label(state, slot), .font_size = palette.font_size * 0.9, .color = ink });
    }
}

fn partOf(slot: Slot) [4]f32 {
    return switch (slot) {
        .top => .{ 0, 0, 1, 1 },
        .bottom => .{ 0.15, 0.78, 0.7, 0.22 },
        .left => .{ 0, 0, 0.5, 1 },
        .right => .{ 0.5, 0, 0.5, 1 },
        .top_left => .{ 0, 0, 0.5, 0.5 },
        .top_right => .{ 0.5, 0, 0.5, 0.5 },
        .bottom_left => .{ 0, 0.5, 0.5, 0.5 },
        .bottom_right => .{ 0.5, 0.5, 0.5, 0.5 },
        .center => unreachable,
    };
}

fn drawScreen(renderer: *ui.paint.Renderer, part: [4]f32, cx: f32, cy: f32, ink: [4]f32) void {
    const w: f32 = 26;
    const h: f32 = 18;
    const x = cx - w / 2;
    const y = cy - h / 2;
    const line = withAlpha(ink, 0.8);
    renderer.fillRect(x, y, w, 1.5, .{ .color = line });
    renderer.fillRect(x, y + h - 1.5, w, 1.5, .{ .color = line });
    renderer.fillRect(x, y, 1.5, h, .{ .color = line });
    renderer.fillRect(x + w - 1.5, y, 1.5, h, .{ .color = line });
    const inset: f32 = 3;
    renderer.fillRect(x + inset + part[0] * (w - 2 * inset), y + inset + part[1] * (h - 2 * inset), part[2] * (w - 2 * inset), part[3] * (h - 2 * inset), .{ .color = withAlpha(ink, 0.55), .radius = 1 });
}

fn withAlpha(rgba: [4]f32, alpha: f32) [4]f32 {
    return .{ rgba[0], rgba[1], rgba[2], rgba[3] * alpha };
}
