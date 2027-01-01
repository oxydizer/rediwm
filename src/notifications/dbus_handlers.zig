//! D-Bus methods exported by the notification manager.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const ActionPair = @import("content.zig").ActionPair;
const image_mod = @import("image.zig");
const Notice = @import("../audio/sound_policy.zig").Notice;

/// Both hosts check for an existing service before starting a configured daemon.
pub fn queryOwner(allocator: std.mem.Allocator, conn: *dbus.Connection, owner: *anyopaque, callback: dbus.Connection.Callback) !void {
    var body = wire.Writer{ .allocator = allocator };
    defer body.deinit();
    try body.string("org.freedesktop.Notifications");
    _ = try conn.call("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", "s", &body, owner, callback, 5000);
}

pub fn unowned(result: dbus.Connection.Failure!wire.Message) bool {
    const message = result catch return false;
    if (message.kind != .method_return) return false;
    var body = message.body;
    return !(body.boolean() catch true);
}

pub fn For(comptime Manager: type) type {
    return struct {
        pub fn watchActionOwners(mgr: *Manager, conn: *dbus.Connection) !void {
            _ = try conn.subscribe(.{ .sender = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "NameOwnerChanged", .owner = mgr, .callback = ownerChanged }, mgr, ownerWatchReady);
        }

        fn ownerWatchReady(owner: ?*anyopaque, _: *dbus.Connection, result: dbus.Connection.Failure!wire.Message) void {
            const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
            const message = result catch return;
            mgr.action_owner_watch_ready = message.kind == .method_return;
        }

        fn ownerChanged(owner: ?*anyopaque, _: *dbus.Connection, message: wire.Message) anyerror!void {
            const mgr: *Manager = @ptrCast(@alignCast(owner orelse return));
            if (!std.mem.eql(u8, message.headers.sender orelse "", "org.freedesktop.DBus")) return;
            var body = message.body;
            const name = try body.string();
            const old = try body.string();
            const new = try body.string();
            try body.done();
            if (name.len != 0 and name[0] == ':' and std.mem.eql(u8, name, old) and new.len == 0)
                mgr.retireActionOwner(name);
        }

        pub fn handleGetCapabilities(owner: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) anyerror!void {
            const mgr: *Manager = @ptrCast(@alignCast(owner orelse return error.NoOwner));
            var body: wire.Writer = .{ .allocator = mgr.allocator };
            defer body.deinit();

            const arr = try body.beginArray(4);
            try body.string("body");
            try body.string("actions");
            try body.string("icon-static");
            try body.string("persistence");
            try body.endArray(arr);

            try conn.reply(request, "as", &body);
        }

        pub fn handleGetServerInformation(owner: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) anyerror!void {
            const mgr: *Manager = @ptrCast(@alignCast(owner orelse return error.NoOwner));
            var body: wire.Writer = .{ .allocator = mgr.allocator };
            defer body.deinit();

            try body.string("rediwm");
            try body.string("rediwm");
            try body.string("0.1.0");
            try body.string("1.2");

            try conn.reply(request, "ssss", &body);
        }

        pub fn handleNotify(owner: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) anyerror!void {
            const mgr: *Manager = @ptrCast(@alignCast(owner orelse return error.NoOwner));
            var body = request.body;

            const app_name = try body.string();
            const replaces_id = try body.uint32();
            const app_icon = try body.string();
            const summary = try body.string();
            const body_text = try body.string();

            // actions: as
            var actions_reader = try body.array(4);
            var actions_list: std.ArrayList(ActionPair) = .empty;
            defer actions_list.deinit(mgr.allocator);

            while (actions_reader.offset < actions_reader.bytes.len) {
                const key = try actions_reader.string();
                const label = if (actions_reader.offset < actions_reader.bytes.len)
                    try actions_reader.string()
                else
                    "";
                try actions_list.append(mgr.allocator, .{ .key = key, .label = label });
            }

            // hints: a{sv}
            var hints_reader = try body.array(8);
            var urgency: u8 = 1;
            var resident: bool = false;
            var transient: bool = false;
            var desktop_entry: []const u8 = "";
            // Never `sound-file`, and so no "sound" among the capabilities.
            var notice: Notice = .{};
            var image_data: ?image_mod.DecodedImage = null;
            defer if (image_data) |*decoded| decoded.deinit(mgr.allocator);

            while (hints_reader.offset < hints_reader.bytes.len) {
                try hints_reader.alignTo(8);
                const key = try hints_reader.string();
                const val_sig = try hints_reader.variant();

                if (std.mem.eql(u8, key, "urgency")) {
                    if (std.mem.eql(u8, val_sig, "y")) {
                        urgency = try hints_reader.byte();
                    } else if (std.mem.eql(u8, val_sig, "u") or std.mem.eql(u8, val_sig, "i")) {
                        const level = try hints_reader.uint32();
                        urgency = @intCast(@min(level, 2));
                    } else {
                        try hints_reader.skip(val_sig);
                    }
                } else if (std.mem.eql(u8, key, "sound-name") and std.mem.eql(u8, val_sig, "s")) {
                    notice.sound_name = try hints_reader.string();
                } else if (std.mem.eql(u8, key, "suppress-sound") and std.mem.eql(u8, val_sig, "b")) {
                    notice.suppress = try hints_reader.boolean();
                } else if (std.mem.eql(u8, key, "category") and std.mem.eql(u8, val_sig, "s")) {
                    notice.category = try hints_reader.string();
                } else if (std.mem.eql(u8, key, "resident")) {
                    if (std.mem.eql(u8, val_sig, "b")) {
                        resident = try hints_reader.boolean();
                    } else {
                        try hints_reader.skip(val_sig);
                    }
                } else if (std.mem.eql(u8, key, "transient")) {
                    if (std.mem.eql(u8, val_sig, "b")) {
                        transient = try hints_reader.boolean();
                    } else {
                        try hints_reader.skip(val_sig);
                    }
                } else if (std.mem.eql(u8, key, "desktop-entry")) {
                    if (std.mem.eql(u8, val_sig, "s")) {
                        desktop_entry = try hints_reader.string();
                    } else {
                        try hints_reader.skip(val_sig);
                    }
                } else if (std.mem.eql(u8, key, "image-data") or std.mem.eql(u8, key, "image_data")) {
                    if (std.mem.eql(u8, val_sig, "(iiibiiay)")) {
                        if (image_data) |*previous| previous.deinit(mgr.allocator);
                        image_data = image_mod.decodeImageData(&hints_reader, mgr.allocator) catch null;
                    } else {
                        try hints_reader.skip(val_sig);
                    }
                } else {
                    try hints_reader.skip(val_sig);
                }
            }

            const expire_timeout = try body.int(i32);
            try body.done();

            const sender = request.headers.sender orelse "";
            const retained = @import("policy.zig").retainActions(expire_timeout, transient, actions_list.items);
            const tracked = retained and mgr.action_owner_watch_ready and sender.len != 0;
            // If the bus refused the owner subscription, use its previous
            // default timeout policy instead of newly extending retention.
            // Critical urgency still bypasses expiry, as before.
            const effective_timeout = if (retained and !tracked) 5000 else expire_timeout;
            var activation_owner: ?[]const u8 = if (mgr.action_owner_watch_ready and actions_list.items.len != 0 and wire.validUniqueName(sender)) try mgr.allocator.dupe(u8, sender) else null;
            defer if (activation_owner) |value| mgr.allocator.free(value);
            var action_owner: ?[]const u8 = if (tracked) try mgr.allocator.dupe(u8, sender) else null;
            defer if (action_owner) |value| mgr.allocator.free(value);
            const owned_image = image_data;
            image_data = null;
            const id = try mgr.postNotification(
                app_name,
                if (mgr.actionOwnerAllows(replaces_id, sender)) replaces_id else 0,
                app_icon,
                summary,
                body_text,
                actions_list.items,
                urgency,
                resident,
                transient,
                effective_timeout,
                desktop_entry,
                owned_image,
            );

            if (activation_owner) |value| if (mgr.historyIndex(id)) |i| {
                mgr.history.items[i].activation_owner = value;
                activation_owner = null;
            };
            if (action_owner) |value| if (mgr.historyIndex(id)) |i| {
                mgr.history.items[i].action_owner = value;
                action_owner = null;
            };

            // An update in place was heard when it was new.
            if (id != replaces_id) if (mgr.historyIndex(id)) |i| {
                notice.urgency = mgr.history.items[i].urgency;
                mgr.sound(id, notice);
            };

            var reply_body: wire.Writer = .{ .allocator = mgr.allocator };
            defer reply_body.deinit();
            try reply_body.uint32(id);
            try conn.reply(request, "u", &reply_body);
        }

        pub fn handleCloseNotification(owner: ?*anyopaque, conn: *dbus.Connection, request: wire.Message) anyerror!void {
            const mgr: *Manager = @ptrCast(@alignCast(owner orelse return error.NoOwner));
            var body = request.body;
            const id = try body.uint32();
            try body.done();

            if (mgr.actionOwnerAllows(id, request.headers.sender orelse "")) mgr.closeNotification(id, 3); // 3 = closed by call to CloseNotification

            var reply_body: wire.Writer = .{ .allocator = mgr.allocator };
            defer reply_body.deinit();
            try conn.reply(request, "", &reply_body);
        }
    };
}

