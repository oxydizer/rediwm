//! Notification history and protocol endpoint for the opt-in native shell.
//! A preview is a presentation of a live record, never its lifetime owner.
const std = @import("std");
const wl = @import("wayland").server.wl;
const dbus = @import("dbus");
const wire = dbus.wire;
const anim = @import("ui").anim;
const config = @import("config");
const history_mod = @import("history.zig");
const model = @import("center_model.zig");
const policy = @import("policy.zig");
const handlers = @import("dbus_handlers.zig");
const toast = @import("toast.zig");
const image_mod = @import("image.zig");
const Notice = @import("../audio/sound_policy.zig").Notice;
const log = std.log.scoped(.native_notifications);

pub const Manager = struct {
    allocator: std.mem.Allocator,
    rules: []const config.loader.NotificationRule = &.{},
    history: std.ArrayList(history_mod.NotificationRecord) = .empty,
    history_revision: u64 = 0,
    action_owner_watch_ready: bool = false,
    next_id: u32 = 1,
    dnd: bool = false,
    locked: bool = false,
    game_dnd: bool = false,
    center_open: bool = false,
    preview: model.Preview = .{},
    // Immutable receipt of the preview's original delivery hints. Keep it
    // only until that preview clears, including its closing animation.
    preview_delivery: ?struct { id: u32, resident: bool, transient: bool, expire_at_ms: ?i64 } = null,
    fixture_inspection_bus: bool = false,
    owned_name_once: bool = false,
    preview_image: ?image_mod.DecodedImage = null,
    conn: ?*dbus.Connection = null,
    context: ?*anyopaque = null,
    changed: ?*const fn (?*anyopaque) void = null,
    activation_token: ?*const fn (?*anyopaque) ?[]const u8 = null,
    heard: ?*const fn (?*anyopaque, Notice) void = null,
    // Synchronous receipt for the one center click that queued both signals.
    last_default_activation: ?u32 = null,

    const History = history_mod.Operations(Manager);
    pub const reserveHistory = History.reserveHistory;
    pub const prepareHistory = History.prepareHistory;
    pub const commitHistory = History.commitHistory;
    pub const historyIndex = History.historyIndex;
    pub const updateHistoryClosed = History.updateHistoryClosed;
    pub const markHistoryRead = History.markHistoryRead;
    pub const markAllHistoryRead = History.markAllHistoryRead;
    pub const dismissHistory = History.dismissHistory;
    pub const unreadCount = History.unreadCount;
    pub const centerProjection = History.centerProjection;
    pub const clearHistory = History.clearHistory;
    pub const expireQuiet = History.expireQuiet;
    pub const quietWake = History.quietWake;
    pub const actionOwnerAllows = History.actionOwnerAllows;
    pub const retireActionOwner = History.retireActionOwner;

    pub fn deinit(self: *Manager) void {
        if (self.conn) |conn| {
            conn.on_disconnect = null;
            conn.destroy();
        }
        self.clearPreview();
        for (self.history.items) |record| record.deinit(self.allocator);
        self.history.deinit(self.allocator);
    }

    pub fn historyChanged(self: *Manager) void {
        if (self.preview.id) |id| if (self.historyIndex(id) == null) self.clearPreview();
        self.history_revision +%= 1;
        if (self.changed) |callback| callback(self.context);
    }

    pub fn connect(self: *Manager, loop: *wl.EventLoop, env: std.process.Environ, external_daemon: bool) !void {
        // Nested/test sessions must not steal the running desktop's service.
        const force = if (env.getPosix("REDIWM_FORCE_DBUS")) |value| !std.mem.eql(u8, value, "0") else false;
        const activation = @import("../session/activation.zig");
        if (external_daemon or (!force and !activation.shouldPublish(activation.viewFromEnviron(env)))) return;
        const fixture_inspection_bus = @import("private_inspection.zig").fixtureBus(env);
        const conn = try dbus.Connection.openSession(self.allocator, loop, env);
        errdefer conn.destroy();
        const method = handlers.For(Manager);
        const interface = "org.freedesktop.Notifications";
        const path = "/org/freedesktop/Notifications";
        try conn.register(.{ .path = path, .interface = interface, .member = "GetCapabilities", .owner = self, .callback = method.handleGetCapabilities });
        try conn.register(.{ .path = path, .interface = interface, .member = "GetServerInformation", .owner = self, .callback = method.handleGetServerInformation });
        try conn.register(.{ .path = path, .interface = interface, .member = "Notify", .owner = self, .callback = method.handleNotify });
        try conn.register(.{ .path = path, .interface = interface, .member = "CloseNotification", .owner = self, .callback = method.handleCloseNotification });
        _ = try conn.hello(self, onHello);
        self.conn = conn;
        self.fixture_inspection_bus = fixture_inspection_bus;
        self.owned_name_once = false;
        conn.on_disconnect = .{ .owner = self, .callback = onDisconnect };
    }

    fn onDisconnect(owner: ?*anyopaque) void {
        const self: *Manager = @ptrCast(@alignCast(owner orelse return));
        self.action_owner_watch_ready = false;
        self.fixture_inspection_bus = false;
        self.owned_name_once = false;
        self.retireActionOwner(null);
    }

    fn onHello(owner: ?*anyopaque, conn: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        _ = result catch |err| {
            log.warn("Hello failed: {t}", .{err});
            return;
        };
        const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
        handlers.For(Manager).watchActionOwners(mgr, conn) catch |err| {
            log.warn("Notification owner watch failed: {t}", .{err});
        };
        // DO_NOT_QUEUE: never replace an existing daemon.
        _ = conn.requestName("org.freedesktop.Notifications", 4, owner, onName) catch |err| {
            log.warn("RequestName failed: {t}", .{err});
        };
    }

    fn onName(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
        const message = result catch return;
        var body = message.body;
        const status = body.uint32() catch return;
        if (status == 1 or status == 4) {
            const self: *Manager = @ptrCast(@alignCast(owner orelse return));
            self.owned_name_once = true;
        } else log.info("notification service already owned", .{});
    }

    pub fn postNotification(self: *Manager, app_name: []const u8, replaces_id: u32, app_icon: []const u8, summary: []const u8, body: []const u8, actions: []const toast.ActionPair, urgency_arg: u8, resident: bool, transient: bool, timeout_ms: i32, desktop_entry: []const u8, image: ?image_mod.DecodedImage) !u32 {
        return self.postAtTransient(app_name, replaces_id, app_icon, summary, body, actions, urgency_arg, resident, transient, timeout_ms, desktop_entry, image, anim.nowMs());
    }

    pub fn postAt(self: *Manager, app_name: []const u8, replaces_id: u32, app_icon: []const u8, summary: []const u8, body: []const u8, actions: []const toast.ActionPair, urgency_arg: u8, resident: bool, timeout_ms: i32, desktop_entry: []const u8, image: ?image_mod.DecodedImage, now: i64) !u32 {
        return self.postAtTransient(app_name, replaces_id, app_icon, summary, body, actions, urgency_arg, resident, false, timeout_ms, desktop_entry, image, now);
    }

    fn postAtTransient(self: *Manager, app_name: []const u8, replaces_id: u32, app_icon: []const u8, summary: []const u8, body: []const u8, actions: []const toast.ActionPair, urgency_arg: u8, resident: bool, transient: bool, timeout_ms: i32, desktop_entry: []const u8, image: ?image_mod.DecodedImage, now: i64) !u32 {
        var owned_image = image;
        defer if (owned_image) |*decoded| decoded.deinit(self.allocator);
        const decision = policy.decide(self.rules, app_name, desktop_entry, urgency_arg, self.dnd or self.game_dnd);
        const replacement = if (self.historyIndex(replaces_id)) |index| self.history.items[index].quiet != null else false;
        const id = if (replacement) replaces_id else self.next_id;
        const content: toast.Content = .{ .app_name = app_name, .app_icon = app_icon, .summary = summary, .body = body, .actions = actions };
        try self.reserveHistory(id);
        var record = try self.prepareHistory(id, content, decision.urgency, now, desktop_entry);
        errdefer record.deinit(self.allocator);
        const expire_at_ms = policy.actionExpiry(decision.urgency, timeout_ms, transient, actions, now);
        record.quiet = try history_mod.Quiet.init(self.allocator, actions, resident, expire_at_ms);
        if (!replacement) {
            self.next_id +%= 1;
            if (self.next_id == 0) self.next_id = 1;
        }
        self.commitHistory(record);
        if (decision.show and !self.locked and !self.center_open) {
            self.clearPreview();
            self.preview.show(id, now, 5000, true);
            self.preview_delivery = .{ .id = id, .resident = resident, .transient = transient, .expire_at_ms = expire_at_ms };
            self.preview_image = owned_image;
            owned_image = null;
        } else if (self.preview.id == id) self.clearPreview();
        return id;
    }

    /// Only for a notification that is on screen: not one that rules, do not
    /// disturb, a game or the lock sent straight to the history.
    pub fn sound(self: *Manager, id: u32, notice: Notice) void {
        if (self.preview.id == id) if (self.heard) |callback| callback(self.context, notice);
    }

    fn clearPreview(self: *Manager) void {
        self.preview.clear();
        self.preview_delivery = null;
        if (self.preview_image) |*image| image.deinit(self.allocator);
        self.preview_image = null;
    }

    pub fn closeNotification(self: *Manager, id: u32, reason: u32) void {
        const index = self.historyIndex(id) orelse return;
        const record = &self.history.items[index];
        const live = record.quiet orelse return;
        record.quiet = null;
        live.deinit();
        if (self.preview.id == id) {
            // Expiry closes application actions but still allows the card
            // to fold into the retained deck. Explicit dismissal removes
            // the presentation immediately.
            if (reason == 1 and self.preview.phase == .showing)
                self.preview.retire()
            else if (reason != 1) self.clearPreview();
        }
        self.updateHistoryClosed(id, reason);
        handlers.emitNotificationClosed(self.allocator, self.conn, id, reason);
    }

    pub fn liveActions(self: *Manager, id: u32) []const toast.ActionPair {
        const index = self.historyIndex(id) orelse return &.{};
        const record = &self.history.items[index];
        if (record.action_owner != null) if (self.conn) |conn| if (conn.closed) return &.{};
        const live = record.quiet orelse return &.{};
        if (live.expire_at_ms) |deadline| if (anim.nowMs() >= deadline) return &.{};
        return live.actions;
    }

    pub fn countdown(self: *Manager, id: u32, now_ms: i64) ?@import("countdown.zig").Sample {
        const i = self.historyIndex(id) orelse return null;
        return self.history.items[i].countdown(now_ms);
    }

    pub fn invokeAction(self: *Manager, id: u32, key: []const u8) void {
        self.last_default_activation = null;
        if (self.locked) return;
        const index = self.historyIndex(id) orelse return;
        const live = self.history.items[index].quiet orelse return;
        for (self.liveActions(id)) |action| if (std.mem.eql(u8, action.key, key)) {
            var token_queued = false;
            if (self.history.items[index].activation_owner) |owner| if (self.conn) |conn| {
                if (!conn.closed and conn.unique_name != null) if (self.activation_token) |issue| {
                    if (issue(self.context)) |token| token_queued = handlers.emitActivationToken(self.allocator, conn, id, owner, token);
                };
            };
            const action_queued = handlers.emitActionInvoked(self.allocator, self.conn, id, key);
            if (token_queued and action_queued and std.mem.eql(u8, key, "default")) self.last_default_activation = id;
            if (!live.resident) self.closeNotification(id, 2);
            return;
        };
    }

    pub fn setDnd(self: *Manager, enabled: bool) void {
        if (self.dnd == enabled) return;
        self.dnd = enabled;
        if (enabled) self.retireForQuiet();
        self.historyChanged();
    }

    fn retireForQuiet(self: *Manager) void {
        if (self.preview.id) |id| if (self.historyIndex(id)) |index| {
            if (self.history.items[index].urgency != 2) self.clearPreview();
        };
    }

    pub fn setPresentation(self: *Manager, locked: bool, center_open: bool, game_dnd: bool) void {
        const old = self.preview.id;
        self.locked = locked;
        self.center_open = center_open;
        self.game_dnd = game_dnd;
        if (locked or center_open) self.clearPreview() else if (game_dnd) self.retireForQuiet();
        if (old != self.preview.id) self.historyChanged();
    }

    pub fn clearNotifications(self: *Manager, which: []const u8) void {
        if (std.mem.eql(u8, which, "active") or std.mem.eql(u8, which, "all")) {
            for (self.history.items) |record| self.closeNotification(record.id, 2);
        }
        if (std.mem.eql(u8, which, "history") or std.mem.eql(u8, which, "all")) self.clearHistory();
    }

    pub fn tick(self: *Manager, now: i64, reduced_motion: bool) bool {
        const before = self.history_revision;
        self.expireQuiet(now);
        const transitioned = self.preview.advance(now, reduced_motion);
        if (transitioned and self.preview.phase == .idle) self.clearPreview();
        if (transitioned) self.historyChanged();
        return before != self.history_revision or self.preview.needsAnimation();
    }

    /// Notify the host of a hover edge without changing its painted history
    /// revision or the underlying record's action lifetime.
    pub fn previewHoverChanged(self: *Manager, id: u32, hovered: bool, now: i64) bool {
        if (!self.preview.setHovered(id, hovered, now)) return false;
        if (self.changed) |callback| callback(self.context);
        return true;
    }

    pub fn nextDelay(self: *const Manager, now: i64) ?i64 {
        var delay = self.quietWake(now);
        if (self.preview.nextWake(now)) |wake| delay = @min(delay orelse wake, wake);
        return delay;
    }
};

