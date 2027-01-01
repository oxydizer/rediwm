//! Classic's window menu for a live mapping. The taskbar, the titlebar's icon
//! and XDG clients use the same popup and the same seat-side action checks.
const std = @import("std");
const native = @import("c_native");
const ui = @import("ui");
const interaction_surface = ui.interaction_surface;
const model = @import("window_menu_model.zig");
const picker_input = @import("picker_input.zig");
const material = @import("../effects/popup_material.zig");
const popup_geometry = @import("../popup_geometry.zig");
const Position = @import("config").types.TaskbarPosition;
const Box = @import("native.zig").Box;
const Menu = @This();
const Grid = @import("native_window_grid.zig");

grid: ?Grid = null,

open: bool = false,
id: u64 = 0,
state: native.struct_desktop_window_state = .{},
anchor: Box = .{},
position: Position = .bottom,
xdg: bool = false,
head: u32 = 0,
xdg_work: Box = .{},
box: Box = .{},
/// Fixed when the menu opens.
rows: model.Rows = .{},
selected: ?usize = null,
pressed: ?usize = null,
/// Menu-local, from the last motion.
pointer: ?[2]f32 = null,
/// The renderer blurs what is below; the menu then only tints it.
frosted: bool = false,
glow: [6]interaction_surface.GlowEntry = @splat(.{}),

/// `anchor` is where the pointer opened it from the taskbar at `position`; on
/// `head`, what a client or titlebar opened it from.
pub fn show(self: *Menu, server: *anyopaque, id: u64, anchor: Box, position: Position, work: Box, head: ?u32) bool {
    return self.showKind(server, id, anchor, position, work, head, false);
}

pub fn showKind(self: *Menu, server: *anyopaque, id: u64, anchor: Box, position: Position, work: Box, head: ?u32, grid_mode: bool) bool {
    var state: native.struct_desktop_window_state = .{};
    if (!native.desktop_window_state(server, id, &state)) return false;
    self.* = .{ .open = true, .id = id, .anchor = anchor, .position = position, .state = state, .xdg = head != null, .head = head orelse 0, .xdg_work = work };
    if (grid_mode) {
        self.grid = Grid.init(anchor, work) orelse {
            self.dismiss();
            return false;
        };
        const box = self.grid.?.frame.box;
        self.box = .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
        return true;
    }
    self.rows = .init(.{
        .tiling = if (state.tiling) .{
            .can_toggle = state.can_float,
            .floats = state.floats,
            .app = if (state.can_save) .{ .saved = if (state.app_choice == 0) null else state.app_choice > 0 } else null,
        } else null,
    });
    self.layout(work);
    return self.open;
}

pub fn valid(self: *const Menu, server: *anyopaque) bool {
    var state: native.struct_desktop_window_state = .{};
    return native.desktop_window_state(server, self.id, &state) and std.meta.eql(state, self.state);
}

pub fn dismiss(self: *Menu) void {
    self.* = .{};
}

pub fn layout(self: *Menu, panel_work: Box) void {
    if (!self.open or self.grid != null) return;
    const work = if (self.xdg) self.xdg_work else panel_work;
    const width = @min(self.rows.width(), work.width);
    const height = model.height(@intCast(self.rows.len));
    if (width < (if (self.xdg) @as(i32, 96) else 2 * model.padding + 1) or height > work.height) return self.dismiss();
    const anchor = self.anchor;
    const gap = 4;
    var y = if (self.xdg) anchor.y + anchor.height + gap else popup_geometry.taskbarPopupY(work, self.position, height, gap);
    if (self.xdg and y + height > work.y + work.height) y = anchor.y - height - gap;
    const next = (if (self.xdg) null else popup_geometry.sideTaskbarPopup(work, self.position, anchor.y, width, height, gap)) orelse Box{
        .x = std.math.clamp(anchor.x, work.x, work.x + work.width - width),
        .y = std.math.clamp(y, work.y, work.y + work.height - height),
        .width = width,
        .height = height,
    };
    if (std.meta.eql(self.box, next)) return;
    self.selected = null;
    self.pressed = null;
    self.pointer = null;
    self.box = next;
}

fn rowRect(self: *const Menu, index: usize) interaction_surface.Rect {
    return .{
        .x = model.padding,
        .y = @floatFromInt(model.padding + @as(i32, @intCast(index)) * (model.row_height + model.gap)),
        .w = @floatFromInt(@max(0, self.box.width - 2 * model.padding)),
        .h = model.row_height,
    };
}

pub fn motion(self: *Menu, x: f64, y: f64, inside: bool) bool {
    if (self.grid) |*grid| return grid.motion(x, y, inside);
    const local: ?[2]f32 = if (inside) .{ @floatCast(x - @as(f64, @floatFromInt(self.box.x))), @floatCast(y - @as(f64, @floatFromInt(self.box.y))) } else null;
    self.pointer = local;
    const hit: ?usize = if (local) |p| for (0..self.rows.len) |i| {
        const rect = self.rowRect(i);
        if (p[0] >= rect.x and p[0] < rect.x + rect.w and p[1] >= rect.y and p[1] < rect.y + rect.h) break i;
    } else null else null;
    const moved = interaction_surface.resampleGlow(self.glow[0..self.rows.len], self.pointer);
    if (self.selected == hit and !moved) return false;
    self.selected = hit;
    return true;
}