const Default = For(@import("manager.zig").Manager);
pub const handleGetCapabilities = Default.handleGetCapabilities;
pub const handleGetServerInformation = Default.handleGetServerInformation;
pub const handleNotify = Default.handleNotify;
pub const handleCloseNotification = Default.handleCloseNotification;

pub fn emitNotificationClosed(allocator: std.mem.Allocator, connection: ?*dbus.Connection, id: u32, reason: u32) void {
    const conn = connection orelse return;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    body.uint32(id) catch return;
    body.uint32(reason) catch return;
    conn.signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "NotificationClosed", "uu", &body) catch {};
}

pub fn emitActionInvoked(allocator: std.mem.Allocator, connection: ?*dbus.Connection, id: u32, action_key: []const u8) bool {
    const conn = connection orelse return false;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    body.uint32(id) catch return false;
    body.string(action_key) catch return false;
    conn.signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked", "us", &body) catch return false;
    return true;
}

/// The short-lived bearer token is delivered only to the unique sender of
/// this exact live notification, never to unrelated bus subscribers.
pub fn emitActivationToken(allocator: std.mem.Allocator, conn: *dbus.Connection, id: u32, owner: []const u8, token: []const u8) bool {
    if (conn.closed or conn.unique_name == null or !wire.validUniqueName(owner) or token.len == 0) return false;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    body.uint32(id) catch return false;
    body.string(token) catch return false;
    conn.send(.signal, 0, conn.allocateSerial(), .{ .destination = owner, .path = "/org/freedesktop/Notifications", .interface = "org.freedesktop.Notifications", .member = "ActivationToken", .signature = "us" }, &body) catch return false;
    return true;
}
