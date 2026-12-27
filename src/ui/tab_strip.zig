//! An app's tab strip inside its own window, for when the compositor cannot
//! show the tabs in its titlebar (no rediwm_titlebar_tabs_v1, or the app
//! decorates itself). It is the titlebar strip: the same geometry, hit testing
//! and painter (`widgets/title_tabs*.zig`), without window controls beside it.
//! An app lists its tabs as it publishes them (`client_tabs.Tab`) and acts on
//! what `press` returns; the arrows select the neighboring tab, as in the
//! titlebar.
const std = @import("std");
const c = @import("c_gfx");
const cairo = @import("cairo.zig");
const theme = @import("theme.zig");
const title_tabs = @import("widgets/title_tabs.zig");
const ring = @import("widgets/progress_ring.zig");
const window_chrome = @import("window_chrome.zig");
const Tab = @import("client_tabs.zig").Tab;
const Self = @This();

pub const Leading = title_tabs.Leading;
pub const Rect = cairo.Rect;
/// Tabs past this many are not shown (the protocol's own limit).
pub const max_tabs = 128;

/// What a press asks of the app. `leading` carries the button's box, which
/// the app's menu opens under.
pub const Action = union(enum) { none, select: u32, close: u32, new_tab, leading: Rect };

/// Index of the first visible tab.
first: usize = 0,
/// `title_tabs.key` of the part under the pointer.
hover: u64 = 0,
/// The leading button opens the app's menu.
leading: bool = true,
/// Logical density, independent of output raster scale.
density: f32 = 1,

/// The strip's height: the titlebar's.
pub fn height() f64 {
    return @floatFromInt((window_chrome.Metrics{}).titlebarHeight());
}

pub fn fitHeight(self: *Self, titlebar_height: i32) void {
    self.density = @as(f32, @floatFromInt(@max(1, titlebar_height))) / @max(1, theme.global.chrome_height);
}
fn bandHeight(self: *const Self) f64 {
    return @floatFromInt((window_chrome.Metrics{ .density = self.density }).titlebarHeight());
}

const Storage = [max_tabs]title_tabs.Tab;

/// The strip for `tabs`, scrolled so the selected one shows.
fn strip(self: *Self, width: f64, tabs: []const Tab, selected: u32, storage: *Storage) title_tabs.Strip {
    const count = @min(tabs.len, max_tabs);
    var index: usize = 0;
    for (tabs[0..count], 0..) |tab, i| {
        storage[i] = .{ .id = tab.id, .title = tab.title, .active = tab.id == selected, .attention = tab.attention, .attention_kind = tab.attention_kind, .modified = tab.modified, .progress = tab.progress };
        if (tab.id == selected) index = i;
    }
    var bar: title_tabs.Strip = .{ .tabs = storage[0..count], .controls = false, .leading = self.leading, .first = self.first, .hover = self.hover };
    const layout = title_tabs.geometry(logical(width), self.density, bar);
    if (index < bar.first) bar.first = index;
    if (layout.count > 0 and index >= bar.first + layout.count) bar.first = index + 1 - layout.count;
    bar.first = @min(bar.first, count -| @max(1, layout.count));
    self.first = bar.first;
    return bar;
}

pub fn hasSpinner(self: *Self, width: f64, tabs: []const Tab, selected: u32) bool {
    var storage: Storage = undefined;
    const bar = self.strip(width, tabs, selected, &storage);
    return bar.hasSpinner(title_tabs.geometry(logical(width), self.density, bar));
}

fn logical(width: f64) i32 {
    return @intFromFloat(@max(0, @floor(width)));
}

/// Paints the band and its tabs at the top of `cr`, `width` logical pixels wide.
pub fn paint(self: *Self, cr: *anyopaque, width: f64, tabs: []const Tab, selected: u32, leading: Leading) void {
    _ = self.paintInternal(cr, width, tabs, selected, leading, null);
}

