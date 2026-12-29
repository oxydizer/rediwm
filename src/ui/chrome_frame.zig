//! Classic frame geometry and perimeter painters shared by compositor hosts.
const std = @import("std");
const theme = @import("theme.zig");
const window_chrome = @import("window_chrome.zig");
const chrome_paint = @import("chrome_paint.zig");
const window_shape = @import("window_shape.zig");
const sdf = @import("sdf.zig");
const text = @import("text.zig");
const rail_widget = @import("widgets/title_rail.zig");
const Rect = window_chrome.Rect;

pub const CloseLayout = struct {
    width: i32,
    height: i32,
    border: i32,
    outer_border: i32,
    metrics: window_chrome.Metrics,
    header: i32,
    vertical: bool,
    top_tabs: bool,
    hover_header: bool,
    has_rail: bool,
    rail: rail_widget.Layout,
    polygon: ?window_shape.Resolved,
};

/// The visible Close box is also its hit rectangle.
pub fn closeLayout(input: CloseLayout) ?Rect {
    const border = input.border;
    const metrics = input.metrics;
    const normal = window_chrome.controlRectFor(input.width, .close, metrics);
    const padding = @max(2, metrics.length(4));
    const header = input.header;
    const vertical = input.vertical;
    const top_tabs = input.top_tabs;
    const header_room = header - border - padding;
    const in_header = (!vertical or top_tabs) and header_room >= 16;
    const preferred_side = normal.w;
    const side = @min(if (in_header) @min(preferred_side, header_room) else preferred_side, @min(input.width, input.height) - 2 * (border + padding));
    if (side < 12) return null;
    const hover_header: i32 = if (vertical and input.hover_header)
        rail_widget.header_height
    else
        0;
    const button_row = normal.y + @divTrunc(normal.h - side, 2);
    const y = if (in_header) std.math.clamp(button_row, border, header - side) else @max(@max(border, header), hover_header) + padding;
    if (y + side > input.height - border) return null;

    const rail = input.rail;
    // Top tabs with a side rail end where the rail begins. For a side tab
    // strip, stay in the adjacent client area rather than covering any tabs.
    const avoid_rail = input.has_rail and (!in_header or vertical);
    const rail_right = border + if (avoid_rail and !rail.left) rail.width else @as(i32, 0);
    const left = if (avoid_rail and rail.left) rail.width else border;
    var right = rail_right;
    if (input.polygon) |polygon| {
        const insets = window_shape.rowInsets(polygon, @floatFromInt(input.width), @floatFromInt(y), @floatFromInt(y + side));
        right = @max(right, insets.right + input.outer_border);
    }
    const normal_inset = input.width - normal.x - normal.w;
    const x = input.width - @max(right + padding, normal_inset) - side;
    if (x < left + padding) return null;
    return .{ .x = x, .y = y, .w = side, .h = side };
}

pub fn paintCloseButton(pixels: []u32, width: i32, raster: *const chrome_paint.Controls) void {
    const clear = chrome_paint.Color.fromRgba(@splat(0));
    const stride: usize = @intCast(width);
    const center = @as(f32, @floatFromInt(width)) / 2;
    const origin = raster.close_btn.centerX() - center / raster.scale;
    for (pixels, 0..) |*pixel, index| {
        const px = origin + (@as(f32, @floatFromInt(index % stride)) + 0.5) / raster.scale;
        const py = origin + (@as(f32, @floatFromInt(index / stride)) + 0.5) / raster.scale;
        pixel.* = raster.paintCloseOnly(clear, px, py).argb();
    }
}

pub const InnerMemo = struct {
    width: i32,
    height: i32,
    scale: f32,
    radius: f32,
    shape: u64,
    maximized: bool,
    outer: i32,
    inner: i32,
    color: [4]f32,
};

pub fn innerStrips(memo: InnerMemo, polygon: ?window_shape.Resolved) [4]Rect {
    const w: f64 = @floatFromInt(memo.width);
    const h: f64 = @floatFromInt(memo.height);
    var reach: f64 = @min(memo.radius, @min(w, h) / 2);
    if (polygon) |polygon_shape| {
        reach = 0;
        for (polygon_shape.points[0..polygon_shape.count], 0..) |from, i| {
            const to = polygon_shape.points[(i + 1) % polygon_shape.count];
            // Every edge is wholly in at least one strip, even a concave
            // title step. Grow that strip by the ring width and AA fringe.
            const edge_reach = @min(@max(from[0], to[0]), @max(w - from[0], w - to[0]), @max(from[1], to[1]), @max(h - from[1], h - to[1]));
            reach = @max(reach, edge_reach);
        }
    }
    const band: i32 = @intFromFloat(@ceil(reach + @as(f64, @floatFromInt(memo.outer + memo.inner)) + 1));
    const sx = @min(band, @divTrunc(memo.width + 1, 2));
    const sy = @min(band, @divTrunc(memo.height + 1, 2));
    const right = @min(band, memo.width - sx);
    const bottom = @min(band, memo.height - sy);
    return .{
        .{ .x = 0, .y = 0, .w = memo.width, .h = sy },
        .{ .x = 0, .y = memo.height - bottom, .w = memo.width, .h = bottom },
        .{ .x = 0, .y = sy, .w = sx, .h = memo.height - sy - bottom },
        .{ .x = memo.width - right, .y = sy, .w = right, .h = memo.height - sy - bottom },
    };
}

