//! Native host of the production notification deck painter. No second layout
//! or notification store: only scene bounds, input routing and timed repaint.
const std = @import("std");
const ui = @import("ui");
const view = @import("../notifications/center_view.zig");
const countdown = @import("../notifications/countdown.zig");
const Manager = @import("../notifications/native_manager.zig").Manager;
const panel = @import("../transfers/popup.zig");
const Box = @import("native.zig").Box;
const Rect = ui.widgets.field.Rect;
const Hit = panel.Hit;
const Focus = panel.Focus;
const button = ui.widgets.button;
const Popup = @This();

manager: ?*Manager = null,
center: view.State = .{},
countdown_running: bool = false,
countdown_painted_ms: i64 = 0,
open: bool = false,
box: Box = .{},
factor: f32 = 1,
height: f32 = 0,
footer_height: f32 = panel.footer,
list_top: f32 = panel.header,
scroll: f32 = 0,
content_height: f32 = 0,
pointer: ?[2]f32 = null,
hits: [768]Hit = undefined,
hit_count: usize = 0,
paint_revision: u64 = 0,
pressed: ?Hit = null,
press_revision: u64 = 0,
icon_service: ?*@import("../icon_service.zig").IconService = null,
focus: ?Hit = null,
revision: u64 = 0,
enabled: bool = false,

pub fn show(self: *Popup) void {
    if (self.manager == null or !self.enabled or self.manager.?.locked) return;
    self.open = true;
    self.scroll = 0;
    self.focus = null;
    self.pointer = null;
    self.pressed = null;
    const m = self.manager.?;
    m.setPresentation(m.locked, true, m.game_dnd);
    self.center.prepare(self.manager);
}

pub fn dismiss(self: *Popup) void {
    if (!self.open) return;
    self.open = false;
    self.countdown_running = false;
    self.pressed = null;
    self.focus = null;
    self.pointer = null;
    if (self.manager) |m| m.setPresentation(m.locked, false, m.game_dnd);
    self.box = .{};
}

pub fn visible(self: *const Popup) bool {
    return self.box.width > 0 and self.box.height > 0;
}

fn updateDelay(delay: *c_int, next: i64) void {
    const value: c_int = @intCast(@min(@as(i64, std.math.maxInt(c_int)), @max(1, next)));
    delay.* = if (delay.* <= 0) value else @min(delay.*, value);
}

pub fn tick(self: *Popup, delay: *c_int) bool {
    const m = self.manager orelse return false;
    const now = ui.anim.nowMs();
    if (!self.open and self.pointer != null and m.preview.phase == .showing)
        m.preview.deadline_ms = now +| 5000;
    var changed = m.tick(now, ui.anim.reducedMotion() or !ui.anim.enabled());
    changed = changed or self.revision != m.history_revision;
    self.revision = m.history_revision;
    if (m.nextDelay(now)) |next| updateDelay(delay, next);
    // Only a ring actually painted into the visible popup can request the
    // existing panel clock. Hidden cards, indefinite expiry and reduced
    // motion never sustain a redraw loop.
    if (!self.visible() or m.locked or (!self.open and m.preview.id == null)) self.countdown_running = false;
    if (self.countdown_running) {
        if (!countdown.enabled() or countdown.due(now, self.countdown_painted_ms)) changed = true;
        if (countdown.enabled()) updateDelay(delay, countdown.frame_ms);
    }
    if (self.open) {
        if (self.focus) |f| if (view.recordHit(f.focus) and self.paint_revision != m.history_revision) {
            self.focus = null;
        };
        if (self.center.step(now, self.manager)) changed = true;
        if (self.center.animating()) updateDelay(delay, 16);
    }
    return changed;
}

