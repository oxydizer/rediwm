//! Classic Panorama layout and bidirectional viewport projection. The Box and
//! vector types are supplied by each host; the existing ABI can remain extern.
const std = @import("std");

pub const Pane = enum(c_uint) { none, left, center, right, background, desktop };
/// A pane's displayed edges, the box of the layout it shows (`sample`), and
/// the part its texture holds (`capture`, larger when zoomed out).
pub fn EdgesFor(comptime Box: type) type {
    return extern struct { left: f64, right: f64, left_height: f64, right_height: f64, sample: Box, capture: Box };
}
pub fn ViewFor(comptime Box: type, comptime Vec: type) type {
    return extern struct {
        source: Box,
        panes: [3]EdgesFor(Box),
        accent: [3]f32,
        progress: f32,
        border_growth: f32,
        sample_span: [3]f32,

        pub fn edges(view: @This(), pane: Pane) EdgesFor(Box) {
            return view.panes[@backingInt(pane) - 1];
        }

        /// The part of the layout `pane` shows. Zoomed in, it is anchored at the
        /// top right for window controls; zoomed out, centered. Matches
        /// `rediwm_pane_shown`.
        pub fn shown(view: @This(), pane: Pane) struct { x: f64, y: f64, width: f64, height: f64 } {
            const sample = view.edges(pane).sample;
            const span: f64 = view.sample_span[@backingInt(pane) - 1];
            const ax: f64 = if (span > 1) 0.5 else 1;
            const ay: f64 = if (span > 1) 0.5 else 0;
            return .{
                .x = f(sample.x) + f(sample.width) * ax * (1 - span),
                .y = f(sample.y) + f(sample.height) * ay * (1 - span),
                .width = f(sample.width) * span,
                .height = f(sample.height) * span,
            };
        }

        pub fn inverse(view: @This(), pane: Pane, x: f64, y: f64) Vec {
            const quad = view.edges(pane);
            const span = quad.right - quad.left;
            if (span <= 0) return .{ .x = x, .y = y };
            const edge_x = std.math.clamp(x, quad.left, quad.right);
            const edge = (edge_x - quad.left) / span;
            const h = quad.left_height + (quad.right_height - quad.left_height) * edge;
            // A pane can be subpixel-wide during the opening/closing animation.
            const beyond = (x - edge_x) / @max(span, 1);
            const across = edge * quad.right_height / h + beyond * (quad.left_height * quad.right_height) / (h * h);
            const down = 0.5 + (y - view.mid()) / h;
            const onscreen = view.shown(pane);
            return .{ .x = onscreen.x + onscreen.width * across, .y = onscreen.y + onscreen.height * down };
        }

        pub fn forward(view: @This(), pane: Pane, point: Vec) Vec {
            const quad = view.edges(pane);
            const span = quad.right - quad.left;
            if (span <= 0) return point;
            const onscreen = view.shown(pane);
            const across = (point.x - onscreen.x) / onscreen.width;
            const down = (point.y - onscreen.y) / onscreen.height;
            const edge = std.math.clamp(across, 0, 1);
            const fraction = edge * quad.left_height / (quad.right_height + (quad.left_height - quad.right_height) * edge);
            const h = quad.left_height + (quad.right_height - quad.left_height) * fraction;
            const beyond = (across - edge) * h * h / (quad.left_height * quad.right_height);
            return .{ .x = quad.left + fraction * span + beyond * @max(span, 1), .y = view.mid() + (down - 0.5) * h };
        }

        pub fn mid(view: @This()) f64 {
            return f(view.source.y) + f(view.source.height) / 2;
        }

        pub fn at(view: @This(), x: f64, y: f64) Pane {
            for (view.panes, [_]Pane{ .left, .center, .right }) |bounds, pane| {
                if (x < bounds.left or x >= bounds.right) continue;
                const across = (x - bounds.left) / (bounds.right - bounds.left);
                const height = bounds.left_height + (bounds.right_height - bounds.left_height) * across;
                if (@abs(y - view.mid()) < height / 2) return pane;
            }
            return .none;
        }

        pub fn contains(view: @This(), x: f64, y: f64) bool {
            const source = view.source;
            return x >= f(source.x) and x < f(source.x + source.width) and y >= f(source.y) and y < f(source.y + source.height);
        }
    };
}

