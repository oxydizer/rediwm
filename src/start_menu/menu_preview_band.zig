//! The Start thumbnail's control band uses the compositor's real band
//! geometry and command policy. The preview never makes its own tiling rules.
const std = @import("std");
const ui = @import("ui");
const commands = @import("../window_commands.zig");
const StartMenu = @import("StartMenu.zig");
const Toplevel = @import("../Toplevel.zig");
const Widget = ui.layout.Widget;
const Slot = ui.window_chrome.Slot;

pub const width: i32 = 6;
pub const Target = struct { id: u64, slot: Slot };
const Hit = struct { target: Target, available: bool };

pub fn enabled(menu: *const StartMenu) bool {
    // Preview rims are independent of the desktop window control style.
    return menu.mode == .start;
}

fn eligible(window: *Toplevel) bool {
    // Keep the card's rim after minimizing; the bottom segment restores it.
    return @import("menu_windows.zig").listed(window) and window.hasServerDecorations();
}

fn slotAt(w: i32, h: i32, radius: f32, x: f32, y: f32) ?Slot {
    const slot = ui.window_chrome.bandSlotAt(w, h, width, x, y) orelse return null;
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    if (ui.sdf.sdRoundedBox(x, y, 0, 0, wf, hf, @min(radius, @min(wf, hf) / 2)) > 0) return null;
    return slot;
}

fn hitAt(menu: *StartMenu, x: f32, y: f32) ?Hit {
    if (!enabled(menu) or menu.drill == null or menu.state != .open or
        !menu.slide.settled(ui.anim.nowMs()) or menu.projector.progress(ui.anim.nowMs()) < 1) return null;
    // The ordinary picker already handles viewport clipping, scrollbar
    // ownership and nested Close / Float buttons before their card row.
    const row = ui.input.hitTest(&menu.root, x, y) orelse return null;
    if (row.kind != .row or !std.mem.eql(u8, row.name orelse "", "drill_window")) return null;
    const index = row.kind.row.id;
    if (index >= menu.drill_windows.len) return null;
    const id = menu.drill_windows[index];
    const window = menu.server.findToplevelById(id) orelse return null;
    if (!eligible(window)) return null;
    const w: i32 = @intFromFloat(@floor(row.computed_width));
    const h: i32 = @intFromFloat(@floor(row.computed_height));
    const radius = if (row.kind.row.background) |style| style.radius else 0;
    const slot = slotAt(w, h, radius, x - row.computed_x, y - row.computed_y) orelse return null;
    return .{ .target = .{ .id = id, .slot = slot }, .available = commands.forSlot(window, slot) != null };
}

fn markCard(menu: *StartMenu, target: ?Target) void {
    const want = target orelse return;
    const scroll = menu.resultsScroll() orelse return;
    for (scroll.children) |*row| {
        if (row.kind != .row or !std.mem.eql(u8, row.name orelse "", "drill_window")) continue;
        const index = row.kind.row.id;
        if (index >= menu.drill_windows.len or menu.drill_windows[index] != want.id) continue;
        row.markPaintDirty();
        return;
    }
}

pub fn sync(menu: *StartMenu) void {
    const hit = if (menu.pointer_at) |at| hitAt(menu, at[0], at[1]) else null;
    const hover: ?Target = if (hit) |h| if (h.available) h.target else null else null;
    if (menu.preview_band_press) |held| {
        if (!std.meta.eql(hover, @as(?Target, held))) menu.preview_band_press = null;
    }
    if (std.meta.eql(hover, menu.preview_band_hover)) return;
    markCard(menu, menu.preview_band_hover);
    markCard(menu, hover);
    menu.preview_band_hover = hover;
    menu.requestWidgetRepaint();
}

/// Even a disabled segment consumes the click rather than falling through
/// to the card's activation action.
pub fn press(menu: *StartMenu, x: f32, y: f32, primary: bool) bool {
    const hit = hitAt(menu, x, y) orelse return false;
    if (primary and hit.available) menu.preview_band_press = hit.target;
    return true;
}

pub fn release(menu: *StartMenu, x: f32, y: f32, primary: bool) bool {
    if (!primary) return false;
    const pressed = menu.preview_band_press orelse return false;
    menu.preview_band_press = null;
    const hit = hitAt(menu, x, y) orelse return true;
    if (!hit.available or !std.meta.eql(pressed, hit.target)) return true;
    const window = menu.server.findToplevelById(pressed.id) orelse return true;
    const command = commands.forSlot(window, pressed.slot) orelse return true;
    commands.run(menu.server, window, command);
    @import("menu_windows.zig").windowsChanged(menu);
    return true;
}