/// The caller publishes the receipt only with the same committed window buffer.
pub fn paintRecorded(self: *Self, cr: *anyopaque, width: f64, tabs: []const Tab, selected: u32, leading: Leading, receipt: *Painted) bool {
    return self.paintInternal(cr, width, tabs, selected, leading, receipt);
}

/// Paint a checked client header with the same model and painter as Classic.
pub fn paintHeader(self: *Self, cr: *anyopaque, width: f64, header_height: i32, tabs: []const Tab, selected: u32, leading: Leading) ?Painted {
    self.fitHeight(header_height);
    if (header_height <= 0 or !self.fits(width, tabs, selected)) return null;
    const context: *c.cairo_t = @ptrCast(cr);
    c.cairo_save(context);
    defer c.cairo_restore(context);
    c.cairo_translate(context, @import("decoration_policy.zig").header_tabs_left, 0);
    var receipt: Painted = undefined;
    return if (self.paintRecorded(cr, width, tabs, selected, leading, &receipt)) receipt else null;
}

pub fn fits(self: *Self, width: f64, tabs: []const Tab, selected: u32) bool {
    if (width <= 0 or tabs.len == 0) return false;
    var storage: Storage = undefined;
    const bar = self.strip(width, tabs, selected, &storage);
    const layout = title_tabs.geometry(logical(width), self.density, bar);
    return layout.count != 0 and layout.height <= self.bandHeight();
}

fn paintInternal(self: *Self, cr: *anyopaque, width: f64, tabs: []const Tab, selected: u32, leading: Leading, receipt: ?*Painted) bool {
    const band: Rect = .{ .x = 0, .y = 0, .w = @floatCast(width), .h = @floatCast(self.bandHeight()) };
    if (!cairo.clipTouches(cr, band)) return false;
    cairo.setSource(cr, theme.global.window_bg);
    const context: *c.cairo_t = @ptrCast(cr);
    c.cairo_rectangle(context, 0, 0, band.w, band.h);
    c.cairo_fill(context);
    var storage: Storage = undefined;
    var bar = self.strip(width, tabs, selected, &storage);
    bar.spinner_phase = ring.frame(@import("anim.zig").nowMs());
    var layer = cairo.Layer.begin(cr, band) orelse return false;
    title_tabs.paint(&layer.renderer, logical(width), self.density, bar, leading);
    if (!layer.finishChecked()) return false;
    if (receipt) |out| out.* = Painted.capture(width, self.bandHeight(), bar, title_tabs.geometry(logical(width), self.density, bar));
    return true;
}

pub const Painted = struct {
    width: f64,
    height: f64,
    geometry: title_tabs.Geometry,
    selected: u32,
    count: usize,
    // Stable IDs only: never retain borrowed tab titles or document pointers.
    tabs: Storage,

    fn capture(width: f64, height_: f64, bar: title_tabs.Strip, geometry: title_tabs.Geometry) Painted {
        var result: Painted = .{ .width = width, .height = height_, .geometry = geometry, .selected = 0, .count = bar.tabs.len, .tabs = @splat(.{ .id = 0, .title = "", .active = false, .attention = false }) };
        for (bar.tabs, 0..) |tab, i| {
            result.tabs[i] = .{ .id = tab.id, .title = "", .active = tab.active, .attention = false };
            if (tab.active) result.selected = @intCast(tab.id);
        }
        return result;
    }

    pub fn matches(self: *const Painted, width: f64, height_: f64, live: []const Tab, selected: u32) bool {
        if (self.width != width or self.height != height_ or self.selected != selected or self.count != live.len) return false;
        for (live, self.tabs[0..self.count]) |tab, painted| if (tab.id != painted.id) return false;
        return true;
    }

    pub fn sameTargets(self: *const Painted, other: *const Painted) bool {
        if (self.width != other.width or self.height != other.height or self.selected != other.selected or self.count != other.count or !std.meta.eql(self.geometry, other.geometry)) return false;
        for (self.tabs[0..self.count], other.tabs[0..other.count]) |a, b| if (a.id != b.id) return false;
        return true;
    }

    fn target(self: *const Painted, x: f64, y: f64) title_tabs.Hit {
        if (x < 0 or x >= self.width or y < 0 or y >= self.height) return .none;
        return title_tabs.hitGeometry(self.geometry, self.tabs[0..self.count], x, y);
    }

    pub fn hoverKey(self: *const Painted, point: ?[2]f64) u64 {
        return if (point) |at| title_tabs.key(self.target(at[0], at[1])) else 0;
    }

    pub fn press(self: *const Painted, x: f64, y: f64) Action {
        return actionFor(self.target(x, y), .{ .tabs = self.tabs[0..self.count] }, self.geometry);
    }

    pub fn scroll(self: *const Painted, dy: f64) Action {
        if (dy == 0) return .none;
        return step(.{ .tabs = self.tabs[0..self.count] }, dy > 0);
    }

    pub fn leadingX(self: *const Painted) ?f64 {
        return if (self.geometry.leading) |box| box.x else null;
    }
};