test "native notification model preserves independent preview and action lifetime" {
    anim.setNowMs(0);
    defer anim.setNowMs(null);
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]toast.ActionPair{.{ .key = "open", .label = "Open" }};
    const id = try m.postAt("Files", 0, "folder", "First", "Body", &actions, 1, false, 20000, "rediwm-files", null, 0);
    try std.testing.expectEqual(id, m.preview.id.?);
    try std.testing.expectEqual(@as(?i64, 5000), m.nextDelay(0));
    try std.testing.expect(m.tick(5000, false));
    try std.testing.expect(m.preview.needsAnimation());
    try std.testing.expect(m.tick(5180, false));
    try std.testing.expect(m.preview.id == null);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(id).len);
    try std.testing.expectEqual(id, try m.postAt("Files", id, "folder", "Replacement", "Body", &actions, 1, false, 20000, "rediwm-files", null, 6000));
    try std.testing.expectEqual(@as(usize, 1), m.history.items.len);
    m.setPresentation(true, false, false);
    try std.testing.expect(m.preview.id == null);
    m.invokeAction(id, "open");
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(id).len);
    m.setPresentation(false, true, false);
    m.invokeAction(id, "invalid");
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(id).len);
    m.invokeAction(id, "open");
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(id).len);
    try std.testing.expectEqual(@as(?u32, 2), m.history.items[0].close_reason);
}