pub fn layout(self: *Popup, work: Box, anchor: Box) void {
    const previous_box = self.box;
    self.box = .{};
    defer if (!std.meta.eql(previous_box, self.box)) {
        // A previous pointer position belongs to the old geometry.
        self.pointer = null;
        self.pressed = null;
    };
    const m = self.manager orelse return;
    if (!self.enabled or anchor.width <= 0 or work.width <= 0 or work.height <= 0 or m.locked) return;
    const preview = !self.open;
    if (preview and m.preview.id == null) return;
    const room_w: f32 = @floatFromInt(@max(1, work.width - 24));
    const room_h: f32 = @floatFromInt(@max(1, work.height - 24));
    self.factor = @min(1, @min(room_w / panel.width, room_h / 240));
    if (preview) {
        const id = m.preview.id.?;
        self.list_top = 0;
        self.footer_height = 0;
        self.height = view.cardHeight(m, id) + 16;
        self.scroll = 0;
        // Fold towards the tray anchor without changing record lifetime.
        self.factor = @min(self.factor, room_h / self.height);
        self.factor *= 1 - 0.95 * m.preview.foldProgress(ui.anim.nowMs());
    } else {
        self.center.prepare(self.manager);
        self.list_top = panel.header;
        self.footer_height = panel.footer;
        self.content_height = self.center.contentHeight();
        self.height = @min(self.list_top + self.content_height + self.footer_height, room_h / self.factor);
        self.scroll = std.math.clamp(self.scroll, 0, self.maxScroll());
    }
    const w: i32 = @min(work.width, @max(1, @as(i32, @intFromFloat(@round(panel.width * self.factor)))));
    const h: i32 = @min(work.height, @max(1, @as(i32, @intFromFloat(@round(self.height * self.factor)))));
    const ax = anchor.x + @divTrunc(anchor.width, 2);
    const ay = anchor.y + @divTrunc(anchor.height, 2);
    const x = if (anchor.x + anchor.width <= work.x) work.x + 12 else if (anchor.x >= work.x + work.width) work.x + work.width - w - 12 else ax - @divTrunc(w, 2);
    const y = if (anchor.y + anchor.height <= work.y) work.y + 12 else if (anchor.y >= work.y + work.height) work.y + work.height - h - 12 else ay - @divTrunc(h, 2);
    self.box = .{ .x = std.math.clamp(x, work.x, work.x + work.width - w), .y = std.math.clamp(y, work.y, work.y + work.height - h), .width = w, .height = h };
}

fn maxScroll(self: *const Popup) f32 {
    return @max(0, self.content_height - (self.height - self.list_top - self.footer_height));
}

pub fn listClip(self: *Popup) Rect {
    return .{ .x = 8, .y = self.list_top, .w = panel.width - 16, .h = self.height - self.footer_height - self.list_top };
}

fn same(a: Hit, b: Hit) bool {
    return a.focus == b.focus and a.id == b.id;
}

fn contains(rect: Rect, p: [2]f32) bool {
    return p[0] >= rect.x and p[0] < rect.x + rect.w and p[1] >= rect.y and p[1] < rect.y + rect.h;
}

fn clipped(rect: Rect, clip: Rect) Rect {
    const x = @max(rect.x, clip.x);
    const y = @max(rect.y, clip.y);
    return .{ .x = x, .y = y, .w = @max(0, @min(rect.x + rect.w, clip.x + clip.w) - x), .h = @max(0, @min(rect.y + rect.h, clip.y + clip.h) - y) };
}

pub fn addHit(self: *Popup, rect: Rect, role: Focus, id: u64) button.State {
    const box = switch (role) {
        .deck_toggle, .notification_read, .notification_action, .notification_dismiss => clipped(rect, self.listClip()),
        else => rect,
    };
    if (box.w <= 0 or box.h <= 0 or self.hit_count == self.hits.len) return .{};
    const hit: Hit = .{ .box = box, .focus = role, .id = id };
    self.hits[self.hit_count] = hit;
    self.hit_count += 1;
    const hover = if (self.pointer) |p| contains(box, p) else false;
    return .{
        .focused = if (self.focus) |f| same(hit, f) else false,
        .pointer = if (hover) .hover else .idle,
    };
}

pub fn addGlow(self: *Popup, rect: Rect, enabled: bool, radius: f32, clip: ?Rect) ui.interaction_surface.ProximitySample {
    var entry: ui.interaction_surface.GlowEntry = .{ .rect = rect, .enabled = enabled, .radius = radius, .clip = clip };
    return ui.interaction_surface.glowEntrySample(&entry, self.pointer);
}

