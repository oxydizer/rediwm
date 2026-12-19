//! The control band of border window controls (docs/plans/border-window-
//! controls.md): a second ring inside the window's outline, between the
//! inner border and the client. At rest it is one continuous beveled ring;
//! only the segment under the pointer (of the eight `chromeHitAt` reports)
//! shows, sunk into a groove. Painted as four perimeter strips like
//! `inner_border.zig`; a strip repaints only when a segment it touches
//! changes state, so hovering along an edge redraws one strip.
const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const sn = @import("../node.zig");
const chrome = @import("../chrome.zig");
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;
const window_commands = @import("../window_commands.zig");
const ui = @import("ui");
const Rect = ui.window_chrome.Rect;
const Slot = ui.window_chrome.Slot;
const log = std.log.scoped(.control_band);

const Edge = enum { top, bottom, left, right };
const edges = [_]Edge{ .top, .bottom, .left, .right };

/// The segments a strip shows, in order along it.
fn stripSlots(edge: Edge) [3]Slot {
    return switch (edge) {
        .top => .{ .top_left, .top, .top_right },
        .bottom => .{ .bottom_left, .bottom, .bottom_right },
        .left => .{ .top_left, .left, .bottom_left },
        .right => .{ .top_right, .right, .bottom_right },
    };
}

const SlotSet = std.EnumSet(Slot);

/// What a strip's pixels depend on. Per strip, so a hover change repaints
/// only the strips that show that segment.
const Memo = struct {
    width: i32,
    height: i32,
    scale: f32,
    radius: f32,
    shape: u64,
    ring: i32,
    border: i32,
    fill: [4]f32,
    hover_color: [4]f32,
    active_color: [4]f32,
    rest_relief: ui.theme.Relief,
    hover_relief: ui.theme.Relief,
    relief_depth: f32,
    light_angle: f32,
    relief_dark: [4]f32,
    relief_light: [4]f32,
    hover: ?Slot,
    pressed: ?Slot,
    active: ?Slot,
    /// The hovered or pressed segment when it can do nothing for this window
    /// now: it shows as unavailable instead of lighting up.
    disabled: ?Slot,
    disabled_color: [4]f32,

    /// This memo as one strip sees it: segment states off that strip drop out.
    fn forEdge(memo: Memo, edge: Edge) Memo {
        var seen = memo;
        const shown = SlotSet.initMany(&stripSlots(edge));
        inline for (.{ "hover", "pressed", "active", "disabled" }) |field| {
            if (@field(seen, field)) |slot| {
                if (!shown.contains(slot)) @field(seen, field) = null;
            }
        }
        return seen;
    }
};

pub const State = struct {
    layer: ?*sn.Tree = null,
    nodes: [4]?*sn.Buffer = @splat(null),
    memos: [4]?Memo = @splat(null),

    fn createStrip(state: *State, frame: *sn.Tree) !*sn.Buffer {
        // Keep the strips above the titlebar and any existing rail overlays.
        // Their masks leave the client and the frame's other rings clear.
        const layer = state.layer orelse blk: {
            const layer = try frame.createSceneTree();
            state.layer = layer;
            break :blk layer;
        };
        const node = try layer.createSceneBuffer(null);
        node.point_accepts_input = struct {
            fn accepts(_: *sn.Buffer, _: *f64, _: *f64) callconv(.c) bool {
                return false;
            }
        }.accepts;
        node.setFilterMode(.bilinear);
        return node;
    }

    pub fn placeRailOverlay(state: *const State, node: *sn.Node) void {
        // A tab strip can appear after its window's control band.
        if (state.layer) |layer| node.placeBelow(&layer.node);
    }
};

pub fn setBandHover(toplevel: *Toplevel, slot: ?Slot) void {
    if (toplevel.band_hover == slot) return;
    toplevel.band_hover = slot;
    // A strip snap costs a trial layout: asked once per segment entered.
    toplevel.band_hover_disabled = if (slot) |hovered| window_commands.forBorderSlot(toplevel, hovered) == null else false;
    sync(toplevel);
}

pub fn setBandPressed(toplevel: *Toplevel, slot: ?Slot) void {
    if (toplevel.band_pressed == slot) return;
    toplevel.band_pressed = slot;
    sync(toplevel);
}

