//! Paint the shared gutter as chrome, not as a sliver of wallpaper.
//! The in-frame rim and the resize hit area still take their own input.
const std = @import("std");
const Top = @import("../Toplevel.zig");
const Server = @import("../Server.zig");
const sn = @import("../node.zig");
const scrolling = @import("../scroll_tiling.zig");
const scroll = @import("../scroll_layout.zig");
const seam = @import("../scroll_resize_seam.zig");
const col = @import("../color.zig");
const projection = @import("../projection.zig");
const theme = @import("ui").theme;

const Line = struct {
    box: scroll.Box,
    vertical: bool,
    base: *sn.Rect,
    glow: [3]*sn.Rect,
    last_axis: i32 = 0,
    last_strength: u8 = 0,
};

pub const State = struct {
    tree: ?*sn.Tree = null,
    lines: [2]?Line = @splat(null),
};

fn create(top: *Top, box: scroll.Box, vertical: bool) !Line {
    const state = &top.resize_seam_visual;
    const tree = state.tree orelse blk: {
        const layer = try top.frame_tree.createSceneTree();
        errdefer layer.node.destroy();
        if (!projection.setTreeUnclipped(&layer.node, true) or !projection.setTreeInert(&layer.node, true))
            return error.OutOfMemory;
        state.tree = layer;
        break :blk layer;
    };
    const transparent = col.Straight.fromRgba(.{ 0, 0, 0, 0 }).premultiply();
    const base = try col.createRect(tree, 1, 1, transparent);
    errdefer base.node.destroy();
    var glow: [3]*sn.Rect = undefined;
    var count: usize = 0;
    errdefer for (glow[0..count]) |rect| rect.node.destroy();
    for (&glow) |*rect| {
        rect.* = try col.createRect(tree, 1, 1, transparent);
        count += 1;
    }
    return .{ .box = box, .vertical = vertical, .base = base, .glow = glow };
}

pub fn hide(top: *Top) void {
    if (top.resize_seam_visual.tree) |tree| tree.node.setEnabled(false);
}

fn blend(base: [4]f32, over: [4]f32, amount: f32) col.Premul {
    const mix = std.math.clamp(amount, 0, 1);
    return col.Straight.fromRgba(.{
        base[0] + (over[0] - base[0]) * mix,
        base[1] + (over[1] - base[1]) * mix,
        base[2] + (over[2] - base[2]) * mix,
        1, // The gutter at zero gap must not show the wallpaper.
    }).premultiply();
}

fn set(rect: *sn.Rect, box: scroll.Box, color: col.Premul) void {
    rect.node.setPosition(box.x, box.y);
    rect.setSize(box.width, box.height);
    col.setRect(rect, color);
    rect.node.setEnabled(true);
}

fn paint(top: *Top, line: *Line, force: bool) void {
    const tokens = theme.global;
    const background = tokens.window_bg;
    const fill = tokens.window_band_fill orelse tokens.window_fg;
    const resting = tokens.window_band_fill orelse [4]f32{ fill[0], fill[1], fill[2], 0.17 };
    const accent = tokens.window_band_hover orelse tokens.accent;
    const box = line.box;
    const base = blend(background, fill, resting[3]);
    if (force) set(line.base, box, base);

    const input = &top.server.input;
    const p = top.frameLocal(input.cursor.x, input.cursor.y);
    const axis = if (line.vertical) p.y else p.x;
    const across = if (line.vertical) p.x else p.y;
    const start: f64 = @floatFromInt(if (line.vertical) box.y else box.x);
    const end = start + @as(f64, @floatFromInt(if (line.vertical) box.height else box.width));
    const across_start: f64 = @floatFromInt(if (line.vertical) box.x else box.y);
    const across_end = across_start + @as(f64, @floatFromInt(if (line.vertical) box.width else box.height));
    const along_distance = @max(0, @max(start - axis, axis - end));
    const across_distance = @max(0, @max(across_start - across, across - across_end));
    const reach: f64 = @max(1, @as(f64, tokens.border_glow_reach) * top.chromeDensity());
    const nearness: f32 = @floatCast(std.math.clamp(1 - @sqrt(along_distance * along_distance + across_distance * across_distance) / reach, 0, 1));
    const strength = nearness * nearness * (3 - 2 * nearness);
    const axis_px: i32 = @intFromFloat(@round(axis));
    const level: u8 = @intFromFloat(@round(strength * 64));
    if (!force and line.last_strength == level and (level == 0 or line.last_axis == axis_px)) return;
    line.last_axis = axis_px;
    line.last_strength = level;
    const length: f64 = @max(4, @as(f64, tokens.border_glow_length) * top.chromeDensity());
    for (line.glow, [_]f64{ 0.5, 0.32, 0.15 }, [_]f32{ 0.20, 0.42, 0.78 }) |rect, radius, brightness| {
        const low: i32 = @intFromFloat(@max(start, @floor(@as(f64, @floatFromInt(axis_px)) - radius * length)));
        const high: i32 = @intFromFloat(@min(end, @ceil(@as(f64, @floatFromInt(axis_px)) + radius * length)));
        if (strength < 0.01 or high <= low) {
            rect.node.setEnabled(false);
            continue;
        }
        const part: scroll.Box = if (line.vertical)
            .{ .x = box.x, .y = low, .width = box.width, .height = high - low }
        else
            .{ .x = low, .y = box.y, .width = high - low, .height = box.height };
        set(rect, part, blend(base.rgba, accent, brightness * accent[3] * @as(f32, @floatFromInt(level)) / 64));
    }
}

pub fn sync(top: *Top) void {
    if (top.auto_target == null or !scrolling.isMember(top) or top.maximized or top.fullscreen or
        !top.hasServerDecorations() or @import("../chrome.zig").controlBand() == 0)
    {
        hide(top);
        return;
    }
    const strip = &top.server.world.workspaces.tiler.strips[top.workspace_id - 1];
    const key = @import("../auto_tiling.zig").key(top);
    const frame = strip.rectangle(key) orelse return hide(top);
    if (top.chrome_width != frame.width or top.chrome_height != frame.height) return hide(top);

    const state = &top.resize_seam_visual;
    for ([_]bool{ true, false }, &state.lines) |along, *slot| {
        if (seam.trailingLine(strip, key, along)) |world| {
            var box = world;
            box.x -= frame.x;
            box.y -= frame.y;
            const vertical = (strip.direction == .horizontal) == along;
            if (slot.* == null) slot.* = create(top, box, vertical) catch continue;
            const line = &slot.*.?;
            line.box = box;
            line.vertical = vertical;
            paint(top, line, true);
        } else if (slot.*) |line| {
            line.base.node.setEnabled(false);
            for (line.glow) |rect| rect.node.setEnabled(false);
        }
    }
    if (state.tree) |tree| tree.node.setEnabled(true);
}

pub fn pointerMoved(server: *Server) void {
    if (!@import("../chrome.zig").border_controls) return;
    var windows = server.world.toplevels.iterator(.forward);
    while (windows.next()) |top| {
        const state = &top.resize_seam_visual;
        if (state.tree == null or !state.tree.?.node.enabled or !@import("../workspaces.zig").visible(top)) continue;
        for (&state.lines) |*slot| if (slot.*) |*line| {
            if (line.base.node.enabled) paint(top, line, false);
        };
    }
}