pub fn hitGlow(self: *Popup, rect: Rect, role: Focus, id: u64, clip: ?Rect) button.State {
    const state = self.addHit(rect, role, id);
    const glow = self.addGlow(rect, true, 0, clip);
    return .{ .focused = state.focused, .pointer = state.pointer, .proximity_distance = glow.distance, .proximity_x = glow.x, .proximity_y = glow.y };
}

pub fn motion(self: *Popup, x: f64, y: f64, inside: bool) bool {
    const interactive = self.open or if (self.manager) |m| m.preview.phase == .showing else false;
    const next: ?[2]f32 = if (inside and interactive and self.visible() and x >= @as(f64, @floatFromInt(self.box.x)) and x < @as(f64, @floatFromInt(self.box.x + self.box.width)) and y >= @as(f64, @floatFromInt(self.box.y)) and y < @as(f64, @floatFromInt(self.box.y + self.box.height)))
        .{ @as(f32, @floatCast(x - @as(f64, @floatFromInt(self.box.x)))) / self.factor, @as(f32, @floatCast(y - @as(f64, @floatFromInt(self.box.y)))) / self.factor }
    else
        null;
    const changed = !std.meta.eql(next, self.pointer);
    self.pointer = next;
    if (!inside) self.pressed = null;
    return changed;
}

fn hitAt(self: *const Popup) ?Hit {
    const p = self.pointer orelse return null;
    var i = self.hit_count;
    while (i > 0) {
        i -= 1;
        if (contains(self.hits[i].box, p)) return self.hits[i];
    }
    return null;
}

pub fn click(self: *Popup, pressed: bool) bool {
    const m = self.manager orelse return false;
    if (!self.open and (self.pointer == null or m.preview.phase != .showing)) {
        const had_press = self.pressed != null;
        self.pressed = null;
        return had_press;
    }
    if (pressed) {
        self.pressed = self.hitAt();
        self.press_revision = self.paint_revision;
        return true;
    }
    const old = self.pressed;
    self.pressed = null;
    if (self.pointer == null) {
        self.dismiss();
        return true;
    }
    if (m.history_revision != self.paint_revision or m.history_revision != self.press_revision) return true;
    if (old) |a| if (self.hitAt()) |b| if (same(a, b)) {
        if (!self.open and b.focus == .notification_read) {
            if (!view.invokeDefault(m, @intCast(b.id))) {
                m.markHistoryRead(@intCast(b.id));
                self.show();
            }
        } else if (!self.open) {
            switch (b.focus) {
                .notification_action, .notification_dismiss => self.center.run(b, self.manager, ui.anim.nowMs()),
                else => self.show(),
            }
        } else self.center.run(b, self.manager, ui.anim.nowMs());
    };
    return true;
}

pub fn wheel(self: *Popup, delta: f32) bool {
    if (!self.open) return false;
    const before = self.scroll;
    self.scroll = std.math.clamp(self.scroll + delta / self.factor, 0, self.maxScroll());
    self.pressed = null;
    self.focus = null;
    return before != self.scroll;
}

pub fn key(self: *Popup, sym: u32, shift: bool) bool {
    const m = self.manager orelse return false;
    if (!self.open) return false;
    const c = @import("c_gfx");
    switch (sym) {
        c.XKB_KEY_Escape => self.dismiss(),
        c.XKB_KEY_Page_Down => _ = self.wheel(240),
        c.XKB_KEY_Page_Up => _ = self.wheel(-240),
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_Down, c.XKB_KEY_Up => {
            if (self.hit_count == 0) return true;
            const backward = shift or sym == c.XKB_KEY_ISO_Left_Tab or sym == c.XKB_KEY_Up;
            var index: ?usize = null;
            if (self.focus) |f| for (self.hits[0..self.hit_count], 0..) |hit, i| {
                if (same(f, hit)) {
                    index = i;
                    break;
                }
            };
            const next = if (index) |i| if (backward) (i + self.hit_count - 1) % self.hit_count else (i + 1) % self.hit_count else if (backward) self.hit_count - 1 else 0;
            self.focus = self.hits[next];
        },
        c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (self.focus) |f| {
            if (m.history_revision != self.paint_revision) return true;
            for (self.hits[0..self.hit_count]) |hit| if (same(f, hit)) {
                self.center.run(hit, self.manager, ui.anim.nowMs());
                break;
            };
        },
        else => {},
    }
    return true;
}