pub fn sideWidth(area: anytype, percent: u32) f64 {
    return f(area.width) * f(percent) / 100 + 2 * verticalMargin(area);
}

pub fn verticalMargin(area: anytype) f64 {
    return @min(14, f(@min(area.width, area.height)) * 0.025);
}

/// The displayed panes: the two folds and the four edge heights, from the
/// outer left edge to the outer right one.
pub const Shape = struct { b: f64, c: f64, left_outer: f64, left_fold: f64, right_fold: f64, right_outer: f64 };

/// `widening` is how much wider, as a fraction of its resting width, a side
/// pane gets when fully turned toward the viewer (`turnWidening`).
pub fn shape(area: anytype, config: anytype, progress: f64, turn: f64, widening: f64) Shape {
    const width = f(area.width);
    const height = f(area.height);
    const side_span = sideWidth(area, config.panorama_width) * progress;
    const rest_height = height * (width - 2 * side_span) / width;
    const perspective_height = rest_height + (height - 2 * verticalMargin(area) * progress - rest_height) * f(config.panorama_angle) / 100;
    // Turn toward one monitor: its fold opens and the far side recedes.
    // The center shares both seams for input and paint.
    const shift = side_span * widening * turn;
    const grow = @min(side_span * 0.15, (perspective_height - rest_height) * width / height) * @abs(turn);
    const left_edge = f(area.x) + side_span + shift - (if (turn < 0) grow else 0);
    const right_edge = f(area.x + area.width) - side_span + shift + (if (turn > 0) grow else 0);
    const taper = height * (right_edge - left_edge) / (width * perspective_height);
    const overall_scale = 1 + (f(config.panorama_height) / 100 - 1) * progress;
    const peripheral_scale = 1 + (f(config.panorama_peripheral_height) / 100 - 1) * progress;
    const center_height = height * taper * overall_scale;
    // The full height the perspective gives an edge.
    const full_height = height * overall_scale;
    // The side panes share the center's edges at the folds, so the borders
    // run on unbroken. Only the outer edges grow, toward the full height.
    // All edges meet the midline at the same y.
    const side_inner = center_height;
    const side_outer = side_inner + (full_height - side_inner) * peripheral_scale;
    // A side pane turned toward the viewer stands upright at the full
    // height. The center's shared edge follows the fold so the seam stays closed.
    const left: f64 = @max(0, turn);
    const right: f64 = @max(0, -turn);
    return .{
        .b = left_edge,
        .c = right_edge,
        .left_outer = side_outer + (full_height - side_outer) * left,
        .left_fold = side_inner + (full_height - side_inner) * left,
        .right_fold = side_inner + (full_height - side_inner) * right,
        .right_outer = side_outer + (full_height - side_outer) * right,
    };
}

/// A fully open side pane at rest: its width over its mean edge height.
pub fn restingAspect(area: anytype, config: anytype) f64 {
    const rest = shape(area, config, 1, 0, 0);
    return (rest.b - f(area.x)) / ((rest.left_outer + rest.left_fold) / 2);
}

/// How much wider a side pane gets when turned toward the viewer: enough to
/// keep its proportions at the full height. The far pane keeps some width.
pub fn turnWidening(area: anytype, config: anytype) f64 {
    const rest = shape(area, config, 1, 0, 0);
    const full_height = f(area.height) * f(config.panorama_height) / 100;
    return std.math.clamp(full_height / ((rest.left_outer + rest.left_fold) / 2) - 1, 0, 0.85);
}

