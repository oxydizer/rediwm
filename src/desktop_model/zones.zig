//! A workspace split into two zones, each a scaled view of its own logical
//! area under a header: where they lie, which one a point is in, and the
//! limits on zoom, pan, the divider and window positions. Hosts own the
//! zones' settings, windows, headers and input.
const std = @import("std");
const Rect = @import("geometry.zig").Rect;

/// Zoom percentages.
pub const min_zoom = 50;
pub const max_zoom = 150;
pub const zoom_step = 5;
/// A Canvas zone pans at most this far from its start, in logical pixels.
const pan_limit = 1 << 20;
const header_height = 32;
/// The divider's pointer target, taken from the end of the first zone and
/// the start of the second.
const gutter_size = 4;

pub const Point = struct { x: f64, y: f64 };

pub const Pan = struct {
    x: i32 = 0,
    y: i32 = 0,

    pub fn by(pan: Pan, dx: i32, dy: i32) Pan {
        return .{ .x = std.math.clamp(pan.x +| dx, -pan_limit, pan_limit), .y = std.math.clamp(pan.y +| dy, -pan_limit, pan_limit) };
    }
};

pub const Split = struct {
    /// The first zone above the second, rather than left of it.
    rows: bool,
    first_percent: u8,
};

pub const Pane = struct {
    zoom: u8,
    /// Only a Canvas zone pans.
    pan: Pan = .{},
};

pub const View = struct {
    header: Rect,
    /// Where the zone's windows show, and the logical area they show from.
    content: Rect,
    logical: Rect,
    scale: f64,

    pub fn of(area: Rect, split: Split, first: bool, pane: Pane) View {
        var region = area;
        const extent = if (split.rows) area.height else area.width;
        const cut = @divTrunc(extent * @as(i32, split.first_percent), 100);
        const len = if (first) cut else extent - cut;
        const gutter = @min(gutter_size, @max(0, len - 1));
        const lead = if (first) 0 else cut + gutter;
        if (split.rows) {
            region.height = len - gutter;
            region.y += lead;
        } else {
            region.width = len - gutter;
            region.x += lead;
        }
        var header = region;
        header.height = @min(header_height, @max(0, region.height - 1));
        var content = region;
        content.y += header.height;
        content.height = @max(1, region.height - header.height);
        const scale = float(pane.zoom) / 100;
        return .{ .header = header, .content = content, .scale = scale, .logical = .{
            .x = area.x + pane.pan.x,
            .y = area.y + pane.pan.y,
            .width = @max(1, round(float(content.width) / scale)),
            .height = @max(1, round(float(content.height) / scale)),
        } };
    }

    pub fn contains(view: View, x: f64, y: f64) bool {
        return view.content.containsPoint(x, y) or view.header.containsPoint(x, y);
    }

    /// The logical point shown at display point (x, y).
    pub fn source(view: View, x: f64, y: f64) Point {
        return .{ .x = float(view.logical.x) + (x - float(view.content.x)) / view.scale, .y = float(view.logical.y) + (y - float(view.content.y)) / view.scale };
    }

    /// Where logical point (x, y) shows.
    pub fn display(view: View, x: f64, y: f64) Point {
        return .{ .x = float(view.content.x) + (x - float(view.logical.x)) * view.scale, .y = float(view.content.y) + (y - float(view.logical.y)) * view.scale };
    }
};

pub fn stepZoom(zoom: u8, steps: i64) u8 {
    return @intCast(std.math.clamp(@as(i64, zoom) +| zoom_step *| steps, min_zoom, max_zoom));
}

/// The zoom of a pinch that began at `start`; null for a ratio no pinch has.
pub fn pinchZoom(start: u8, ratio: f64) ?u8 {
    if (!std.math.isFinite(ratio) or ratio <= 0) return null;
    return @intFromFloat(@round(std.math.clamp(float(start) * ratio, min_zoom, max_zoom)));
}

pub fn clampPan(value: f64) f64 {
    return std.math.clamp(value, -pan_limit, pan_limit);
}

/// The nearest position to `frame`'s that keeps its titlebar in reach inside
/// `logical`: a grip's width of it, and its whole height.
pub fn fit(frame: Rect, titlebar_height: i32, logical: Rect) struct { x: i32, y: i32 } {
    const grip = @min(32, @max(1, frame.width));
    return .{
        .x = std.math.clamp(frame.x, logical.x - @max(0, frame.width - grip), logical.x + @max(0, logical.width - grip)),
        .y = std.math.clamp(frame.y, logical.y, logical.y + @max(0, logical.height - @max(24, titlebar_height))),
    };
}