pub fn paint(self: *Popup, ptr: [*c]u32) bool {
    const m = self.manager orelse return false;
    if (!self.visible()) return false;
    const pixels = ptr[0..@intCast(self.box.width * self.box.height)];
    @memset(pixels, 0);
    var renderer = ui.paint.Renderer.init(pixels, self.box.width, self.box.height, self.factor);
    var colors = ui.theme.shellPalette();
    // Native currently has no popup backdrop filter. Use the existing
    // popup/window token instead of a nearly transparent glass surface.
    if (!self.open and colors.notification_bg == null) colors.notification_bg = colors.popup_bg orelse colors.window_bg;
    renderer.palette = colors;
    self.hit_count = 0;
    const was_countdown_running = self.countdown_running;
    self.countdown_running = false;
    self.countdown_painted_ms = ui.anim.nowMs();
    if (self.focus) |f| if (view.recordHit(f.focus) and self.paint_revision != m.history_revision) {
        self.focus = null;
    };
    self.paint_revision = m.history_revision;
    if (self.open) {
        renderer.fillRect(0, 0, panel.width, self.height, .{ .color = colors.popup_bg orelse colors.window_bg, .radius = colors.popup_radius });
        view.paintHeader(self, &renderer);
        renderer.clip = self.listClip();
        view.paintListFor(self, &renderer, self.manager, self.factor);
        renderer.clip = null;
        view.paintFooter(self, &renderer);
        const scrollbar = ui.widgets.scrollbar;
        const viewport = self.height - self.list_top - self.footer_height;
        const strip = scrollbar.gutter(ui.theme.global.scrollbar_width);
        if (scrollbar.Geometry.compute(.vertical, .{ .x = panel.width - strip, .y = self.list_top, .w = strip, .h = viewport }, viewport, self.content_height, self.scroll)) |g|
            scrollbar.paint(&renderer, scrollbar.look(g, .{}, ui.theme.global.scrollbar_width, colors));
    } else if (m.preview.id) |id| {
        if (m.historyIndex(id)) |index| {
            const h = view.cardHeight(m, id);
            const rec = &m.history.items[index];
            var artwork: ?ui.paint.Image = if (m.preview_image) |image| .{ .pixels = image.pixels, .width = image.width, .height = image.height } else null;
            if (artwork == null and rec.app_icon.len != 0) if (self.icon_service) |service| {
                switch (service.request(rec.app_icon, 24)) {
                    .ready => |icon| artwork = .{ .pixels = icon.pixels, .width = icon.size, .height = icon.size },
                    else => {},
                }
            };
            view.paintCard(self, &renderer, m, self.factor, rec, 8, h, h, 0, false, artwork);
            // Preview hits use State.run too, but never build a deck projection.
            // Bind dispatch to the revision that actually painted this card.
            self.center.revision = self.paint_revision;
        }
    }
    // The panel computes its delay before painting. Wake once when the
    // first visible ring appears so the next panel step can arm its normal
    // clock; no history mutation and no separate timer.
    if (!was_countdown_running and self.countdown_running) {
        if (m.changed) |callback| callback(m.context);
    }
    return true;
}

pub fn snapshot(self: *const Popup, mem: std.mem.Allocator) ?ui.client_inspection.MenuState {
    const m = self.manager orelse return null;
    if (!self.visible() or m.locked or m.history_revision != self.paint_revision) return null;
    if (!self.open and m.preview.phase != .showing) return null;
    var rows: std.ArrayList(ui.client_inspection.MenuRow) = .empty;
    for (self.hits[0..self.hit_count], 0..) |hit, i| {
        const id = std.fmt.allocPrint(mem, "notifications/{s}/{d}/{d}", .{ @tagName(hit.focus), hit.id, i }) catch return null;
        rows.append(mem, .{ .id = id, .rect = .{
            .x = @as(f64, @floatFromInt(self.box.x)) + @as(f64, hit.box.x * self.factor),
            .y = @as(f64, @floatFromInt(self.box.y)) + @as(f64, hit.box.y * self.factor),
            .w = hit.box.w * self.factor,
            .h = hit.box.h * self.factor,
        } }) catch return null;
    }
    return .{ .kind = if (self.open) "notifications" else "notification-preview", .rows = rows.items };
}