fn activate(self: *Menu, server: *anyopaque) void {
    const index = self.selected orelse return;
    const id = self.id;
    const action: native.enum_desktop_window_action = switch (self.rows.items[index]) {
        .float_window, .tile_window => native.WINDOW_TOGGLE_FLOATING,
        .always_on_top => native.WINDOW_TOGGLE_ALWAYS_ON_TOP,
        .close => native.WINDOW_CLOSE,
        .force_close => native.WINDOW_FORCE_CLOSE,
        .always_float_app => native.WINDOW_ALWAYS_FLOAT_APP,
        .always_tile_app => native.WINDOW_ALWAYS_TILE_APP,
        .forget_app => native.WINDOW_FORGET_APP,
    };
    const current = self.valid(server);
    self.dismiss();
    if (current) native.desktop_window_action(server, id, action);
}

/// A row acts on the release, not on the press as in Classic: the seat takes
/// no window action while a button is held.
pub fn button(self: *Menu, server: *anyopaque, code: u32, down: bool) void {
    if (self.grid) |*grid| return grid.button(self, server, code, down);
    if (!down) {
        const armed = self.pressed orelse return;
        self.pressed = null;
        if (self.selected == armed) self.activate(server);
        return;
    }
    const point = self.pointer orelse return self.dismiss();
    switch (picker_input.press(Box{ .width = self.box.width, .height = self.box.height }, point[0], point[1], code)) {
        .dismiss => self.dismiss(),
        .ignore => {},
        .inspect => self.pressed = self.selected,
    }
}

pub fn key(self: *Menu, server: *anyopaque, sym: u32) void {
    if (self.grid) |*grid| return grid.key(self, server, sym);
    switch (picker_input.key(sym)) {
        .dismiss => self.dismiss(),
        .activate => self.activate(server),
        .step => |down| self.selected = picker_input.step(self.selected, 0, self.rows.len, self.rows.len, down).selected,
        .ignore => {},
    }
}

pub fn backdrop(self: *const Menu) native.struct_native_backdrop {
    if (!self.frosted) return .{};
    return .{ .sigma = material.window_menu.blur, .saturation = material.blur_saturation, .radius = ui.theme.global.popup_radius };
}

/// The tint lies under the edge too, as Classic's material does.
fn paintBackground(self: *const Menu, renderer: *ui.paint.Renderer, width: f32, height: f32) void {
    const frame = @import("preview_frame.zig");
    if (!self.frosted) return frame.paintBody(renderer, width, height, 1);
    const palette = renderer.palette.?;
    var tint = palette.popup_bg orelse palette.window_bg;
    tint[3] = material.window_menu.tint;
    renderer.fillRect(0, 0, width, height, .{ .color = tint, .radius = palette.popup_radius });
    frame.paintEdge(renderer, width, height, .{ 0, 0, 0, 0 });
}

pub fn paint(self: *Menu, pixels: [*c]u32) bool {
    return self.paintAtScale(pixels, self.box.width, self.box.height, 1);
}

pub fn paintAtScale(self: *Menu, ptr: [*c]u32, width: i32, height: i32, scale: f32) bool {
    if (!self.open or width <= 0 or height <= 0) return false;
    const pixels = ptr[0..@intCast(width * height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, width, height, scale);
    renderer.palette = ui.theme.global;
    const menu_width: f32 = @floatFromInt(self.box.width);
    self.paintBackground(&renderer, menu_width, @floatFromInt(self.box.height));
    if (self.grid) |*grid| {
        grid.paint(&renderer, self.state);
        return true;
    }
    for (self.rows.slice(), 0..) |action, i| {
        const rect = self.rowRect(i);
        self.glow[i].rect = rect;
        var row: model.Row = .of(action, self.state.always_on_top);
        row.hovered = self.selected == i;
        row.separator = i > 0;
        row.glow = interaction_surface.glowEntrySample(&self.glow[i], self.pointer);
        model.paintRow(&renderer, menu_width, rect, row);
    }
    return true;
}

pub fn snapshot(self: *const Menu, allocator: std.mem.Allocator) ?ui.client_inspection.MenuState {
    if (self.grid != null) return null;
    const rows = allocator.alloc(ui.client_inspection.MenuRow, self.rows.len) catch return null;
    for (rows, self.rows.slice(), 0..) |*row, action, i| {
        const rect = self.rowRect(i);
        row.* = .{
            .id = @tagName(action),
            .rect = .{ .x = @as(f64, @floatFromInt(self.box.x)) + rect.x, .y = @as(f64, @floatFromInt(self.box.y)) + rect.y, .w = rect.w, .h = rect.h },
            .enabled = true,
        };
    }
    return .{ .kind = "window_menu", .rows = rows };
}