/// The part of the usable area a side workspace is laid out in. It has the
/// resting pane's proportions, so the pane shows its windows unsqueezed. It
/// depends only on the area and settings, never on a fold or turn, so
/// animations send no configures.
pub fn sideBox(area: anytype, config: anytype) @TypeOf(area) {
    const width: i32 = @intFromFloat(std.math.clamp(@round(f(area.height) * restingAspect(area, config)), 1, f(area.width)));
    return .{ .x = area.x + @divTrunc(area.width - width, 2), .y = area.y, .width = width, .height = area.height };
}

/// The layout a pane zoomed out to `zoom` percent shows of `box` once fully
/// open: `box` grown around its center. Zoomed in, `box` itself; the pane
/// then crops it (`maximizeBox`).
pub fn paneReach(box: anytype, zoom: u32) @TypeOf(box) {
    if (zoom >= 100 or box.width <= 0 or box.height <= 0) return box;
    const width: i32 = @intFromFloat(@floor(f(box.width) * 100 / f(zoom)));
    const height: i32 = @intFromFloat(@floor(f(box.height) * 100 / f(zoom)));
    return .{ .x = box.x - @divTrunc(width - box.width, 2), .y = box.y - @divTrunc(height - box.height, 2), .width = width, .height = height };
}

/// What a pane's texture holds: its sample, or a little more than its reach
/// when zoomed out, so rounding never samples past the edge. It stays the same
/// while the panes fold, so the texture is not reallocated each frame.
pub fn capture(sample: anytype, zoom: u32) @TypeOf(sample) {
    if (zoom >= 100) return sample;
    const reach = paneReach(sample, zoom);
    return .{ .x = reach.x - 1, .y = reach.y - 1, .width = reach.width + 2, .height = reach.height + 2 };
}

pub fn sampleSpan(zoom: u32, progress: f64) f32 {
    return @floatCast(1 / (1 + (f(zoom) / 100 - 1) * progress));
}

pub fn zoomedInBox(box: anytype, zoom: u32) @TypeOf(box) {
    if (box.width <= 0 or box.height <= 0 or zoom <= 100) return box;
    const span = 100 / f(zoom);
    const width: i32 = @intFromFloat(@floor(f(box.width) * span));
    const height: i32 = @intFromFloat(@floor(f(box.height) * span));
    return .{ .x = box.x + box.width - width, .y = box.y, .width = width, .height = height };
}

pub fn paneForId(ids: [3]u8, id: u8) Pane {
    for (ids, [_]Pane{ .left, .center, .right }) |candidate, pane| {
        if (id != 0 and id == candidate) return pane;
    }
    return .none;
}
pub fn side(pane: Pane) bool {
    return pane == .left or pane == .right;
}

pub const Bounds = struct { left: f64, top: f64, right: f64, bottom: f64 };
pub fn displayPoint(comptime Vec: type, view: anytype, pane: Pane, point: Vec) Vec {
    if (pane != .none) if (view) |active| return active.forward(pane, point);
    return point;
}
pub fn displayBounds(comptime Vec: type, view: anytype, pane: Pane, box: Bounds) Bounds {
    if (pane == .none) return box;
    const top_left = displayPoint(Vec, view, pane, .{ .x = box.left, .y = box.top });
    const top_right = displayPoint(Vec, view, pane, .{ .x = box.right, .y = box.top });
    const bottom_left = displayPoint(Vec, view, pane, .{ .x = box.left, .y = box.bottom });
    const bottom_right = displayPoint(Vec, view, pane, .{ .x = box.right, .y = box.bottom });
    return .{ .left = top_left.x, .top = @min(top_left.y, top_right.y), .right = top_right.x, .bottom = @max(bottom_left.y, bottom_right.y) };
}
pub fn roundedBounds(comptime Box: type, bounds: Bounds) Box {
    const x: i32 = @intFromFloat(@round(bounds.left));
    const y: i32 = @intFromFloat(@round(bounds.top));
    return .{ .x = x, .y = y, .width = @as(i32, @intFromFloat(@round(bounds.right))) - x, .height = @as(i32, @intFromFloat(@round(bounds.bottom))) - y };
}
pub fn coverIn(view: anytype, pane: Pane, box: anytype, zoom: u32) @TypeOf(box) {
    if (side(pane)) return zoomedInBox(paneReach(view.edges(pane).sample, zoom), zoom);
    return if (pane == .center) paneReach(box, zoom) else box;
}
pub fn dropRect(comptime Box: type, view: anytype, pane: Pane) Box {
    const quad = view.edges(pane);
    const height = @min(quad.left_height, quad.right_height);
    return .{
        .x = @intFromFloat(@round(quad.left + 4)),
        .y = @intFromFloat(@round(view.mid() - height / 2 + 4)),
        .width = @intFromFloat(@max(1, @round(quad.right - quad.left - 8))),
        .height = @intFromFloat(@max(1, @round(height - 8))),
    };
}
fn f(value: anytype) f64 {
    return @floatFromInt(value);
}

