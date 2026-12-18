//! The one button in Border mode. Keep it clear of the rim hit zones, without
//! adding a titlebar or changing the client's frame extents.
const std = @import("std");
const Toplevel = @import("../Toplevel.zig");
const chrome = @import("../chrome.zig");
const sn = @import("../node.zig");
const ui = @import("ui");
const Color = @import("../chrome_paint.zig").Color;
const PanelBuffer = @import("../panel_buffer.zig").PanelBuffer;

pub const State = struct {
    node: ?*sn.Buffer = null,
    bounds: ?chrome.Rect = null,
    paint: ?Paint = null,
};

const Paint = struct {
    side: i32,
    scale: f32,
    glyph: i32,
    radius: f32,
    hover_fill: [4]f32,
    ink: [4]f32,
};

pub fn sync(top: *Toplevel) !void {
    const state = &top.border_close;
    const bounds = layout(top) orelse {
        state.bounds = null;
        if (state.node) |node| node.node.setEnabled(false);
        return;
    };

    const tokens = &ui.theme.global;
    const side: f32 = @floatFromInt(bounds.w);
    const paint: Paint = .{
        .side = bounds.w,
        .scale = top.render_scale,
        .glyph = @min(top.chromeMetrics().iconSize(), @max(1, bounds.w - 2)),
        .radius = ui.window_chrome.cornerRadius(tokens.chrome_round_buttons, side, side, tokens.radius),
        .hover_fill = if (top.hovered_control == .close) ui.theme.shellPalette().surface_hover else @splat(0),
        .ink = tokens.window_fg,
    };
    const node = state.node orelse blk: {
        const node = try top.frame_tree.createSceneBuffer(null);
        node.node.setEnabled(false);
        node.point_accepts_input = Toplevel.chromeAcceptsInput;
        @import("../scene_data.zig").SceneData.attach(&top.chrome_data, &node.node);
        node.setFilterMode(.bilinear);
        node.setOpacity(top.titlebar_buffer.opacity);
        state.node = node;
        break :blk node;
    };
    if (state.paint == null or !std.meta.eql(state.paint.?, paint)) {
        const buffer = try PanelBuffer.createUnpooled(paint.side, paint.side, paint.scale);
        defer buffer.base.drop();
        paintButton(buffer, paint);
        node.setBuffer(&buffer.base);
        node.setDestSize(bounds.w, bounds.h);
        state.paint = paint;
    }
    node.node.setPosition(bounds.x, bounds.y);
    node.node.raiseToTop();
    state.bounds = bounds;
    node.node.setEnabled(true);
}

fn paintButton(buffer: *PanelBuffer, paint: Paint) void {
    var renderer = ui.paint.Renderer.init(buffer.pixels, buffer.width, buffer.height, paint.scale);
    const side: f32 = @floatFromInt(paint.side);
    if (paint.hover_fill[3] > 0) renderer.fillRect(0, 0, side, side, .{ .color = paint.hover_fill, .radius = paint.radius });

    const ink = Color.fromRgba(paint.ink);
    const center = @as(f32, @floatFromInt(buffer.width)) / 2;
    const span = center * 2 * @as(f32, @floatFromInt(paint.glyph)) / side;
    const stride: usize = @intCast(buffer.width);
    for (buffer.pixels, 0..) |*pixel, index| {
        const dx = @as(f32, @floatFromInt(index % stride)) + 0.5 - center;
        const dy = @as(f32, @floatFromInt(index / stride)) + 0.5 - center;
        const coverage = ui.window_chrome.sizedCloseIconCoverage(dx, dy, span);
        if (coverage > 0) pixel.* = ink.scaled(coverage).over(Color.fromPremultiplied(pixel.*)).argb();
    }
}

/// The visible rectangle is retained for picking and inspection. Use existing
/// header space when possible; otherwise float the button just inside the rim.
fn layout(top: *Toplevel) ?chrome.Rect {
    if (!chrome.border_controls or !top.hasServerDecorations() or top.rail.parked) return null;

    const border = chrome.frameBorder();
    const metrics = top.chromeMetrics();
    const icon = chrome.iconRect(0, metrics);
    const padding = @max(2, metrics.length(4));
    const header = top.titlebarHeight();
    const vertical = top.verticalChrome();
    const top_tabs = top.hasTabStrip() and !top.sideTabs();
    const header_room = header - border - padding;
    const in_header = (!vertical or top_tabs) and header_room >= 16;
    const preferred_side = @max(20, icon.w + 2 * padding);
    const side = @min(if (in_header) @min(preferred_side, header_room) else preferred_side, @min(top.chrome_width, top.chrome_height) - 2 * (border + padding));
    if (side < 12) return null;
    const hover_header: i32 = if (vertical and top.rail.visibility == .on_hover)
        @import("ui").widgets.title_rail.header_height
    else
        0;
    const icon_row = icon.y - @divTrunc(side - icon.h, 2);
    const y = if (in_header) std.math.clamp(icon_row, border, header - side) else @max(@max(border, header), hover_header) + padding;
    if (y + side > top.chrome_height - border) return null;

    const rail = top.railLayout();
    // Top tabs with a side rail end where the rail begins. For a side tab
    // strip, stay in the adjacent client area rather than covering any tabs.
    const avoid_rail = top.hasRail() and (!in_header or vertical);
    const rail_right = border + if (avoid_rail and !rail.left) rail.width else @as(i32, 0);
    const left = if (avoid_rail and rail.left) rail.width else border;
    var right = rail_right;
    if (top.shapePolygon(top.chrome_width, top.chrome_height)) |polygon| {
        const insets = ui.window_shape.rowInsets(polygon, @floatFromInt(top.chrome_width), @floatFromInt(y), @floatFromInt(y + side));
        right = @max(right, insets.right + chrome.outerBorder());
    }
    const mirrored_inset = icon.x - @divTrunc(side - icon.w, 2);
    const x = top.chrome_width - @max(right + padding, mirrored_inset) - side;
    if (x < left + padding) return null;
    return .{ .x = x, .y = y, .w = side, .h = side };
}
