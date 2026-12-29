//! Who asked over D-Bus to keep the session awake (`screensaver_service.zig`).
//! Such a call has no surface, so it counts regardless of visibility, as on
//! GNOME and KDE, until its sender calls UnInhibit or leaves the bus.
const std = @import("std");
const Self = @This();
const log = std.log.scoped(.idle);

pub const Inhibitor = struct {
    cookie: u32,
    /// The caller's unique bus name.
    owner: []u8,
    app: []u8,
    reason: []u8,

    fn free(self: Inhibitor, allocator: std.mem.Allocator) void {
        allocator.free(self.owner);
        allocator.free(self.app);
        allocator.free(self.reason);
    }
};

/// Bounds memory a misbehaving session client can pin.
pub const max = 256;
const max_text = 256;

items: std.ArrayList(Inhibitor) = .empty,
last_cookie: u32 = 0,

pub fn count(self: *const Self) usize {
    return self.items.items.len;
}

/// Returns a nonzero cookie.
pub fn add(self: *Self, allocator: std.mem.Allocator, owner: []const u8, app: []const u8, reason: []const u8) !u32 {
    if (self.count() >= max) return error.TooManyInhibitors;
    var cookie = self.last_cookie;
    while (true) {
        cookie +%= 1;
        if (cookie != 0 and self.find(cookie) == null) break;
    }
    const owned_owner = try allocator.dupe(u8, owner);
    errdefer allocator.free(owned_owner);
    const owned_app = try allocator.dupe(u8, clip(app));
    errdefer allocator.free(owned_app);
    const owned_reason = try allocator.dupe(u8, clip(reason));
    errdefer allocator.free(owned_reason);
    try self.items.append(allocator, .{ .cookie = cookie, .owner = owned_owner, .app = owned_app, .reason = owned_reason });
    self.last_cookie = cookie;
    log.info("idle inhibited over D-Bus by {s} ({s}): {s}", .{ owned_app, owned_owner, owned_reason });
    return cookie;
}

/// Removes `cookie` if `owner` holds it; another client's cookie is left alone.
pub fn remove(self: *Self, allocator: std.mem.Allocator, owner: []const u8, cookie: u32) bool {
    const index = self.find(cookie) orelse return false;
    if (!std.mem.eql(u8, self.items.items[index].owner, owner)) return false;
    self.items.orderedRemove(index).free(allocator);
    return true;
}

/// Drops every inhibitor of a client that left the bus. True if it had any.
pub fn drop(self: *Self, allocator: std.mem.Allocator, owner: []const u8) bool {
    var removed = false;
    var i: usize = 0;
    while (i < self.count()) {
        if (std.mem.eql(u8, self.items.items[i].owner, owner)) {
            self.items.orderedRemove(i).free(allocator);
            removed = true;
        } else i += 1;
    }
    return removed;
}

pub fn clear(self: *Self, allocator: std.mem.Allocator) void {
    for (self.items.items) |inhibitor| inhibitor.free(allocator);
    self.items.deinit(allocator);
    self.items = .empty;
}

fn find(self: *const Self, cookie: u32) ?usize {
    for (self.items.items, 0..) |inhibitor, i| {
        if (inhibitor.cookie == cookie) return i;
    }
    return null;
}

/// Bus strings are valid UTF-8; cut on a character boundary.
fn clip(text: []const u8) []const u8 {
    if (text.len <= max_text) return text;
    var end: usize = max_text;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}