fn renderForTest(popup: *Popup, work: Box, anchor: Box) !void {
    popup.layout(work, anchor);
    try std.testing.expect(popup.visible());
    const pixels = try std.testing.allocator.alloc(u32, @intCast(popup.box.width * popup.box.height));
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(popup.paint(pixels.ptr));
    try std.testing.expect(pixels[@intCast(popup.box.width * @divTrunc(popup.box.height, 2) + @divTrunc(popup.box.width, 2))] != 0);
}

fn pointAt(popup: *Popup, role: Focus, id: ?u64) !void {
    // Last registered hit wins where the row and its button overlap.
    var i = popup.hit_count;
    while (i > 0) {
        i -= 1;
        const hit = popup.hits[i];
        if (hit.focus != role or (id != null and hit.id != id.?)) continue;
        _ = popup.motion(
            @as(f64, @floatFromInt(popup.box.x)) + (hit.box.x + hit.box.w / 2) * popup.factor,
            @as(f64, @floatFromInt(popup.box.y)) + (hit.box.y + hit.box.h / 2) * popup.factor,
            true,
        );
        return;
    }
    return error.HitNotFound;
}

fn clickTest(popup: *Popup, role: Focus, id: ?u64) !void {
    try pointAt(popup, role, id);
    try std.testing.expect(popup.click(true));
    try std.testing.expect(popup.click(false));
}

test "native notification center paints shared deck and routes actual actions" {
    const a = std.testing.allocator;
    var m: Manager = .{ .allocator = a };
    defer m.deinit();
    const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "open", .label = "Open" }};
    const old = try m.postNotification("Files", 0, "", "Old", "Old body", &actions, 1, false, false, 20000, "files", null);
    const newest = try m.postNotification("Files", 0, "", "Newest", "New body", &actions, 1, false, false, 20000, "files", null);
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 850, .y = 650, .width = 40, .height = 40 };
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(!popup.open and popup.visible());
    try clickTest(&popup, .notification_read, newest);
    try std.testing.expect(popup.open and m.preview.id == null);
    try renderForTest(&popup, work, anchor);
    try std.testing.expectEqual(@as(usize, 1), popup.center.projection.len);
    try std.testing.expectEqual(@as(usize, 2), popup.center.projection.decks[0].len);
    try clickTest(&popup, .deck_toggle, newest);
    // Complete the production deck animation without wall-clock sleeps.
    const later = ui.anim.nowMs() + 10000;
    _ = popup.center.step(later, popup.manager);
    try renderForTest(&popup, work, anchor);
    try pointAt(&popup, .notification_read, old);
    const packed_id = (@as(u64, newest) << 32);
    try clickTest(&popup, .notification_action, packed_id);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(newest).len);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(old).len);
    try renderForTest(&popup, work, anchor);
    try clickTest(&popup, .notifications_dnd, null);
    try std.testing.expect(m.dnd);
    try renderForTest(&popup, work, anchor);
    try clickTest(&popup, .notifications_mark_all, null);
    try std.testing.expectEqual(@as(usize, 0), m.unreadCount());
    try renderForTest(&popup, work, anchor);
    try clickTest(&popup, .notifications_clear, null);
    try std.testing.expectEqual(@as(usize, 0), m.history.items.len);
}

test "native notification center rejects stale action press across replacement repaint" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "open", .label = "Open" }};
    const actions2 = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "new", .label = "New action" }};
    const id = try m.postNotification("Files", 0, "", "Old", "", &actions, 1, false, false, 20000, "files", null);
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 850, .y = 650, .width = 40, .height = 40 };
    popup.show();
    try renderForTest(&popup, work, anchor);
    try pointAt(&popup, .notification_action, @as(u64, id) << 32);
    try std.testing.expect(popup.click(true));
    _ = try m.postNotification("Files", id, "", "Changed", "", &actions2, 1, false, false, 20000, "files", null);
    try renderForTest(&popup, work, anchor);
    try pointAt(&popup, .notification_action, @as(u64, id) << 32);
    try std.testing.expect(popup.click(false));
    try std.testing.expectEqualStrings("new", m.liveActions(id)[0].key);
    try clickTest(&popup, .notification_action, @as(u64, id) << 32);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(id).len);
}

