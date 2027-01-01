//! A toast is an optional remote control for an alert kept in local state.
//! Notification ids are valid only for the unique sender that issued them.
const std = @import("std");
const dbus = @import("dbus");
const wl = @import("wayland").server.wl;
const tr = @import("i18n").tr;
const model = @import("alert_model.zig");
const wire = dbus.wire;
const Connection = dbus.Connection;
const a = std.heap.c_allocator;
const bus_name = "org.freedesktop.Notifications";
const bus_path = "/org/freedesktop/Notifications";
const timeout_ms = 3000;

const Entry = struct {
    status: enum { free, queued, pending, active, canceled } = .free,
    id: u32 = 0, // A Clock alarm id, or 0 for the countdown.
    toast: u32 = 0,
    sender: [256]u8 = @splat(0),
    action: ?model.Command = null,

    fn wanted(self: *const Entry, state: *const model.State) bool {
        if (self.id == 0) return state.timer.mode == .done;
        return state.alarms[state.index(self.id) orelse return false].ringing;
    }

    fn post(self: *Entry, conn: *Connection, state: *const model.State) !void {
        const timer = self.id == 0;
        const label = if (timer) "" else state.alarms[state.index(self.id).?].label();
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        try body.string(tr("Clock"));
        try body.uint32(0);
        try body.string("rediwm-clock");
        try body.string(if (timer) tr("Timer finished") else tr("Alarm"));
        try body.string(label);
        const actions = try body.beginArray(4);
        try body.string(if (timer) "restart" else "snooze");
        try body.string(if (timer) tr("Restart") else tr("Snooze"));
        try body.string("dismiss");
        try body.string(tr("Dismiss"));
        try body.endArray(actions);
        const hints = try body.beginArray(8);
        try body.alignTo(8);
        try body.string("desktop-entry");
        try body.variant("s");
        try body.string("rediwm-clock");
        // The clock rings its own chime (`alert_service.zig`).
        try body.alignTo(8);
        try body.string("suppress-sound");
        try body.variant("b");
        try body.boolean(true);
        try body.endArray(hints);
        try body.int(i32, 0);
        _ = try conn.call(bus_name, bus_path, bus_name, "Notify", "susssasa{sv}i", &body, self, posted, timeout_ms);
        self.status = .pending;
    }

    fn posted(owner: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        const entry: *Entry = @ptrCast(@alignCast(owner.?));
        const canceled = entry.status == .canceled;
        entry.status = .free;
        var message = result catch return;
        if (message.kind != .method_return) return;
        const sender = message.headers.sender orelse return;
        if (sender.len == 0 or sender.len >= entry.sender.len) return;
        entry.toast = message.body.uint32() catch return;
        @memcpy(entry.sender[0..sender.len], sender);
        entry.sender[sender.len] = 0;
        entry.status = .active;
        if (canceled) entry.close(conn);
    }

    fn close(self: *Entry, conn: *Connection) void {
        if (self.status == .pending or self.status == .canceled) {
            self.status = .canceled;
            return;
        }
        defer self.* = .{};
        if (self.status != .active) return;
        var body: wire.Writer = .{ .allocator = a };
        defer body.deinit();
        body.uint32(self.toast) catch return;
        _ = conn.call(std.mem.sliceTo(&self.sender, 0), bus_path, bus_name, "CloseNotification", "u", &body, null, null, timeout_ms) catch {};
    }
};

pub const Notices = struct {
    conn: ?*Connection = null,
    entries: [model.max_alarms + 1]Entry = @splat(.{}),

    pub fn open(self: *Notices, loop: *wl.EventLoop, env: std.process.Environ) void {
        const conn = Connection.openSession(a, loop, env) catch return;
        self.conn = conn;
        _ = conn.hello(self, onHello) catch conn.close();
    }

    pub fn deinit(self: *Notices) void {
        if (self.conn) |conn| conn.destroy();
    }

    fn onHello(owner: ?*anyopaque, conn: *Connection, result: Connection.Failure!wire.Message) void {
        _ = result catch return;
        for ([_][]const u8{ "ActionInvoked", "NotificationClosed" }) |member| {
            _ = conn.subscribe(.{ .path = bus_path, .interface = bus_name, .member = member, .owner = owner, .callback = onSignal }, null, null) catch return;
        }
    }

    fn onSignal(owner: ?*anyopaque, _: *Connection, message: wire.Message) !void {
        const self: *Notices = @ptrCast(@alignCast(owner.?));
        const sender = message.headers.sender orelse return;
        const member = message.headers.member orelse return;
        var reader = message.body;
        const toast = try reader.uint32();
        for (&self.entries) |*entry| {
            if (entry.status != .active or entry.toast != toast or
                !std.mem.eql(u8, sender, std.mem.sliceTo(&entry.sender, 0))) continue;
            if (std.mem.eql(u8, member, "NotificationClosed")) {
                // The server can emit both signals in the same dispatch.
                if (entry.action == null) entry.* = .{};
                return;
            }
            const action = try reader.string();
            if (std.mem.eql(u8, action, "dismiss")) {
                entry.action = if (entry.id == 0) .dismiss_timer else .{ .dismiss = entry.id };
            } else if (entry.id == 0 and std.mem.eql(u8, action, "restart")) {
                entry.action = .restart;
            } else if (entry.id != 0 and std.mem.eql(u8, action, "snooze")) {
                entry.action = .{ .snooze = entry.id };
            }
            return;
        }
    }

    pub fn takeAction(self: *Notices) ?model.Command {
        for (&self.entries) |*entry| {
            const command = entry.action orelse continue;
            entry.action = null;
            return command;
        }
        return null;
    }

    fn enqueue(self: *Notices, id: u32) void {
        const conn = self.conn orelse return;
        for (&self.entries) |*entry| {
            if (entry.id == id and entry.status != .free) entry.close(conn);
        }
        for (&self.entries) |*entry| {
            if (entry.status == .free) {
                entry.* = .{ .status = .queued, .id = id };
                return;
            }
        }
    }

    pub fn queue(self: *Notices, state: *const model.State, due: model.State.Due) void {
        if (due.timer) self.enqueue(0);
        for (state.alarms[0..state.count], 0..) |alarm, i| {
            if (due.alarms.isSet(i)) self.enqueue(alarm.id);
        }
    }

    pub fn sync(self: *Notices, state: *const model.State) void {
        const conn = self.conn orelse return;
        if (conn.closed or conn.unique_name == null) return;
        for (&self.entries) |*entry| {
            if (entry.status == .free) continue;
            if (!entry.wanted(state)) {
                entry.close(conn);
            } else if (entry.status == .queued) {
                entry.post(conn, state) catch {
                    entry.* = .{};
                };
            }
        }
    }
};
