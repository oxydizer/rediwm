//! Client side of rediwm_titlebar_tabs_v1: an app publishes its tabs and the
//! compositor paints them in the titlebar and sends the user's actions back.
//! Mirrors `client_cursor.zig`: call `bind` from the registry handler, `attach`
//! once the wl_surface exists, `publish` whenever the tabs change, and
//! `deinit` on shutdown. The strip only exists under server-side decorations,
//! so an app keeps drawing its own tabs when `available()` is false or the
//! titlebar is its own.
const std = @import("std");
const wl = @import("wayland").client.wl;
const rediwm = @import("wayland").client.rediwm;
const Self = @This();

pub const max_title = 256;
pub const flag_modified: u32 = 1;
pub const flag_attention: u32 = 2;

/// Ids are the app's own and must not be zero.
pub const Tab = struct {
    id: u32,
    title: []const u8,
    modified: bool = false,
    attention: bool = false,
    progress: @import("widgets/progress_ring.zig").Progress = .{},
};

/// What the user did in the strip. The app changes its state and publishes the
/// result; the compositor never changes the selection itself.
pub const Handler = struct {
    ctx: *anyopaque,
    select: *const fn (ctx: *anyopaque, id: u32) void,
    close: *const fn (ctx: *anyopaque, id: u32) void,
    new_tab: *const fn (ctx: *anyopaque) void,
    /// `index` is where the tab lands once removed from its old place.
    move: *const fn (ctx: *anyopaque, id: u32, index: u32) void,
    /// The leading button's rectangle in surface coordinates (y is negative).
    leading: *const fn (ctx: *anyopaque, x: i32, y: i32, width: i32, height: i32) void,
    /// The tab was dragged out and dropped in empty space: open a window for it.
    /// `x`, `y` are the pointer in layout coordinates. Needs a compositor
    /// that offers version 2; set together with `drop_on`.
    tear_off: ?*const fn (ctx: *anyopaque, id: u32, x: i32, y: i32) void = null,
    /// The tab was dropped on `target`, another strip of this client, at `index`.
    drop_on: ?*const fn (ctx: *anyopaque, id: u32, target: ?*rediwm.TitlebarTabsV1, index: u32) void = null,
    /// The app handles Ctrl+Tab and Ctrl+Shift+Tab. Needs version 4.
    cycle_shortcut: bool = false,
};

/// A handler calling `ops`' functions with `ctx` first, so an app writes plain
/// functions instead of casting a context: `select(ctx, id)`, `close(ctx, id)`,
/// `newTab(ctx)`, `move(ctx, id, index)` and `leading(ctx, x)` (the button's
/// left edge, where the app's menu opens). Declaring `tearOff(ctx, id)` and
/// `dropOn(ctx, id, target, index)` lets tabs move between the app's windows.
pub fn handlerFor(ctx: anytype, comptime ops: type) Handler {
    const Ctx = @TypeOf(ctx);
    const H = struct {
        fn get(p: *anyopaque) Ctx {
            return @ptrCast(@alignCast(p));
        }
        fn select(p: *anyopaque, id: u32) void {
            ops.select(get(p), id);
        }
        fn close(p: *anyopaque, id: u32) void {
            ops.close(get(p), id);
        }
        fn newTab(p: *anyopaque) void {
            ops.newTab(get(p));
        }
        fn move(p: *anyopaque, id: u32, index: u32) void {
            ops.move(get(p), id, index);
        }
        fn leading(p: *anyopaque, x: i32, _: i32, _: i32, _: i32) void {
            ops.leading(get(p), @floatFromInt(@max(0, x)));
        }
        fn tearOff(p: *anyopaque, id: u32, _: i32, _: i32) void {
            ops.tearOff(get(p), id);
        }
        fn dropOn(p: *anyopaque, id: u32, target: ?*rediwm.TitlebarTabsV1, index: u32) void {
            ops.dropOn(get(p), id, target orelse return, index);
        }
    };
    return .{
        .ctx = ctx,
        .select = H.select,
        .close = H.close,
        .new_tab = H.newTab,
        .move = H.move,
        .leading = H.leading,
        .tear_off = if (@hasDecl(ops, "tearOff")) H.tearOff else null,
        .drop_on = if (@hasDecl(ops, "dropOn")) H.dropOn else null,
    };
}

/// The window among `windows` (each with a `tabs: client_tabs` field) whose
/// strip is `target`: where a tab dropped on another window goes.
pub fn windowFor(windows: anytype, target: *rediwm.TitlebarTabsV1) ?@TypeOf(windows[0]) {
    for (windows) |w| if (w.tabs.strip == target) return w;
    return null;
}

manager: ?*rediwm.TitlebarTabsManagerV1 = null,
strip: ?*rediwm.TitlebarTabsV1 = null,
handler: ?Handler = null,
/// Hash of what was last committed, so an unchanged strip sends nothing.
last: ?u64 = null,
/// Whether Ctrl+Tab and Ctrl+Shift+Tab are reserved for this window.
cycle_reserved: bool = false,

pub fn bind(self: *Self, registry: *wl.Registry, name: u32, interface: []const u8, version: u32) void {
    if (std.mem.eql(u8, interface, "rediwm_titlebar_tabs_manager_v1") and self.manager == null) {
        self.manager = registry.bind(name, rediwm.TitlebarTabsManagerV1, @min(version, 4)) catch null;
    }
}

/// Whether the compositor offers the strip.
pub fn available(self: *const Self) bool {
    return self.manager != null;
}