pub fn paint(owner: ?*anyopaque, row: *const Widget, renderer: *ui.paint.Renderer) void {
    const menu: *StartMenu = @ptrCast(@alignCast(owner orelse return));
    if (!enabled(menu)) return;
    const index = row.kind.row.id;
    if (index >= menu.drill_windows.len) return;
    const id = menu.drill_windows[index];
    const window = menu.server.findToplevelById(id) orelse return;
    if (!eligible(window)) return;

    const w = @floor(row.computed_width);
    const h = @floor(row.computed_height);
    if (w < 4 * @as(f32, @floatFromInt(width)) or h < 4 * @as(f32, @floatFromInt(width))) return;
    const x = row.computed_x;
    const y = row.computed_y;
    const radius = if (row.kind.row.background) |style| style.radius else 0;
    const accent = (renderer.palette orelse ui.theme.global).accent;
    const rim: ui.layout.RectStyle = .{
        .color = .{ 0, 0, 0, 0 }, .radius = radius, .border_width = 1.25,
        .border_color = .{ accent[0], accent[1], accent[2], accent[3] * 0.65 },
    };
    renderer.fillRect(x, y, w, h, rim);
    const hovered = menu.preview_band_hover orelse return;
    if (hovered.id != id) return;
    var active = rim;
    active.border_width = 3;
    active.border_color = accent;
    // Paint the highlighted part of the same rounded outline. Sample the
    // shared hit policy for each strip so the light matches the click zone.
    const band: f32 = @floatFromInt(width);
    const xs = [_]f32{ 0, w / 4, w * 3 / 4, w };
    const ys = [_]f32{ band, h / 4, h * 3 / 4, h - band };
    const clip = renderer.clip;
    defer renderer.clip = clip;
    for (0..3) |i| {
        for ([_]f32{ 0, h - band }) |sy| {
            segment(renderer, clip, active, x, y, w, h, hovered.slot, .{ .x = xs[i], .y = sy, .w = xs[i + 1] - xs[i], .h = band });
        }
        for ([_]f32{ 0, w - band }) |sx| {
            segment(renderer, clip, active, x, y, w, h, hovered.slot, .{ .x = sx, .y = ys[i], .w = band, .h = ys[i + 1] - ys[i] });
        }
    }
}

fn segment(renderer: *ui.paint.Renderer, clip: ?ui.paint.ClipRect, style: ui.layout.RectStyle, x: f32, y: f32, w: f32, h: f32, slot: Slot, strip: ui.paint.ClipRect) void {
    if (strip.w <= 0 or strip.h <= 0) return;
    if (ui.window_chrome.bandSlotAt(@intFromFloat(w), @intFromFloat(h), width, strip.x + strip.w / 2, strip.y + strip.h / 2) != slot) return;
    renderer.clip = ui.paint.intersectClip(clip, .{ .x = x + strip.x, .y = y + strip.y, .w = strip.w, .h = strip.h });
    renderer.fillRect(x, y, w, h, style);
}

test "Start preview band keeps all eight shared zones and excludes its center" {
    const cases = [_]struct { x: f32, y: f32, slot: Slot }{
        .{ .x = 16, .y = 2, .slot = .top_left },
        .{ .x = 100, .y = 2, .slot = .top },
        .{ .x = 180, .y = 2, .slot = .top_right },
        .{ .x = 2, .y = 50, .slot = .left },
        .{ .x = 197, .y = 50, .slot = .right },
        .{ .x = 16, .y = 97, .slot = .bottom_left },
        .{ .x = 100, .y = 97, .slot = .bottom },
        .{ .x = 180, .y = 97, .slot = .bottom_right },
    };
    for (cases) |c| try std.testing.expectEqual(@as(?Slot, c.slot), slotAt(200, 100, 10, c.x, c.y));
    try std.testing.expect(slotAt(200, 100, 10, 100, 50) == null);
    try std.testing.expect(slotAt(200, 100, 10, 0, 0) == null);
}

test "Start preview minimized window only enables the bottom restore zone" {
    var window: Toplevel = undefined;
    window.minimized = false;
    try std.testing.expect(commands.forSlot(&window, .bottom).? == .minimize);
    window.minimized = true;
    for (std.enums.values(Slot)) |slot| {
        const command = commands.forSlot(&window, slot);
        if (slot == .bottom) {
            try std.testing.expect(command.? == .restore);
        } else {
            try std.testing.expect(command == null);
        }
    }
}
