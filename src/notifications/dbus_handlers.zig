//! D-Bus methods exported by the notification manager.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const ActionPair = @import("toast.zig").ActionPair;
const image_mod = @import("image.zig");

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

            const owned_image = image_data;
            image_data = null;
            const id = try mgr.postNotification(
                app_name,
                replaces_id,
                app_icon,
                summary,
                body_text,
                actions_list.items,
                urgency,
                resident,
                transient,
                expire_timeout,
                desktop_entry,
                owned_image,
            );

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

            mgr.closeNotification(id, 3); // 3 = closed by call to CloseNotification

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

pub fn emitActionInvoked(allocator: std.mem.Allocator, connection: ?*dbus.Connection, id: u32, action_key: []const u8) void {
    const conn = connection orelse return;
    var body: wire.Writer = .{ .allocator = allocator };
    defer body.deinit();
    body.uint32(id) catch return;
    body.string(action_key) catch return;
    conn.signal("/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked", "us", &body) catch {};
}