fn sync(toplevel: *Toplevel) void {
    syncControlBand(toplevel) catch |err| log.warn("could not paint the control band: {}", .{err});
    toplevel.server.scheduleFrames();
}

/// The segment whose click restores the window: the one for its layout.
fn activeSlot(toplevel: *Toplevel) ?Slot {
    return switch (toplevel.layout()) {
        .maximized => .top,
        .tiled => |tile| switch (tile) {
            .left => .left,
            .right => .right,
            .top_left => .top_left,
            .top_right => .top_right,
            .bottom_left => .bottom_left,
            .bottom_right => .bottom_right,
        },
        .floating, .automatic => null,
    };
}

/// The segment under the pointer or a press when it has no command for the
/// window now. A press starts on the hovered segment, so one answer serves
/// both; at rest the band shows no segments.
fn disabledSlot(toplevel: *const Toplevel) ?Slot {
    const slot = toplevel.band_pressed orelse toplevel.band_hover orelse return null;
    return if (toplevel.band_hover_disabled) slot else null;
}

pub fn syncControlBand(toplevel: *Toplevel) !void {
    const state = &toplevel.control_band;
    const band = chrome.controlBand();
    if (!chrome.shapes or band == 0 or !toplevel.hasServerDecorations() or toplevel.isFullscreen()) {
        for (state.nodes) |node| if (node) |item| item.node.setEnabled(false);
        state.memos = @splat(null);
        return;
    }
    const tokens = ui.theme.global;
    const accent = tokens.accent;
    const memo: Memo = .{
        .width = toplevel.chrome_width,
        .height = toplevel.chrome_height,
        .scale = toplevel.render_scale,
        .radius = toplevel.cornerRadius(),
        .shape = toplevel.shapeKey(),
        .ring = chrome.outerBorder() + chrome.innerBorder(),
        .border = chrome.frameBorder(),
        .fill = tokens.window_band_fill orelse withAlpha(tokens.window_fg, 0.06),
        .hover_color = tokens.window_band_hover orelse withAlpha(accent, 0.4),
        .active_color = withAlpha(accent, std.math.clamp(tokens.window_band_active_alpha, 0, 1)),
        .rest_relief = tokens.window_band_relief,
        .hover_relief = tokens.window_band_hover_relief,
        .relief_depth = tokens.relief_depth,
        .light_angle = tokens.relief_light_angle,
        .relief_dark = tokens.relief_dark,
        .relief_light = tokens.relief_light,
        .hover = toplevel.band_hover,
        .pressed = toplevel.band_pressed,
        .active = activeSlot(toplevel),
        .disabled = disabledSlot(toplevel),
        .disabled_color = withAlpha(tokens.window_fg, 0.12),
    };
    var stale: std.EnumSet(Edge) = .empty;
    for (edges, state.memos) |edge, previous| {
        const old = previous orelse {
            stale.insert(edge);
            continue;
        };
        if (!std.meta.eql(old, memo.forEdge(edge))) stale.insert(edge);
    }
    if (stale.count() > 0) try repaint(toplevel, memo, stale);
    for (state.nodes) |node| if (node) |item| item.setOpacity(toplevel.shape_opacity);
}

fn repaint(toplevel: *Toplevel, memo: Memo, stale: std.EnumSet(Edge)) !void {
    const state = &toplevel.control_band;
    const polygon = toplevel.shapePolygon(memo.width, memo.height);
    for (edges, &state.nodes, &state.memos, strips(memo, polygon)) |edge, *slot, *previous, box| {
        if (!stale.contains(edge)) continue;
        const seen = memo.forEdge(edge);
        previous.* = seen;
        if (box.w <= 0 or box.h <= 0) {
            if (slot.*) |node| node.node.setEnabled(false);
            continue;
        }
        if (slot.* == null) slot.* = try state.createStrip(toplevel.frame_tree);
        const node = slot.*.?;
        const buffer = try PanelBuffer.createUnpooled(box.w, box.h, memo.scale);
        defer buffer.base.drop();
        paint(buffer, seen, polygon, box);
        node.setBuffer(&buffer.base);
        node.setDestSize(box.w, box.h);
        node.node.setPosition(box.x, box.y);
        node.node.setEnabled(true);
    }
}