test "native notification model quiet history expires and bounds records" {
    var m: Manager = .{ .allocator = std.testing.allocator, .dnd = true };
    defer m.deinit();
    const actions = [_]toast.ActionPair{.{ .key = "open", .label = "Open" }};
    const id = try m.postAt("Files", 0, "", "Quiet", "", &actions, 1, true, 100, "files", null, 0);
    try std.testing.expect(m.preview.id == null);
    try std.testing.expectEqual(@as(usize, 1), m.unreadCount());
    try std.testing.expect(m.tick(100, false));
    try std.testing.expectEqual(@as(?u32, 1), m.history.items[0].close_reason);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(id).len);
    for (0..model.capacity + 2) |_| _ = try m.postAt("Files", 0, "", "Another", "", &actions, 1, true, 0, "files", null, 200);
    try std.testing.expectEqual(@as(usize, model.capacity), m.history.items.len);
    const projection = m.centerProjection(.by_app);
    try std.testing.expectEqual(@as(usize, 1), projection.len);
    try std.testing.expectEqual(@as(usize, model.capacity), projection.decks[0].len);
    m.markAllHistoryRead();
    try std.testing.expectEqual(@as(usize, 0), m.unreadCount());
    m.clearNotifications("all");
    try std.testing.expectEqual(@as(usize, 0), m.history.items.len);
}