/// Follows the pointer (`x`, `y` relative to the strip; null once it left);
/// true when the hover changed and the strip needs painting.
pub fn motion(self: *Self, width: f64, tabs: []const Tab, selected: u32, point: ?[2]f64) bool {
    var storage: Storage = undefined;
    const bar = self.strip(width, tabs, selected, &storage);
    const next = if (point) |at| title_tabs.key(title_tabs.hit(logical(width), self.density, bar, at[0], at[1])) else 0;
    if (next == self.hover) return false;
    self.hover = next;
    return true;
}

/// A primary press at (`x`, `y`) relative to the strip.
pub fn press(self: *Self, width: f64, tabs: []const Tab, selected: u32, x: f64, y: f64) Action {
    var storage: Storage = undefined;
    const bar = self.strip(width, tabs, selected, &storage);
    return actionFor(title_tabs.hit(logical(width), self.density, bar, x, y), bar, title_tabs.geometry(logical(width), self.density, bar));
}

fn actionFor(hit: title_tabs.Hit, bar: title_tabs.Strip, geometry: title_tabs.Geometry) Action {
    return switch (hit) {
        .none => .none,
        .tab => |id| .{ .select = @intCast(id) },
        .close => |id| .{ .close = @intCast(id) },
        .plus => .new_tab,
        .previous => step(bar, false),
        .next => step(bar, true),
        .leading => blk: {
            const leading = geometry.leading.?;
            break :blk .{ .leading = .{ .x = leading.x, .y = leading.y, .w = leading.w, .h = leading.h } };
        },
    };
}

/// A wheel turn over the strip selects the neighboring tab.
pub fn scroll(self: *Self, width: f64, tabs: []const Tab, selected: u32, dy: f64) Action {
    if (dy == 0) return .none;
    var storage: Storage = undefined;
    return step(self.strip(width, tabs, selected, &storage), dy > 0);
}

fn step(bar: title_tabs.Strip, forward: bool) Action {
    for (bar.tabs, 0..) |tab, i| {
        if (!tab.active) continue;
        const to = if (forward) @min(i + 1, bar.tabs.len - 1) else i -| 1;
        return if (to == i) .none else .{ .select = @intCast(bar.tabs[to].id) };
    }
    return .none;
}