/// Top and bottom run the full width; the sides fill in between. Each is as
/// deep as the frame border plus the corner's curve or cut, so every part of
/// the band lies in one strip (the same reach as `inner_border.zig`).
fn strips(memo: Memo, polygon: ?ui.window_shape.Resolved) [4]Rect {
    const w: f64 = @floatFromInt(memo.width);
    const h: f64 = @floatFromInt(memo.height);
    var reach: f64 = @min(memo.radius, @min(w, h) / 2);
    if (polygon) |shape| {
        reach = 0;
        for (shape.points[0..shape.count], 0..) |from, i| {
            const to = shape.points[(i + 1) % shape.count];
            const edge_reach = @min(@max(from[0], to[0]), @max(w - from[0], w - to[0]), @max(from[1], to[1]), @max(h - from[1], h - to[1]));
            reach = @max(reach, edge_reach);
        }
    }
    const depth: i32 = @intFromFloat(@ceil(reach + @as(f64, @floatFromInt(memo.border)) + 1));
    const sy = @min(depth, @divTrunc(memo.height + 1, 2));
    const sx = @min(depth, @divTrunc(memo.width + 1, 2));
    const bottom = @min(depth, memo.height - sy);
    const right = @min(depth, memo.width - sx);
    return .{
        .{ .x = 0, .y = 0, .w = memo.width, .h = sy },
        .{ .x = 0, .y = memo.height - bottom, .w = memo.width, .h = bottom },
        .{ .x = 0, .y = sy, .w = sx, .h = memo.height - sy - bottom },
        .{ .x = memo.width - right, .y = sy, .w = right, .h = memo.height - sy - bottom },
    };
}

fn withAlpha(rgba: [4]f32, alpha: f32) [4]f32 {
    return .{ rgba[0], rgba[1], rgba[2], rgba[3] * alpha };
}

fn color(rgba: [4]f32) ui.text.Color {
    return .{ .r = rgba[0], .g = rgba[1], .b = rgba[2], .a = rgba[3] };
}

fn paint(buffer: *PanelBuffer, memo: Memo, polygon: ?ui.window_shape.Resolved, box: Rect) void {
    paintPixels(buffer.pixels, @intCast(buffer.width), @intCast(buffer.height), memo, polygon, box);
}

/// How bright a bevel is: -1 fully in shadow, 1 fully lit, for a point at
/// `across` (-1 at the ring's outer edge, 1 at its inner edge) whose outline
/// normal points along (`nx`, `ny`). A raised ring faces out on its outer
/// half and in on its inner half; a groove the other way round.
fn bevel(relief: ui.theme.Relief, across: f32, nx: f32, ny: f32, light_x: f32, light_y: f32) f32 {
    const facing: f32 = switch (relief) {
        .flat => return 0,
        .raised => -across,
        .inset => across,
    };
    return std.math.clamp(facing * (nx * light_x + ny * light_y), -1, 1);
}

