//! Classic title-rail placement and overlay policy. Scene buffers, configure
//! acknowledgements and animation scheduling remain the presenter's job.
const std = @import("std");
const widget = @import("widgets/title_rail.zig");
const tabs = @import("widgets/title_tabs.zig");
const paint = @import("paint.zig");
const theme = @import("theme.zig");
const text = @import("text.zig");
const chrome = @import("window_chrome.zig");
const Rect = chrome.Rect;

pub const Band = enum { none, top_tabs, side_tabs };

pub fn secondaryBand(has_tabs: bool, decorated: bool, vertical: bool, side_tabs: bool) Band {
    if (!has_tabs or !decorated) return .none;
    if (vertical) return if (side_tabs) .none else .top_tabs;
    return if (side_tabs) .side_tabs else .none;
}

pub fn headerVisibility(mode: anytype, vertical: bool, band: Band, requested_server: bool) @TypeOf(mode) {
    if (!vertical or band != .none) return .hidden;
    if (mode == .on_hover and !requested_server) return .hidden;
    return mode;
}

/// Work in extra frame pixels, retaining the total width while the client commits.
pub const WidthRange = struct {
    outer: i32,
    minimum: i32,
    maximum: i32,
    pub fn forWindow(horizontal_frame: i32, current_extra: i32, saved_outer: i32, client_width: i32, min_width: i32, density: f32) WidthRange {
        const base = horizontal_frame - current_extra;
        const outer = if (saved_outer != 0) saved_outer else client_width + base + current_extra;
        const min_client = @max(1, min_width);
        return .{
            .outer = outer,
            .minimum = @intFromFloat(widget.label_threshold * density),
            .maximum = @min(@divTrunc(outer * 55, 100) - base, outer - base - min_client, scaledExtra(density, widget.max_width)),
        };
    }
    pub fn scaledExtra(density: f32, width: i32) i32 {
        const extra: f32 = @floatFromInt(width - widget.compact_width);
        return @intFromFloat(@round(extra * density));
    }
    pub fn preferred(self: WidthRange, density: f32, saved_width: i32) i32 {
        return @min(self.maximum, scaledExtra(density, saved_width));
    }
};

pub fn blend(start: i32, end: i32, amount: f32) i32 {
    return start + @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(end - start)) * amount)));
}

pub const Flyout = struct { box: Rect, close: Rect };

pub fn flyout(tab: anytype, available: i32, amount: f32, left: bool) Flyout {
    const join: i32 = @intFromFloat(if (left) tab.x + tab.w else tab.x);
    const w = blend(0, @min(available, 168), amount);
    const box: Rect = .{ .x = if (left) join else join - w, .y = @intFromFloat(tab.y), .w = w, .h = @intFromFloat(tab.h) };
    const side = @min(24, @max(0, @min(box.h - 4, w - 12)));
    return .{ .box = box, .close = .{ .x = if (left) box.x + 6 else box.x + w - side - 6, .y = box.y + @divTrunc(box.h - side, 2), .w = side, .h = side } };
}

pub fn overlayKey(state: anytype, box: Rect, label: []const u8) u64 {
    var hash = std.hash.Wyhash.init(0);
    hash.update(std.mem.asBytes(&box));
    hash.update(std.mem.asBytes(&state.scale));
    hash.update(label);
    hash.update(std.mem.asBytes(&state.tabs.hover));
    hash.update(std.mem.asBytes(&text.font_generation));
    return hash.final();
}

// Classic's full uncut hover header. The host clips and reveals the same pixels.
pub fn paintHeader(renderer: *paint.Renderer, state: anytype, width: i32) void {
    const tokens = &theme.global;
    if (state.icon) |image| renderer.drawImageSmooth(12, 9, 15, 15, 0, .{ .pixels = image.pixels, .width = image.size, .height = image.size });
    renderer.drawText(37, 0, @floatFromInt(@max(0, width - 49)), widget.header_height, .{ .content = state.title, .font_size = tokens.title_size, .color = tokens.window_fg });
}

pub fn paintTabBand(renderer: *paint.Renderer, state: anytype, box: Rect, hover: widget.Action, highlight: f32) void {
    const layout = state.tabs.rail.?;
    const image_data: ?paint.Image = if (state.icon) |image| .{ .pixels = image.pixels, .width = image.size, .height = image.size } else null;
    if (layout.separate) {
        widget.paint(renderer, state.tabs, .{
            .app = "",
            .title = state.title,
            .image = image_data,
            .hover = hover,
            .highlight = highlight,
            .maximized = state.maximized,
        });
    } else {
        var strip = state.tabs;
        strip.rail = null;
        strip.drag.x -= @floatFromInt(box.x);
        tabs.paint(renderer, box.w - state.inset_right, state.density, strip, .{ .image = image_data });
    }
}

test "Classic rail axes, constrained width and flyout geometry" {
    const t = std.testing;
    const Visibility = enum { hidden, on_hover, always_visible };
    try t.expectEqual(Band.top_tabs, secondaryBand(true, true, true, false));
    try t.expectEqual(Band.side_tabs, secondaryBand(true, true, false, true));
    try t.expectEqual(Band.none, secondaryBand(true, false, true, false));
    try t.expectEqual(Visibility.hidden, headerVisibility(Visibility.on_hover, true, .none, false));
    try t.expectEqual(Visibility.always_visible, headerVisibility(Visibility.always_visible, true, .none, false));
    const range = WidthRange.forWindow(60, 0, 0, 540, 300, 1);
    try t.expectEqual(@as(i32, 600), range.outer);
    try t.expectEqual(@as(i32, 240), range.maximum);
    try t.expectEqual(@as(i32, 172), range.preferred(1, 224));
    const fly = flyout(.{ .x = @as(f32, 4), .y = @as(f32, 10), .w = @as(f32, 48), .h = @as(f32, 32) }, 200, 1, true);
    try t.expectEqualDeep(Rect{ .x = 52, .y = 10, .w = 168, .h = 32 }, fly.box);
    try t.expectEqualDeep(Rect{ .x = 58, .y = 14, .w = 24, .h = 24 }, fly.close);
}
