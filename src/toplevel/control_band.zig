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
const band_ink = ui.control_band_ink;
const log = std.log.scoped(.control_band);

const raster = ui.control_band_raster;
const Edge = raster.Edge;
const edges = raster.edges;
const Memo = raster.Memo;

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
    toplevel.band_hover_disabled = if (slot) |hovered| window_commands.forSlot(toplevel, hovered) == null else false;
    sync(toplevel);
}

/// Whether a drag from the rim moves the window. A tile's rim is a control,
/// not a move handle.
pub fn bandMoves(toplevel: *const Toplevel) bool {
    return toplevel.tile == null and toplevel.auto_target == null;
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
        .backing = tokens.window_bg,
        .fill = tokens.window_band_fill orelse withAlpha(tokens.window_fg, 0.06),
        .hover_color = tokens.window_band_hover orelse withAlpha(accent, 0.4),
        .active_color = withAlpha(accent, std.math.clamp(tokens.window_band_active_alpha, 0, 1)),
        .rest_relief = band_ink.reliefFor(tokens.window_band_relief),
        .hover_relief = band_ink.reliefFor(tokens.window_band_hover_relief),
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
    for (edges, &state.nodes, &state.memos, raster.strips(memo, polygon)) |edge, *slot, *previous, box| {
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

const withAlpha = band_ink.withAlpha;

fn paint(buffer: *PanelBuffer, memo: Memo, polygon: ?ui.window_shape.Resolved, box: Rect) void {
    raster.paintPixels(buffer.pixels, @intCast(buffer.width), @intCast(buffer.height), memo, polygon, box);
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

test "shared band ink matches Classic text blend rounding" {
    for ([_]u32{ 0, 0xff808080, 0x800f2438 }) |background| {
        for ([_]f32{ 0, 0.25, 1 }) |coverage| {
            var wanted = background;
            var got = background;
            const color_value: [4]f32 = .{ 0.25, 0.5, 0.75, 0.4 };
            ui.text.blendPixel(&wanted, .{ .r = color_value[0], .g = color_value[1], .b = color_value[2], .a = color_value[3] }, coverage);
            band_ink.blend(&got, color_value, coverage);
            try std.testing.expectEqual(wanted, got);
        }
    }
}