/// The pan that brings `frame` into view, or null when it is. A window
/// larger than the zone shows its top left corner, for its titlebar.
pub fn reveal(frame: Rect, logical: Rect, pan: Pan) ?Pan {
    const width = @min(frame.width, logical.width);
    const height = @min(frame.height, logical.height);
    const x = std.math.clamp(logical.x, frame.x + width - logical.width, frame.x);
    const y = std.math.clamp(logical.y, frame.y + height - logical.height, frame.y);
    if (x == logical.x and y == logical.y) return null;
    return pan.by(x - logical.x, y - logical.y);
}

/// The first zone's share with the divider dragged to (x, y).
pub fn percentAt(area: Rect, rows: bool, x: f64, y: f64) u8 {
    const ratio = if (rows) (y - float(area.y)) / float(@max(1, area.height)) else (x - float(area.x)) / float(@max(1, area.width));
    return @intFromFloat(@round(std.math.clamp(ratio, 0.15, 0.85) * 100));
}

fn round(value: f64) i32 {
    return @intFromFloat(@round(value));
}
fn float(value: anytype) f64 {
    return @floatFromInt(value);
}

const testing = std.testing;
const screen: Rect = .{ .x = 100, .y = 50, .width = 1000, .height = 800 };

test "zones leave the divider's target between them and map points both ways" {
    const first: View = .of(screen, .{ .rows = true, .first_percent = 30 }, true, .{ .zoom = 50 });
    const second: View = .of(screen, .{ .rows = true, .first_percent = 30 }, false, .{ .zoom = 100, .pan = .{ .x = 40, .y = -10 } });
    try testing.expectEqual(Rect{ .x = 100, .y = 50, .width = 1000, .height = 32 }, first.header);
    try testing.expectEqual(Rect{ .x = 100, .y = 82, .width = 1000, .height = 204 }, first.content);
    try testing.expectEqual(Rect{ .x = 100, .y = 50, .width = 2000, .height = 408 }, first.logical);
    try testing.expectEqual(@as(i32, 294), second.header.y);
    try testing.expect(first.contains(100, 285.5) and !first.contains(100, 286) and !second.contains(100, 293) and second.contains(100, 294));
    try testing.expectEqual(Point{ .x = 120, .y = 60 }, first.source(110, 87));
    try testing.expectEqual(Point{ .x = 110, .y = 87 }, first.display(120, 60));
    try testing.expectEqual(Point{ .x = 140, .y = 40 }, second.source(100, 326));
}

test "zoom, pan and the divider stop at their limits" {
    try testing.expectEqual(@as(u8, 105), stepZoom(100, 1));
    try testing.expectEqual(@as(u8, 50), stepZoom(55, -3));
    try testing.expectEqual(@as(u8, 150), stepZoom(150, std.math.maxInt(i64)));
    try testing.expectEqual(@as(?u8, 150), pinchZoom(100, 9));
    try testing.expectEqual(@as(?u8, null), pinchZoom(100, 0));
    try testing.expectEqual(@as(?u8, null), pinchZoom(100, std.math.nan(f64)));
    try testing.expectEqual(Pan{ .x = pan_limit, .y = -5 }, (Pan{ .x = pan_limit - 1 }).by(20, -5));
    try testing.expectEqual(@as(u8, 15), percentAt(screen, false, 0, 0));
    try testing.expectEqual(@as(u8, 50), percentAt(screen, true, 0, 450));
}

test "a window keeps its titlebar in reach" {
    const wide: Rect = .{ .x = 5000, .y = 5000, .width = 1500, .height = 900 };
    const fitted = fit(wide, 30, screen);
    try testing.expectEqual(@as(i32, 1068), fitted.x);
    try testing.expectEqual(@as(i32, 820), fitted.y);
    try testing.expectEqual(Pan{ .x = 4900, .y = 4950 }, reveal(wide, screen, .{}).?);
    try testing.expectEqual(@as(?Pan, null), reveal(.{ .x = 100, .y = 50, .width = 10, .height = 10 }, screen, .{}));
}