test "native notification center stays within small outputs and blocks locked previews" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    _ = try m.postNotification("Files", 0, "", "Notice", "Body", &.{}, 1, false, false, 20000, "files", null);
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .x = 44, .width = 320, .height = 220 };
    const anchor: Box = .{ .x = 0, .y = 170, .width = 44, .height = 40 };
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(popup.box.x >= work.x and popup.box.x + popup.box.width <= work.x + work.width);
    try std.testing.expect(popup.box.y >= work.y and popup.box.y + popup.box.height <= work.y + work.height);
    popup.show();
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(popup.box.width <= work.width and popup.box.height <= work.height);
    const c = @import("c_gfx");
    try std.testing.expect(popup.key(c.XKB_KEY_Escape, false));
    m.setPresentation(true, false, false);
    _ = try m.postNotification("Files", 0, "", "Private", "Body", &.{}, 2, false, false, 20000, "files", null);
    popup.layout(work, anchor);
    try std.testing.expect(!popup.visible() and popup.snapshot(std.testing.allocator) == null);
}

test "native notification center folds a preview without taking keyboard focus" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    _ = try m.postNotification("Files", 0, "", "Notice", "Body", &.{}, 1, false, false, 20000, "files", null);
    var bar: @import("native.zig") = .{};
    bar.notices.manager = &m;
    bar.notices.enabled = true;
    const work: Box = .{ .width = 800, .height = 600 };
    const anchor: Box = .{ .x = 730, .y = 600, .width = 40, .height = 40 };
    try renderForTest(&bar.notices, work, anchor);
    try std.testing.expect(!bar.menuOpen() and bar.menuVisible());
    const width = bar.notices.box.width;
    m.preview.beginFold(ui.anim.nowMs() - 165, false);
    try renderForTest(&bar.notices, work, anchor);
    try std.testing.expect(bar.notices.box.width < width and !bar.menuOpen());
    m.setPresentation(true, false, false);
    try std.testing.expect(!bar.menuVisible());
}

test "native grouped default body, count-chevron and dismiss are independent" {
    inline for (.{ 900, 400 }) |work_width| {
        var m: Manager = .{ .allocator = std.testing.allocator };
        defer m.deinit();
        const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "default", .label = "" }};
        const old = try m.postNotification("Firefox", 0, "", "Old", "", &actions, 1, false, false, -1, "firefox", null);
        const newest = try m.postNotification("Firefox", 0, "", "Newest", "", &actions, 1, false, false, -1, "firefox", null);
        const now = ui.anim.nowMs();
        _ = m.tick(now + 5200, true);
        try std.testing.expect(m.preview.id == null);
        var popup: Popup = .{ .manager = &m, .enabled = true };
        popup.show();
        const work: Box = .{ .width = work_width, .height = 650 };
        const anchor: Box = .{ .x = work_width - 40, .y = 650, .width = 40, .height = 40 };
        try renderForTest(&popup, work, anchor);
        try pointAt(&popup, .deck_toggle, newest);
        const fold = popup.hitAt().?;
        try std.testing.expectEqual(@as(f32, 64), fold.box.w);
        try std.testing.expectEqual(@as(f32, 44), fold.box.h);
        try pointAt(&popup, .notification_dismiss, newest);
        const dismiss_hit = popup.hitAt().?;
        try std.testing.expectEqual(@as(f32, 44), dismiss_hit.box.w);
        try std.testing.expectEqual(@as(f32, 44), dismiss_hit.box.h);
        try std.testing.expect(fold.box.x + fold.box.w < dismiss_hit.box.x);
        try clickTest(&popup, .deck_toggle, newest);
        try std.testing.expectEqual(@as(usize, 1), m.liveActions(newest).len);
        _ = popup.center.step(now + 10000, popup.manager);
        try renderForTest(&popup, work, anchor);
        try clickTest(&popup, .notification_read, newest);
        try std.testing.expectEqual(@as(usize, 0), m.liveActions(newest).len);
        try std.testing.expectEqual(@as(usize, 1), m.liveActions(old).len);
        try renderForTest(&popup, work, anchor);
        // Keyboard activation of the separately registered dismiss control
        // must not invoke the body's default action.
        try pointAt(&popup, .notification_dismiss, newest);
        popup.focus = popup.hitAt().?;
        try std.testing.expect(popup.key(@import("c_gfx").XKB_KEY_Return, false));
        try std.testing.expect(m.historyIndex(newest) == null);
        try std.testing.expectEqual(@as(usize, 1), m.liveActions(old).len);
    }
}

