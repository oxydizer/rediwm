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
    const band: Rect = .{ .x = 0, .y = 0, .w = @floatCast(width), .h = @floatCast(self.bandHeight()) };
    if (!cairo.clipTouches(cr, band)) return;
    cairo.setSource(cr, theme.global.window_bg);
    const context: *c.cairo_t = @ptrCast(cr);
    c.cairo_rectangle(context, 0, 0, band.w, band.h);
    c.cairo_fill(context);
    var storage: Storage = undefined;
    var bar = self.strip(width, tabs, selected, &storage);
    bar.spinner_phase = ring.frame(@import("anim.zig").nowMs());
    var layer = cairo.Layer.begin(cr, band) orelse return;
    defer layer.finish();
    title_tabs.paint(&layer.renderer, logical(width), self.density, bar, leading);
}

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
    return switch (title_tabs.hit(logical(width), self.density, bar, x, y)) {
        .none => .none,
        .tab => |id| .{ .select = @intCast(id) },
        .close => |id| .{ .close = @intCast(id) },
        .plus => .new_tab,
        .previous => step(bar, false),
        .next => step(bar, true),
        .leading => blk: {
            const leading = title_tabs.geometry(logical(width), self.density, bar).leading.?;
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