test "Classic panorama shared pane ABI and projection" {
    const t = std.testing;
    const B = extern struct { x: i32, y: i32, width: i32, height: i32 };
    const V2 = struct { x: f64, y: f64 };
    const E = extern struct { left: f64, right: f64, left_height: f64, right_height: f64, sample: B, capture: B };
    const Original = extern struct { source: B, panes: [3]E, accent: [3]f32, progress: f32, border_growth: f32, sample_span: [3]f32 };
    const View = ViewFor(B, V2);
    try t.expectEqual(@sizeOf(Original), @sizeOf(View));
    try t.expectEqual(@alignOf(Original), @alignOf(View));
    inline for (.{ "source", "panes", "accent", "progress", "border_growth", "sample_span" }) |field| try t.expectEqual(@offsetOf(Original, field), @offsetOf(View, field));
    const area: B = .{ .x = -1920, .y = 0, .width = 1920, .height = 1080 };
    const cfg = .{ .panorama_width = @as(u32, 20), .panorama_angle = @as(u32, 50), .panorama_height = @as(u32, 100), .panorama_peripheral_height = @as(u32, 70) };
    const model = shape(area, &cfg, 1, 0.25, turnWidening(area, &cfg));
    const sample = sideBox(area, &cfg);
    const view: View = .{ .source = area, .panes = .{
        .{ .left = -1920, .right = model.b, .left_height = model.left_outer, .right_height = model.left_fold, .sample = sample, .capture = capture(sample, 85) },
        .{ .left = model.b, .right = model.c, .left_height = model.left_fold, .right_height = model.right_fold, .sample = area, .capture = capture(area, 100) },
        .{ .left = model.c, .right = 0, .left_height = model.right_fold, .right_height = model.right_outer, .sample = sample, .capture = capture(sample, 85) },
    }, .accent = .{ 0, 1, 0 }, .progress = 1, .border_growth = 0, .sample_span = .{ sampleSpan(85, 1), 1, sampleSpan(85, 1) } };
    for ([_]Pane{ .left, .center, .right }) |pane| {
        const r = view.shown(pane);
        const point: V2 = .{ .x = r.x + r.width * 0.3, .y = r.y + r.height * 0.7 };
        const displayed = view.forward(pane, point);
        const recovered = view.inverse(pane, displayed.x, displayed.y);
        try t.expectApproxEqAbs(point.x, recovered.x, 1e-8);
        try t.expectApproxEqAbs(point.y, recovered.y, 1e-8);
        try t.expectEqual(pane, view.at(displayed.x, displayed.y));
        const target = dropRect(B, view, pane);
        try t.expect(target.width > 0 and target.height > 0);
    }
    try t.expectEqual(Pane.right, paneForId(.{ 7, 8, 9 }, 9));
    try t.expectEqual(Pane.none, paneForId(.{ 0, 0, 3 }, 0));
    try t.expectEqualDeep(B{ .x = -1536, .y = 0, .width = 1536, .height = 864 }, zoomedInBox(area, 125));
}