test "native notification model expiry folds a retained card and does not claim an external daemon" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    try m.connect(undefined, .empty, true);
    try std.testing.expect(m.conn == null);
    const id = try m.postAt("Files", 0, "", "Short lived", "", &.{}, 1, false, 100, "files", null, 10);
    try std.testing.expect(m.tick(110, false));
    try std.testing.expect(m.preview.needsAnimation());
    try std.testing.expectEqual(id, m.preview.id.?);
    try std.testing.expectEqual(@as(?u32, 1), m.history.items[0].close_reason);
    try std.testing.expect(m.tick(290, false));
    try std.testing.expect(m.preview.id == null);
    try std.testing.expectEqual(@as(usize, 1), m.history.items.len);
}

test "default actionable notifications fold and remain live only until application close" {
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]toast.ActionPair{.{ .key = "default", .label = "" }};
    const id = try m.postAt("Browser", 0, "", "Message", "", &actions, 1, false, -1, "", null, 0);
    try std.testing.expect(m.tick(5000, false));
    try std.testing.expect(m.tick(5180, false));
    try std.testing.expect(m.preview.id == null);
    try std.testing.expectEqual(@as(?i64, null), m.nextDelay(5180));
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(id).len);
    try std.testing.expect(!m.history.items[0].closed);
    m.history.items[0].action_owner = try m.allocator.dupe(u8, ":1.5");
    try std.testing.expect(!m.actionOwnerAllows(id, ":1.6"));
    m.retireActionOwner(":1.6");
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(id).len);
    m.retireActionOwner(":1.5");
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(id).len);
    try std.testing.expectEqual(@as(?u32, 4), m.history.items[0].close_reason);
    const new_id = try m.postAt("Browser", id, "", "New", "", &actions, 1, false, -1, "", null, 6000);
    try std.testing.expect(new_id != id);
    m.closeNotification(new_id, 3);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(new_id).len);
    const transient_id = try m.postAtTransient("Browser", 0, "", "Transient", "", &actions, 1, false, true, -1, "", null, 6000);
    _ = m.tick(11000, true);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(transient_id).len);
}