test "presses map to tabs, their close buttons, the plus and the leading button" {
    var self: Self = .{};
    const tabs = [_]Tab{ .{ .id = 3, .title = "one" }, .{ .id = 7, .title = "two", .modified = true } };
    var storage: Storage = undefined;
    const s = self.strip(800, &tabs, 7, &storage);
    const g = title_tabs.geometry(800, 1, s);
    const tab = g.tab(0);
    try std.testing.expectEqual(Action{ .select = 3 }, self.press(800, &tabs, 7, tab.x + 4, tab.y + tab.h / 2));
    const close = g.close(1);
    try std.testing.expectEqual(Action{ .close = 7 }, self.press(800, &tabs, 7, close.x + close.w / 2, close.y + close.h / 2));
    try std.testing.expectEqual(Action.new_tab, self.press(800, &tabs, 7, g.plus.x + 2, g.plus.y + 2));
    const lead = g.leading.?;
    try std.testing.expect(self.press(800, &tabs, 7, lead.x + 2, lead.y + 2) == .leading);
    // With no window controls the strip may run nearly to the edge.
    try std.testing.expect(g.plus.x + g.plus.w <= 800);
    try std.testing.expectEqual(Action{ .select = 3 }, self.scroll(800, &tabs, 7, -1));
    try std.testing.expectEqual(Action.none, self.scroll(800, &tabs, 7, 1));
}

test "the selected tab is scrolled into view" {
    var self: Self = .{};
    var tabs: [40]Tab = undefined;
    for (&tabs, 0..) |*t, i| t.* = .{ .id = @intCast(i + 1), .title = "tab" };
    var storage: Storage = undefined;
    const s = self.strip(400, &tabs, 40, &storage);
    const g = title_tabs.geometry(400, 1, s);
    try std.testing.expect(g.count < tabs.len);
    try std.testing.expectEqual(tabs.len - g.count, self.first);
}

test "local strip fits a 32 pixel titlebar and maps the exact painted hit targets" {
    const t = std.testing;
    var self: Self = .{};
    self.fitHeight(32);
    try t.expectEqual(@as(f64, 32), self.bandHeight());
    const tabs = [_]Tab{ .{ .id = 3, .title = "one" }, .{ .id = 7, .title = "two" } };
    const width: f64 = 560;
    var storage: Storage = undefined;
    const bar = self.strip(width, &tabs, 7, &storage);
    const g = title_tabs.geometry(logical(width), self.density, bar);
    const close = g.close(1);
    const hit_x = close.x + close.w / 2;
    const hit_y = close.y + close.h / 2;
    try t.expect(hit_y >= 6 and hit_y < 32);
    try t.expectEqual(Action{ .close = 7 }, self.press(width, &tabs, 7, hit_x, hit_y));
    try t.expect(self.motion(width, &tabs, 7, .{ hit_x, hit_y }));
    try t.expect(!self.motion(width, &tabs, 7, .{ hit_x, hit_y }));
    try t.expect(self.motion(width, &tabs, 7, null));
    try t.expectEqual(Action.none, self.press(width, &tabs, 7, width + 30, 16));
}

test "painted header receipt follows stable painted tab ids and rejects changed model" {
    const t = std.testing;
    var self: Self = .{};
    self.fitHeight(55);
    const tabs = [_]Tab{ .{ .id = 3, .title = "one" }, .{ .id = 7, .title = "two" } };
    var storage: Storage = undefined;
    const bar = self.strip(380, &tabs, 7, &storage);
    const g = title_tabs.geometry(380, self.density, bar);
    const receipt = Painted.capture(380, self.bandHeight(), bar, g);
    try t.expect(self.fits(380, &tabs, 7));
    try t.expect(!self.fits(25, &tabs, 7));
    try t.expect(receipt.matches(380, 55, &tabs, 7));
    try t.expect(receipt.sameTargets(&receipt));
    try t.expect(!receipt.matches(381, 55, &tabs, 7));
    try t.expect(!receipt.matches(380, 55, &tabs, 3));
    try t.expect(!receipt.matches(380, 55, &.{ tabs[1], tabs[0] }, 7));
    const close = g.close(1);
    const x = close.x + close.w / 2;
    const y = close.y + close.h / 2;
    try t.expectEqual(Action{ .close = 7 }, receipt.press(x, y));
    try t.expectEqual(title_tabs.key(.{ .close = 7 }), receipt.hoverKey(.{ x, y }));
    try t.expectEqual(Action{ .select = 3 }, receipt.scroll(-1));
    try t.expectEqual(Action.none, receipt.press(380, y));
    try t.expectEqual(@as(?f64, g.leading.?.x), receipt.leadingX());
}

