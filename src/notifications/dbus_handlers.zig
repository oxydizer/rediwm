//! D-Bus methods exported by the notification manager.
const std = @import("std");
const dbus = @import("dbus");
const wire = dbus.wire;
const Manager = @import("manager.zig").Manager;
const ActionPair = @import("toast.zig").ActionPair;
const image_mod = @import("image.zig");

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

/// Map only known hints to local cues. Never play a sender-supplied path.
fn playAlert(mgr: *Manager, urgency: u8, name: []const u8, category: []const u8, icon: []const u8) void {
    const sounds = @import("../audio/sounds.zig");
    const hint = if (name.len == 0) icon else name;
    if (urgency == 2 or std.mem.eql(u8, hint, "dialog-error")) return sounds.emit(mgr.server, "dialog-error");
    if (std.mem.eql(u8, hint, "dialog-warning")) return sounds.emit(mgr.server, "dialog-warning");
    if (std.mem.eql(u8, hint, "complete") or std.mem.eql(u8, category, "transfer.complete")) return sounds.emit(mgr.server, "complete");
    if (std.mem.eql(u8, hint, "message-new-instant") or std.mem.eql(u8, category, "im") or
        std.mem.startsWith(u8, category, "im.") or std.mem.eql(u8, category, "email.arrived"))
        return sounds.emit(mgr.server, "message-new-instant");
    return sounds.emit(mgr.server, "dialog-information");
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
    var suppress_sound = false;
    var transfer_complete = false;
    var sound_name: []const u8 = "";
    var category: []const u8 = "";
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
        } else if (std.mem.eql(u8, key, "suppress-sound") and std.mem.eql(u8, val_sig, "b")) {
            suppress_sound = try hints_reader.boolean();
        } else if (std.mem.eql(u8, key, "x-rediwm-transfer-complete") and std.mem.eql(u8, val_sig, "b")) {
            transfer_complete = try hints_reader.boolean();
        } else if (std.mem.eql(u8, key, "category") and std.mem.eql(u8, val_sig, "s")) {
            category = try hints_reader.string();
        } else if (std.mem.eql(u8, key, "sound-name") and std.mem.eql(u8, val_sig, "s")) {
            sound_name = try hints_reader.string();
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

    // Only new toasts that survived DND, game mode and per-app rules.
    // Use the final urgency, which a rule can override.
    if (replaces_id == 0 and !suppress_sound and !transfer_complete) {
        if (mgr.findToast(id)) |toast| {
            const download = std.mem.eql(u8, app_name, "Files") and std.mem.eql(u8, app_icon, "folder-download");
            playAlert(mgr, toast.urgency, if (download) "complete" else sound_name, category, app_icon);
        }
    }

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