pub fn paintInner(pixels: []u32, width: i32, height: i32, memo: InnerMemo, polygon: ?window_shape.Resolved, box: Rect) void {
    const color: text.Color = .{ .r = memo.color[0], .g = memo.color[1], .b = memo.color[2], .a = memo.color[3] };
    const outer: f32 = @floatFromInt(memo.outer);
    const inner: f32 = @floatFromInt(memo.inner);
    const stride: usize = @intCast(width);
    for (0..@intCast(height)) |dy| {
        const py = (@as(f32, @floatFromInt(dy)) + 0.5) / memo.scale + @as(f32, @floatFromInt(box.y));
        var dx: usize = 0;
        while (dx < stride) : (dx += 1) {
            const px = (@as(f32, @floatFromInt(dx)) + 0.5) / memo.scale + @as(f32, @floatFromInt(box.x));
            const distance: f32 = if (polygon) |polygon_shape| @floatCast(window_shape.sdPolygon(polygon_shape, px, py)) else sdf.sdRoundedBox(px, py, 0, 0, @floatFromInt(memo.width), @floatFromInt(memo.height), memo.radius);
            const band_distance = (@abs(distance + outer + inner / 2) - inner / 2) * memo.scale;
            const run = @min(window_shape.saturatedRun(band_distance), stride - dx - 1);
            const coverage = sdf.coverage(band_distance);
            if (coverage > 0) {
                for (dx..dx + run + 1) |x| text.blendPixel(&pixels[dy * stride + x], color, coverage);
            }
            dx += run;
        }
    }
}

// What the window's analytic shadow was last set from (Toplevel.syncShadow).

/// Analytic outline shared by the frame clip and shadow. The presenter converts
/// this data to the renderer's own clip structure.
pub const Outline = struct {
    radii: [4]f64,
    polygon: ?window_shape.Resolved,
    pub fn init(radius: f64, polygon: ?window_shape.Resolved) Outline {
        return .{ .radii = if (polygon == null) @splat(radius) else @splat(0), .polygon = polygon };
    }
};

pub const ShadowGeometry = struct {
    bounds: Rect,
    offset_x: i32,
    offset_y: i32,
    softness: f32,
    color: [4]f32,

    pub fn capture(width: i32, height: i32, tokens: theme.Theme) ShadowGeometry {
        const margin: i32 = @intFromFloat(@ceil(tokens.shadow_size));
        const offset_x: i32 = @intFromFloat(tokens.shadowOffset()[0]);
        const offset_y: i32 = @intFromFloat(tokens.shadowOffset()[1]);
        return .{
            .bounds = .{ .x = -margin + offset_x, .y = -margin + offset_y, .w = width + 2 * margin, .h = height + 2 * margin },
            .offset_x = offset_x,
            .offset_y = offset_y,
            .softness = tokens.shadow_size,
            .color = premul(tokens.shadow, 1),
        };
    }
};

pub fn shadowDisabled(capable: bool, maximized: bool, tokens: theme.Theme) bool {
    return !capable or maximized or tokens.shadow[3] <= 0 or tokens.shadow_size <= 0;
}

pub const Glow = struct {
    x: f64,
    y: f64,
    radius: f64,
    depth: f64,
    color: [4]f32,

    pub fn capture(tokens: theme.Theme, opacity: f32, density: f32, x: f64, y: f64) ?Glow {
        if (!(tokens.border_glow_enabled and opacity * tokens.border_glow[3] >= 0.004)) return null;
        return .{
            .x = x,
            .y = y,
            .radius = @max(0.5 * tokens.border_glow_length * density, 1),
            .depth = @max(tokens.border_glow_depth * density, 0),
            .color = premul(tokens.border_glow, opacity),
        };
    }
};