test "native action expiry is checked before a pending timer tick" {
    anim.setNowMs(1000);
    defer anim.setNowMs(null);
    var m: Manager = .{ .allocator = std.testing.allocator };
    defer m.deinit();
    const actions = [_]toast.ActionPair{.{ .key = "default", .label = "" }};
    const timed = try m.postNotification("Browser", 0, "", "Timed", "", &actions, 1, false, false, 100, "", null);
    const retained = try m.postNotification("Browser", 0, "", "Default", "", &actions, 1, false, false, -1, "", null);
    const critical = try m.postNotification("Browser", 0, "", "Critical", "", &actions, 2, false, false, 100, "", null);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(timed).len);
    anim.setNowMs(1100);
    // Do not call tick: the input can arrive before the timer callback.
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(timed).len);
    m.invokeAction(timed, "default");
    try std.testing.expect(!m.history.items[m.historyIndex(timed).?].closed);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(critical).len);
    try std.testing.expectEqual(@as(usize, 1), m.liveActions(retained).len);
    _ = m.tick(1100, true);
    try std.testing.expectEqual(@as(?u32, 1), m.history.items[m.historyIndex(timed).?].close_reason);
    m.invokeAction(retained, "default");
    try std.testing.expectEqual(@as(?u32, 2), m.history.items[m.historyIndex(retained).?].close_reason);
}