/// Creates the strip for `surface`. Call once, before or after the xdg role.
/// `handler.ctx` must outlive the strip.
pub fn attach(self: *Self, surface: *wl.Surface, handler: Handler) void {
    const manager = self.manager orelse return;
    if (self.strip != null) return;
    const strip = manager.getTitlebarTabs(surface) catch return;
    strip.setListener(*Self, event, self);
    self.strip = strip;
    self.handler = handler;
    if (strip.getVersion() >= 2 and (handler.tear_off != null or handler.drop_on != null)) strip.setDetachable(1);
    self.cycle_reserved = false;
    if (handler.cycle_shortcut) self.reserveCycleShortcut(true);
    self.last = null;
}

/// Reserves Ctrl+Tab and Ctrl+Shift+Tab for this window, or gives them back
/// to the compositor's window switcher. Effective at once; sends nothing when
/// unchanged or when the compositor is older than version 4.
pub fn reserveCycleShortcut(self: *Self, enabled: bool) void {
    const strip = self.strip orelse return;
    if (strip.getVersion() < 4 or self.cycle_reserved == enabled) return;
    strip.setCycleShortcut(@intFromBool(enabled));
    self.cycle_reserved = enabled;
}

/// Replaces the strip. Sends nothing when it equals the last one published.
/// An empty `tabs` removes the strip. `selected` must be one of the ids.
pub fn publish(self: *Self, tabs: []const Tab, selected: u32, leading: bool) void {
    const strip = self.strip orelse return;
    const digest = signature(tabs, selected, leading);
    if (self.last) |last| if (last == digest) return;
    self.last = digest;
    var buf: [max_title + 1]u8 = undefined;
    for (tabs) |tab| {
        const title = cString(&buf, tab.title);
        var flags: u32 = 0;
        if (tab.modified) flags |= flag_modified;
        if (tab.attention) flags |= flag_attention;
        strip.addTab(tab.id, title, null, flags);
        if (strip.getVersion() >= 3 and tab.progress.state != .hidden) {
            strip.setTabProgress(tab.id, @backingInt(tab.progress.state), tab.progress.percent);
        }
    }
    if (tabs.len > 0) strip.setSelected(selected);
    strip.setLeadingButton(@intFromBool(leading));
    strip.commit();
}

pub fn deinit(self: *Self) void {
    if (self.strip) |strip| strip.destroy();
    if (self.manager) |manager| manager.destroy();
    self.* = .{};
}

fn event(_: *rediwm.TitlebarTabsV1, ev: rediwm.TitlebarTabsV1.Event, self: *Self) void {
    const h = self.handler orelse return;
    switch (ev) {
        .select => |e| h.select(h.ctx, e.id),
        .close => |e| h.close(h.ctx, e.id),
        .new_tab => h.new_tab(h.ctx),
        .move => |e| h.move(h.ctx, e.id, e.index),
        .leading_activated => |e| h.leading(h.ctx, e.x, e.y, e.width, e.height),
        .tear_off => |e| if (h.tear_off) |f| f(h.ctx, e.id, e.x, e.y),
        .drop_on => |e| if (h.drop_on) |f| f(h.ctx, e.id, e.target, e.index),
    }
}

/// `text` cut to `max_title` bytes on a character boundary, NUL-terminated in `buf`.
fn cString(buf: *[max_title + 1]u8, text: []const u8) [:0]const u8 {
    var end = @min(text.len, max_title);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    @memcpy(buf[0..end], text[0..end]);
    // The wire format cannot carry an interior NUL: stop at the first one.
    const len = std.mem.indexOfScalar(u8, buf[0..end], 0) orelse end;
    buf[len] = 0;
    return buf[0..len :0];
}

fn signature(tabs: []const Tab, selected: u32, leading: bool) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&selected));
    h.update(std.mem.asBytes(&leading));
    for (tabs) |tab| {
        h.update(std.mem.asBytes(&tab.id));
        h.update(std.mem.asBytes(&tab.modified));
        h.update(std.mem.asBytes(&tab.attention));
        h.update(std.mem.asBytes(&tab.progress));
        // Titles are length-prefixed so "ab","c" differs from "a","bc".
        const n: u32 = @intCast(tab.title.len);
        h.update(std.mem.asBytes(&n));
        h.update(tab.title);
    }
    return h.final();
}

test "titles are cut on a character boundary and terminated" {
    var buf: [max_title + 1]u8 = undefined;
    try std.testing.expectEqualStrings("héllo", cString(&buf, "héllo"));
    var long: [max_title + 2]u8 = undefined;
    @memset(&long, 'a');
    long[max_title - 1] = 0xC3; // a two byte character straddling the limit
    long[max_title] = 0xA9;
    const cut = cString(&buf, &long);
    try std.testing.expectEqual(@as(usize, max_title - 1), cut.len);
    try std.testing.expectEqual(@as(u8, 'a'), cut[0]);
}

test "an interior NUL ends the title" {
    var buf: [max_title + 1]u8 = undefined;
    try std.testing.expectEqualStrings("ab", cString(&buf, "ab\x00cd"));
}

test "the signature changes with any visible field" {
    const a = [_]Tab{ .{ .id = 1, .title = "ab" }, .{ .id = 2, .title = "c" } };
    const b = [_]Tab{ .{ .id = 1, .title = "a" }, .{ .id = 2, .title = "bc" } };
    try std.testing.expect(signature(&a, 1, false) != signature(&b, 1, false));
    try std.testing.expect(signature(&a, 1, false) != signature(&a, 2, false));
    try std.testing.expect(signature(&a, 1, false) != signature(&a, 1, true));
    try std.testing.expectEqual(signature(&a, 1, false), signature(&a, 1, false));
}