test "shared notification card dispatch rejects same-id replacement before repaint" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "default", .label = "" }};
    const id = try m.postNotification("Browser", 0, "", "Old", "", &actions, 1, false, false, -1, "browser", null);
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 850, .y = 650, .width = 40, .height = 40 };
    popup.show();
    try renderForTest(&popup, work, anchor);
    try pointAt(&popup, .notification_read, id);
    const cached_hit = popup.hitAt().?;
    popup.focus = cached_hit;
    try std.testing.expectEqual(id, try m.postNotification("Browser", id, "", "Unseen replacement", "", &actions, 1, false, false, -1, "browser", null));
    // Classic dispatches the cached painted hit directly into the shared
    // State.run, not through the native press/release revision guard.
    popup.center.run(cached_hit, popup.manager, ui.anim.nowMs());
    try std.testing.expect(m.history.items[0].unread);
    try std.testing.expect(!m.history.items[0].closed);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(id).len);
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(popup.focus == null);
    try clickTest(&popup, .notification_read, id);
    try std.testing.expectEqual(@as(?u32, 2), m.history.items[0].close_reason);
}

test "native preview dispatch accepts fresh explicit buttons and rejects stale replacement press" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "open", .label = "Open" }};
    const replacement = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "review", .label = "Review" }};
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 850, .y = 650, .width = 40, .height = 40 };

    const fresh = try m.postNotification("Files", 0, "", "Fresh preview", "", &actions, 1, false, false, 20000, "files", null);
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(!popup.open);
    try clickTest(&popup, .notification_action, @as(u64, fresh) << 32);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(fresh).len);
    try std.testing.expectEqual(@as(?u32, 2), m.history.items[m.historyIndex(fresh).?].close_reason);

    const id = try m.postNotification("Files", 0, "", "Old preview", "", &actions, 1, false, false, 20000, "files", null);
    try renderForTest(&popup, work, anchor);
    try pointAt(&popup, .notification_action, @as(u64, id) << 32);
    try std.testing.expect(popup.click(true));
    try std.testing.expectEqual(id, try m.postNotification("Files", id, "", "New preview", "", &replacement, 1, false, false, 20000, "files", null));
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(!popup.open);
    try pointAt(&popup, .notification_action, @as(u64, id) << 32);
    try std.testing.expect(popup.click(false));
    try std.testing.expectEqualStrings("review", m.liveActions(id)[0].key);
    try std.testing.expect(!m.history.items[m.historyIndex(id).?].closed);
    try clickTest(&popup, .notification_action, @as(u64, id) << 32);
    try std.testing.expectEqual(@as(?u32, 2), m.history.items[m.historyIndex(id).?].close_reason);
}