test "client header receipt is not published when the Cairo clip excludes it" {
    const t = std.testing;
    var self: Self = .{};
    self.fitHeight(32);
    const tabs = [_]Tab{.{ .id = 1, .title = "one" }};
    try t.expect(!self.fits(10, &tabs, 1));
    try t.expect(self.fits(360, &tabs, 1));
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, 360, 100) orelse return error.Cairo;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return error.Cairo;
    defer c.cairo_destroy(cr);
    c.cairo_rectangle(cr, 0, 32, 360, 68);
    c.cairo_clip(cr);
    var receipt: Painted = undefined;
    try t.expect(!self.paintRecorded(cr, 360, &tabs, 1, .{ .icon = .more }, &receipt));
}

test "configured client header matches Classic logical tabs and paints its own icon at 100 125 150 percent" {
    const t = std.testing;
    const original = theme.global;
    defer theme.global = original;
    const tabs = [_]Tab{ .{ .id = 2, .title = "one" }, .{ .id = 8, .title = "two" } };
    const icon: [4]u32 = @splat(0xffff00ff);
    const leading: Leading = .{ .image = .{ .pixels = &icon, .width = 2, .height = 2 } };
    for ([_]i32{ 32, 46, 64 }) |configured_height| {
        theme.global.chrome_height = @floatFromInt(configured_height);
        const h = @import("decoration_policy.zig").headerHeight(.client_side, false);
        try t.expectEqual(configured_height, h);
        var expected: ?title_tabs.Geometry = null;
        for ([_]f64{ 1, 1.25, 1.5 }) |raster_scale| {
            const width: i32 = 600;
            const bw: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(width)) * raster_scale));
            const bh: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(h)) * raster_scale));
            const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, bw, bh) orelse return error.Cairo;
            defer c.cairo_surface_destroy(surface);
            const cr = c.cairo_create(surface) orelse return error.Cairo;
            defer c.cairo_destroy(cr);
            c.cairo_scale(cr, raster_scale, raster_scale);
            var header_strip: Self = .{};
            const receipt = header_strip.paintHeader(cr, 560, h, &tabs, 8, leading) orelse return error.HeaderNotPainted;
            try t.expectEqual(@as(f32, 1), header_strip.density);
            try t.expectEqual(@as(f64, @floatFromInt(h)), receipt.height);
            const classic = title_tabs.geometry(560, 1, .{ .tabs = &.{ .{ .id = 2, .title = "one", .active = false, .attention = false }, .{ .id = 8, .title = "two", .active = true, .attention = false } }, .controls = false, .leading = true });
            try t.expectEqual(classic, receipt.geometry);
            if (expected) |old| try t.expectEqual(old, receipt.geometry) else expected = receipt.geometry;
            const menu = receipt.geometry.leading.?;
            const x: usize = @intFromFloat(@floor((@as(f64, menu.x + menu.w / 2) + @import("decoration_policy.zig").header_tabs_left) * raster_scale));
            const y: usize = @intFromFloat(@floor(@as(f64, menu.y + menu.h / 2) * raster_scale));
            c.cairo_surface_flush(surface);
            const pixels: [*]const u32 = @ptrCast(@alignCast(c.cairo_image_surface_get_data(surface)));
            const stride: usize = @intCast(@divExact(c.cairo_image_surface_get_stride(surface), 4));
            try t.expectEqual(@as(u32, 0xffff00ff), pixels[y * stride + x]);
            try t.expectEqual(Action{ .select = 2 }, receipt.press(receipt.geometry.tab(0).x + 2, receipt.geometry.tab(0).y + 2));
        }
    }
}