test "native bus disconnect immediately retires tracked quiet actions without tick" {
    var m: Manager = .{ .allocator = std.testing.allocator, .action_owner_watch_ready = true };
    defer m.deinit();
    const actions = [_]toast.ActionPair{.{ .key = "default", .label = "" }};
    const id = try m.postAt("Browser", 0, "", "Quiet", "", &actions, 1, false, -1, "", null, 0);
    m.history.items[0].action_owner = try m.allocator.dupe(u8, ":1.5");
    _ = m.tick(5000, true);
    try std.testing.expectEqual(@as(?i64, null), m.nextDelay(5000));
    const revision = m.history_revision;
    Manager.onDisconnect(&m);
    try std.testing.expect(!m.action_owner_watch_ready);
    try std.testing.expectEqual(revision + 1, m.history_revision);
    try std.testing.expectEqual(@as(?u32, 4), m.history.items[0].close_reason);
    try std.testing.expectEqual(@as(usize, 0), m.liveActions(id).len);
    Manager.onDisconnect(&m);
    try std.testing.expectEqual(revision + 1, m.history_revision);
}

test "native notification model sends a private token before the exact ordinary action" {
    const t = std.testing;
    const Fixture = struct {
        var granted = false;
        var calls: usize = 0;
        fn issue(_: ?*anyopaque) ?[]const u8 {
            if (!granted) return null;
            granted = false;
            calls += 1;
            return "inert-test-token";
        }
        fn next(conn: *dbus.Connection, offset: *usize) !wire.Message {
            const rest = conn.write_buf.items[offset.*..];
            const len = (try wire.frameLength(rest)) orelse return error.IncompleteFrame;
            offset.* += len;
            return wire.decode(rest[0..len]);
        }
    };
    anim.setNowMs(100);
    defer anim.setNowMs(null);
    var conn: dbus.Connection = .{ .allocator = t.allocator, .fd = -1, .unique_name = ":1.7" };
    defer conn.write_buf.deinit(t.allocator);
    var m: Manager = .{ .allocator = t.allocator, .conn = &conn, .action_owner_watch_ready = true, .activation_token = Fixture.issue };
    defer {
        m.conn = null;
        m.deinit();
    }
    var body: wire.Writer = .{ .allocator = t.allocator };
    defer body.deinit();
    try body.string("Fixture");
    try body.uint32(0);
    for ([_][]const u8{ "", "Inert", "" }) |value| try body.string(value);
    const actions = try body.beginArray(4);
    try body.string("default");
    try body.string("Activate");
    try body.endArray(actions);
    const hints = try body.beginArray(8);
    // Explicit transient delivery remains finite even with a default action.
    try body.string("transient");
    try body.variant("b");
    try body.boolean(true);
    try body.endArray(hints);
    try body.int(i32, 20000);
    var req = try wire.encode(t.allocator, .method_call, 0, 77, .{ .sender = ":1.18", .path = "/org/freedesktop/Notifications", .interface = "org.freedesktop.Notifications", .member = "Notify", .signature = "susssasa{sv}i" }, &body);
    defer req.deinit();
    try handlers.For(Manager).handleNotify(&m, &conn, try wire.decode(req.bytes.items));
    const id = m.history.items[0].id;
    try t.expectEqualStrings(":1.18", m.history.items[0].activation_owner.?);
    try t.expect(m.history.items[0].action_owner == null);
    m.history.items[0].quiet.?.resident = true;
    var offset: usize = 0;
    _ = try Fixture.next(&conn, &offset); // Notify reply.
    Fixture.calls = 0;
    Fixture.granted = false;
    m.invokeAction(id, "default"); // Existing IPC/untrusted path, no grant.
    var event = try Fixture.next(&conn, &offset);
    try t.expectEqualStrings("ActionInvoked", event.headers.member.?);
    try t.expect(event.headers.destination == null);
    Fixture.granted = true;
    m.invokeAction(id, "unknown"); // Invalid hit cannot consume the grant.
    try t.expect(Fixture.granted and offset == conn.write_buf.items.len);
    m.invokeAction(id, "default");
    event = try Fixture.next(&conn, &offset);
    try t.expectEqualStrings("ActivationToken", event.headers.member.?);
    try t.expectEqualStrings(":1.18", event.headers.destination.?);
    try t.expectEqualStrings("us", event.headers.signature);
    try t.expectEqual(id, try event.body.uint32());
    try t.expectEqualStrings("inert-test-token", try event.body.string());
    try event.body.done();
    event = try Fixture.next(&conn, &offset);
    try t.expectEqualStrings("ActionInvoked", event.headers.member.?);
    try t.expectEqual(id, try event.body.uint32());
    try t.expectEqualStrings("default", try event.body.string());
    try t.expectEqual(@as(usize, 1), Fixture.calls);
    try t.expectEqual(offset, conn.write_buf.items.len);
    m.retireActionOwner(":1.18");
    Fixture.granted = true;
    m.invokeAction(id, "default");
    event = try Fixture.next(&conn, &offset);
    try t.expectEqualStrings("ActionInvoked", event.headers.member.?);
    try t.expect(Fixture.granted and offset == conn.write_buf.items.len);
    Fixture.granted = false;
}