test "shared notification X and chevron reject a cached front after a newer card arrives" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "default", .label = "" }};
    const older = try m.postNotification("Browser", 0, "", "Older", "", &actions, 1, false, false, -1, "browser", null);
    const front = try m.postNotification("Browser", 0, "", "Front", "", &actions, 1, false, false, -1, "browser", null);
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 850, .y = 650, .width = 40, .height = 40 };
    popup.show();
    try renderForTest(&popup, work, anchor);
    try pointAt(&popup, .deck_toggle, front);
    const cached_fold = popup.hitAt().?;
    try pointAt(&popup, .notification_dismiss, front);
    const cached_x = popup.hitAt().?;
    popup.focus = cached_x;

    const newest = try m.postNotification("Browser", 0, "", "New front", "", &actions, 1, false, false, -1, "browser", null);
    // Classic dispatches the painted hit directly into State.run. Neither
    // stale row control may act on the deck before its new front is painted.
    popup.center.run(cached_fold, popup.manager, ui.anim.nowMs());
    popup.center.run(cached_x, popup.manager, ui.anim.nowMs());
    try std.testing.expect(!popup.center.slots[0].open);
    try std.testing.expect(m.historyIndex(older) != null and m.historyIndex(front) != null and m.historyIndex(newest) != null);

    try renderForTest(&popup, work, anchor);
    try std.testing.expect(popup.focus == null);
    try clickTest(&popup, .notification_dismiss, newest);
    try std.testing.expect(m.historyIndex(newest) == null);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(front).len);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(older).len);
}

test "native countdown runs only for a painted finite card and uses the panel wake" {
    const old_enabled = ui.anim.enabled();
    const old_reduced = ui.anim.reducedMotion();
    defer {
        ui.anim.setEnabled(old_enabled);
        ui.anim.setReducedMotion(old_reduced);
        ui.anim.setNowMs(null);
    }
    ui.anim.setEnabled(true);
    ui.anim.setReducedMotion(false);
    ui.anim.setNowMs(1000);
    const Wake = struct {
        fn changed(context: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    };
    var wakes: usize = 0;
    var m: Manager = .{ .allocator = std.testing.allocator, .context = &wakes, .changed = Wake.changed };
    defer m.deinit();
    const actions = [_]@import("../notifications/toast.zig").ActionPair{.{ .key = "default", .label = "" }};
    const finite = try m.postNotification("Browser", 0, "", "Finite", "", &actions, 1, false, false, 10000, "browser", null);
    const indefinite = try m.postNotification("Browser", 0, "", "Retained", "", &actions, 1, false, false, -1, "browser", null);
    try std.testing.expect(m.countdown(indefinite, 1000) == null);
    try std.testing.expectEqual(@as(f64, 0.5), m.countdown(finite, 6000).?.fraction);
    var popup: Popup = .{ .manager = &m, .enabled = true };
    const work: Box = .{ .width = 900, .height = 650 };
    const anchor: Box = .{ .x = 850, .y = 650, .width = 40, .height = 40 };
    popup.show();
    try renderForTest(&popup, work, anchor);
    // The finite older row is hidden in the collapsed deck, no timer.
    try std.testing.expect(!popup.countdown_running);
    try clickTest(&popup, .deck_toggle, indefinite);
    ui.anim.setNowMs(2000);
    _ = popup.center.step(2000, popup.manager);
    const before = wakes;
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(popup.countdown_running);
    try std.testing.expectEqual(before + 1, wakes);
    try renderForTest(&popup, work, anchor);
    try std.testing.expectEqual(before + 1, wakes);
    ui.anim.setNowMs(2032);
    var delay: c_int = 0;
    try std.testing.expect(popup.tick(&delay));
    try std.testing.expectEqual(@as(c_int, countdown.frame_ms), delay);
    try clickTest(&popup, .deck_toggle, indefinite);
    ui.anim.setNowMs(3000);
    _ = popup.center.step(3000, popup.manager);
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(!popup.countdown_running);
    delay = 0;
    _ = popup.tick(&delay);
    try std.testing.expect(delay > countdown.frame_ms); // quiet expiry only

    // A finite preview continues to use the true deadline when hovering
    // extends only the presentation's hold time.
    popup.dismiss();
    const preview = try m.postNotification("Other", 0, "", "Timed preview", "", &actions, 1, false, false, 10000, "other", null);
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(popup.countdown_running);
    try pointAt(&popup, .notification_read, preview);
    ui.anim.setNowMs(4000);
    delay = 0;
    _ = popup.tick(&delay);
    try std.testing.expectEqual(@as(i64, 9000), m.preview.deadline_ms);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), m.countdown(preview, 4000).?.fraction, 0.0001);
    ui.anim.setReducedMotion(true);
    try renderForTest(&popup, work, anchor);
    try std.testing.expect(!popup.countdown_running);
}