fn premul(rgba: [4]f32, opacity: f32) [4]f32 {
    return .{ rgba[0] * rgba[3] * opacity, rgba[1] * rgba[3] * opacity, rgba[2] * rgba[3] * opacity, rgba[3] * opacity };
}

pub const ShadowMemo = struct {
    width: i32,
    height: i32,
    radius: f32,
    color: [4]f32,
    softness: f32,
    offset_x: f32,
    offset_y: f32,
    scale: f32,
    disabled: bool,
    /// Which polygon outline the shadow follows (`Toplevel.shapeKey`).
    shape: u64,

    pub fn capture(width: i32, height: i32, radius: f32, scale: f32, disabled: bool, shape: u64) ShadowMemo {
        const tokens = theme.global;
        return .{
            .width = width,
            .height = height,
            .radius = radius,
            .color = tokens.shadow,
            .softness = tokens.shadow_size,
            .offset_x = tokens.shadowOffset()[0],
            .offset_y = tokens.shadowOffset()[1],
            .scale = scale,
            .disabled = disabled,
            .shape = shape,
        };
    }

    pub fn eql(first: ShadowMemo, second: ShadowMemo) bool {
        if (first.disabled != second.disabled) return false;
        if (first.disabled) return true;
        return first.width == second.width and
            first.height == second.height and
            first.radius == second.radius and
            std.mem.eql(f32, &first.color, &second.color) and
            first.softness == second.softness and
            first.offset_x == second.offset_x and
            first.offset_y == second.offset_y and
            first.scale == second.scale and
            first.shape == second.shape;
    }
};

/// Frame borders outside a client's own chrome, without changing its allocation.
pub fn clientBorders(width: i32, height: i32, edge: i32) [4]Rect {
    return .{
        .{ .x = -edge, .y = -edge, .w = width + 2 * edge, .h = edge },
        .{ .x = -edge, .y = 0, .w = edge, .h = height },
        .{ .x = width, .y = 0, .w = edge, .h = height },
        .{ .x = -edge, .y = height, .w = width + 2 * edge, .h = edge },
    };
}

/// Back only the gaps below the titlebar: overlap would blend chrome twice.
pub fn frameFills(width: i32, height: i32, body_top: i32, edge: i32, rail: ?rail_widget.Layout, header: i32, side_tabs: bool, rail_width: i32) [3]Rect {
    if (rail) |layout| {
        const x = if (layout.left) layout.width else 0;
        const span = @max(0, width - layout.width);
        const side_top = @max(body_top, header);
        return .{
            .{ .x = x, .y = header, .w = span, .h = @max(0, edge - header) },
            .{ .x = if (layout.left) width - edge else 0, .y = side_top, .w = edge, .h = @max(0, height - side_top - edge) },
            .{ .x = x, .y = height - edge, .w = span, .h = edge },
        };
    }
    const body_height = @max(0, height - body_top - edge);
    return .{
        .{ .x = 0, .y = body_top, .w = edge, .h = body_height },
        .{ .x = width - edge, .y = body_top, .w = if (side_tabs) 0 else edge, .h = body_height },
        .{ .x = 0, .y = height - edge, .w = @max(0, width - rail_width), .h = edge },
    };
}

test "Classic border fill rectangles do not overlap the titlebar and client" {
    const t = std.testing;
    try t.expectEqualDeep([4]Rect{ .{ .x = -2, .y = -2, .w = 104, .h = 2 }, .{ .x = -2, .y = 0, .w = 2, .h = 80 }, .{ .x = 100, .y = 0, .w = 2, .h = 80 }, .{ .x = -2, .y = 80, .w = 104, .h = 2 } }, clientBorders(100, 80, 2));
    try t.expectEqualDeep([3]Rect{ .{ .x = 0, .y = 30, .w = 8, .h = 42 }, .{ .x = 92, .y = 30, .w = 8, .h = 42 }, .{ .x = 0, .y = 72, .w = 100, .h = 8 } }, frameFills(100, 80, 30, 8, null, 0, false, 0));
    const memo: InnerMemo = .{ .width = 100, .height = 80, .scale = 1.25, .radius = 10, .shape = 0, .maximized = false, .outer = 2, .inner = 1, .color = .{ 1, 1, 1, 1 } };
    const strips = innerStrips(memo, null);
    try t.expectEqualDeep([4]Rect{ .{ .x = 0, .y = 0, .w = 100, .h = 14 }, .{ .x = 0, .y = 66, .w = 100, .h = 14 }, .{ .x = 0, .y = 14, .w = 14, .h = 52 }, .{ .x = 86, .y = 14, .w = 14, .h = 52 } }, strips);
}