test "private IPC projection reports only the witnessed preview, real lifetime and bounded history" {
    const t = std.testing;
    var manager: Manager = .{ .allocator = t.allocator };
    defer manager.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const read = @import("private_inspection.zig").snapshot;
    const actions = [_]toast.ActionPair{.{ .key = "default", .label = "" }};
    const id = try manager.postAtTransient("fixture", 0, "", "first", "body", &actions, 1, true, true, 20000, "", null, 100);
    const hidden = try read(&manager, a, null);
    try t.expectEqual(@as(usize, 0), hidden.toasts.len);
    try t.expectEqual(@as(usize, 1), hidden.history.len);
    const shown = try read(&manager, a, id);
    try t.expectEqual(@as(usize, 1), shown.toasts.len);
    try t.expect(shown.toasts[0].transient and shown.toasts[0].resident and !shown.toasts[0].closing);
    try t.expectEqual(@as(?i64, 20100), shown.toasts[0].expire_at_ms);
    try t.expectError(error.Busy, read(&manager, a, id + 1));
    try t.expectEqual(id, try manager.postAt("fixture", id, "", "replacement", "", &actions, 1, false, 20000, "", null, 110));
    const replaced = try read(&manager, a, id);
    try t.expectEqualStrings("replacement", replaced.toasts[0].summary);
    try t.expect(!replaced.toasts[0].transient and !replaced.toasts[0].resident);
    try t.expectEqual(@as(usize, 1), replaced.history.len);
    try t.expect(manager.tick(5110, false));
    try t.expect((try read(&manager, a, id)).toasts[0].closing);
    try t.expect(manager.tick(5290, false));
    const folded = try read(&manager, a, null);
    try t.expectEqual(@as(usize, 0), folded.toasts.len);
    try t.expect(!folded.history[0].closed and manager.preview_delivery == null);
    manager.closeNotification(id, 3);
    const closed = try read(&manager, a, null);
    try t.expectEqual(@as(?u32, 3), closed.history[0].close_reason);
    manager.setDnd(true);
    _ = try manager.postAt("fixture", 0, "", "quiet", "", &.{}, 1, false, 0, "", null, 5300);
    const quiet = try read(&manager, a, null);
    try t.expect(quiet.dnd and quiet.toasts.len == 0 and quiet.history.len == 2);
    const large = try a.alloc(u8, 49 * 1024);
    @memset(large, 'x');
    _ = try manager.postAt("fixture", 0, "", "oversized", large, &.{}, 1, false, 0, "", null, 5301);
    try t.expectError(error.ResponseTooLarge, read(&manager, a, null));
}