/// `pixels` is `width` × `height` device pixels covering `box`.
fn paintPixels(pixels: []u32, width: usize, height: usize, memo: Memo, polygon: ?ui.window_shape.Resolved, box: Rect) void {
    @memset(pixels, 0);
    const scale = memo.scale;
    const ring: f32 = @floatFromInt(memo.ring);
    const border: f32 = @floatFromInt(memo.border);
    // The band's own ring, a pixel clear of the outer ring and of the client
    // so the two read as concentric rings.
    const middle = (ring + border) / 2;
    const half = @max(0.75, (border - ring) / 2 - 1);
    const sculpted = memo.relief_depth > 0;
    const radians = memo.light_angle * (std.math.pi / 180.0);
    const light_x = @cos(radians);
    const light_y = -@sin(radians);
    // Theme relief colors are tuned for soft shadows around controls; a
    // bevel a few pixels wide needs them stronger to read.
    const dark = withAlpha(memo.relief_dark, 1.3);
    const light = withAlpha(memo.relief_light, 4);
    const outline = struct {
        fn at(shape: ?ui.window_shape.Resolved, m: Memo, x: f32, y: f32) f32 {
            if (shape) |polygon_shape| return @floatCast(ui.window_shape.sdPolygon(polygon_shape, x, y));
            return ui.sdf.sdRoundedBox(x, y, 0, 0, @floatFromInt(m.width), @floatFromInt(m.height), m.radius);
        }
    }.at;
    for (0..height) |dy| {
        const py = (@as(f32, @floatFromInt(dy)) + 0.5) / scale + @as(f32, @floatFromInt(box.y));
        for (0..width) |dx| {
            const px = (@as(f32, @floatFromInt(dx)) + 0.5) / scale + @as(f32, @floatFromInt(box.x));
            const distance = outline(polygon, memo, px, py);
            const depth = -distance;
            const coverage = ui.sdf.coverage((@abs(depth - middle) - half) * scale);
            if (coverage <= 0) continue;
            const slot = ui.window_chrome.bandSlotAt(memo.width, memo.height, memo.border, px, py) orelse continue;
            const pixel = &pixels[dy * width + dx];
            ui.text.blendPixel(pixel, color(memo.fill), coverage);
            const acts = memo.disabled != slot;
            if (!acts) ui.text.blendPixel(pixel, color(memo.disabled_color), coverage);
            if (acts and memo.active == slot) ui.text.blendPixel(pixel, color(memo.active_color), coverage);
            const hovered = acts and memo.hover == slot;
            const pressed = acts and memo.pressed == slot;
            if (hovered or pressed) {
                var tint = memo.hover_color;
                if (pressed) tint[3] = @min(1, tint[3] * 1.5);
                ui.text.blendPixel(pixel, color(tint), coverage);
            }
            if (!sculpted) continue;
            const relief = if (hovered or pressed) memo.hover_relief else memo.rest_relief;
            // The outline's outward normal, from the distance field.
            const step = 0.5 / scale;
            var nx = outline(polygon, memo, px + step, py) - outline(polygon, memo, px - step, py);
            var ny = outline(polygon, memo, px, py + step) - outline(polygon, memo, px, py - step);
            const length = @sqrt(nx * nx + ny * ny);
            if (length <= 0) continue;
            nx /= length;
            ny /= length;
            const across = std.math.clamp((depth - middle) / half, -1, 1);
            const strength: f32 = if (pressed) 1.4 else 1;
            const shade = bevel(relief, across, nx, ny, light_x, light_y) * strength;
            if (shade > 0) ui.text.blendPixel(pixel, color(light), @min(1, shade) * coverage);
            if (shade < 0) ui.text.blendPixel(pixel, color(dark), @min(1, -shade) * coverage);
        }
    }
}


test "window control band stays above early and late rail overlays without picking input" {
    const Fixture = struct {
        extern fn rediwm_node_at(node: *sn.Node, x: f64, y: f64, nx: *f64, ny: *f64) ?*sn.Node;
    };
    const fixture = try sn.TestScene.create();
    defer fixture.destroy();
    const frame = &fixture.nodes.tree;
    var state: State = .{};
    const titlebar = try frame.createSceneBuffer(null);
    const early_tabs = try frame.createSceneBuffer(null);
    state.placeRailOverlay(&early_tabs.node);
    const strip = try state.createStrip(frame);
    const late_tabs = try frame.createSceneBuffer(null);
    state.placeRailOverlay(&late_tabs.node);

    var nodes = frame.children.iterator(.forward);
    try std.testing.expectEqual(&titlebar.node, nodes.next().?);
    try std.testing.expectEqual(&early_tabs.node, nodes.next().?);
    try std.testing.expectEqual(&late_tabs.node, nodes.next().?);
    try std.testing.expectEqual(&state.layer.?.node, nodes.next().?);
    try std.testing.expect(nodes.next() == null);

    for ([_]*sn.Buffer{ titlebar, early_tabs, strip, late_tabs }) |node| node.setDestSize(100, 10);
    var sx: f64 = 0;
    var sy: f64 = 0;
    try std.testing.expectEqual(&late_tabs.node, Fixture.rediwm_node_at(&frame.node, 50, 3, &sx, &sy).?);
    late_tabs.node.setEnabled(false);
    try std.testing.expectEqual(&early_tabs.node, Fixture.rediwm_node_at(&frame.node, 50, 3, &sx, &sy).?);
}
