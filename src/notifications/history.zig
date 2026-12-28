//! Shared bounded notification history and application-owned quiet lifetimes.
//! Scene presentation and change/close signals belong to the host.
const std = @import("std");
const content_mod = @import("content.zig");
const ActionPair = content_mod.ActionPair;
const countdown_mod = @import("countdown.zig");

/// Quiet notifications have no scene node. Their application-owned lifetime
/// still exists just like a presented notification, until close or expiry.
pub const Quiet = struct {
    arena: std.heap.ArenaAllocator,
    actions: []const ActionPair,
    resident: bool,
    expire_at_ms: ?i64,

    pub fn init(allocator: std.mem.Allocator, actions: []const ActionPair, resident: bool, expire_at_ms: ?i64) !Quiet {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned = try a.alloc(ActionPair, actions.len);
        for (actions, 0..) |action, i| owned[i] = .{
            .key = try a.dupe(u8, action.key),
            .label = try a.dupe(u8, action.label),
        };
        return .{ .arena = arena, .actions = owned, .resident = resident, .expire_at_ms = expire_at_ms };
    }

    pub fn deinit(self: Quiet) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const NotificationRecord = struct {
    id: u32,
    app_name: []const u8,
    summary: []const u8,
    body: []const u8,
    app_icon: []const u8,
    urgency: u8,
    time_ms: i64,
    closed: bool = false,
    close_reason: ?u32 = null,
    app_key: []const u8 = "",
    unread: bool = true,
    quiet: ?Quiet = null,
    // Only newly retained default-timeout D-Bus actions are sender-bound.
    action_owner: ?[]const u8 = null,
    // Exact bus sender for a private activation token, independent of retention.
    activation_owner: ?[]const u8 = null,

    pub fn countdown(self: *const NotificationRecord, now_ms: i64) ?countdown_mod.Sample {
        if (self.closed) return null;
        const quiet = self.quiet orelse return null;
        const deadline = quiet.expire_at_ms orelse return null;
        return countdown_mod.sample(deadline, deadline -| self.time_ms, now_ms, null);
    }

    pub fn deinit(self: NotificationRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.app_name);
        allocator.free(self.summary);
        allocator.free(self.body);
        allocator.free(self.app_icon);
        allocator.free(self.app_key);
        if (self.quiet) |quiet| quiet.deinit();
        if (self.action_owner) |owner| allocator.free(owner);
        if (self.activation_owner) |owner| allocator.free(owner);
    }
};

pub fn Operations(comptime Manager: type) type {
    return struct {
        pub fn expireQuiet(self: *Manager, now_ms: i64) void {
            for (self.history.items) |record| {
                if (record.quiet) |quiet| {
                    if (quiet.expire_at_ms) |at| {
                        if (now_ms >= at) self.closeNotification(record.id, 1);
                    }
                }
            }
        }

        pub fn quietWake(self: *const Manager, now_ms: i64) ?i64 {
            var delay: ?i64 = null;
            for (self.history.items) |record| {
                if (record.quiet) |quiet| {
                    if (quiet.expire_at_ms) |at| delay = @min(delay orelse 60000, @max(1, at - now_ms));
                }
            }
            return delay;
        }

        pub fn historyIndex(self: *const Manager, id: u32) ?usize {
            for (self.history.items, 0..) |record, i| {
                if (record.id == id) return i;
            }
            return null;
        }

        pub fn actionOwnerAllows(self: *const Manager, id: u32, sender: []const u8) bool {
            const i = self.historyIndex(id) orelse return true;
            const owner = self.history.items[i].action_owner orelse return true;
            return std.mem.eql(u8, owner, sender);
        }

        pub fn retireActionOwner(self: *Manager, sender: ?[]const u8) void {
            for (self.history.items) |*record| {
                if (record.activation_owner) |owner| if (sender == null or std.mem.eql(u8, owner, sender.?)) {
                    self.allocator.free(owner);
                    record.activation_owner = null;
                };
                if (record.closed) continue;
                const owner = record.action_owner orelse continue;
                if (sender == null or std.mem.eql(u8, owner, sender.?)) self.closeNotification(record.id, 4);
            }
        }

        pub fn reserveHistory(self: *Manager, id: u32) !void {
            if (self.historyIndex(id) == null and self.history.items.len < @import("center_model.zig").capacity)
                try self.history.ensureUnusedCapacity(self.allocator, 1);
        }

        pub fn prepareHistory(self: *Manager, id: u32, content: content_mod.Content, urgency: u8, time_ms: i64, desktop_entry: []const u8) !NotificationRecord {
            const app_name = try self.allocator.dupe(u8, content.app_name);
            errdefer self.allocator.free(app_name);
            const summary = try self.allocator.dupe(u8, content.summary);
            errdefer self.allocator.free(summary);
            const body = try self.allocator.dupe(u8, content.body);
            errdefer self.allocator.free(body);
            const app_icon = try self.allocator.dupe(u8, content.app_icon);
            errdefer self.allocator.free(app_icon);
            const app_key = try self.allocator.dupe(u8, if (desktop_entry.len != 0) desktop_entry else content.app_name);

            return .{
                .id = id,
                .app_name = app_name,
                .summary = summary,
                .body = body,
                .app_icon = app_icon,
                .urgency = urgency,
                .time_ms = time_ms,
                .app_key = app_key,
            };
        }

        // The capacity check and string copies have already succeeded. Commit
        // the new record at the end so replacements become the newest card.
        pub fn commitHistory(self: *Manager, record: NotificationRecord) void {
            if (self.historyIndex(record.id)) |i| {
                self.history.orderedRemove(i).deinit(self.allocator);
            } else if (self.history.items.len >= @import("center_model.zig").capacity) {
                const oldest = self.history.items[0];
                self.closeNotification(oldest.id, 1);
                self.history.orderedRemove(0).deinit(self.allocator);
            }
            self.history.appendAssumeCapacity(record);
            self.historyChanged();
        }

        pub fn addHistory(self: *Manager, id: u32, content: content_mod.Content, urgency: u8, time_ms: i64, desktop_entry: []const u8) !void {
            try self.reserveHistory(id);
            const record = try self.prepareHistory(id, content, urgency, time_ms, desktop_entry);
            self.commitHistory(record);
        }

        pub fn updateHistoryClosed(self: *Manager, id: u32, reason: u32) void {
            const i = self.historyIndex(id) orelse return;
            const rec = &self.history.items[i];
            if (rec.closed and rec.close_reason == reason) return;
            rec.closed = true;
            rec.close_reason = reason;
            self.historyChanged();
        }

        pub fn markHistoryRead(self: *Manager, id: u32) void {
            const i = self.historyIndex(id) orelse return;
            if (!self.history.items[i].unread) return;
            self.history.items[i].unread = false;
            self.historyChanged();
        }

        pub fn markAllHistoryRead(self: *Manager) void {
            var changed = false;
            for (self.history.items) |*record| {
                changed = changed or record.unread;
                record.unread = false;
            }
            if (changed) self.historyChanged();
        }

        pub fn dismissHistory(self: *Manager, id: u32) void {
            const i = self.historyIndex(id) orelse return;
            self.closeNotification(id, 2);
            self.history.orderedRemove(i).deinit(self.allocator);
            self.historyChanged();
        }

        pub fn unreadCount(self: *const Manager) usize {
            var unread: usize = 0;
            for (self.history.items) |record| unread += @intFromBool(record.unread);
            return unread;
        }

        pub fn centerProjection(self: *const Manager, grouping: @import("center_model.zig").Grouping) @import("center_model.zig").Projection {
            const model = @import("center_model.zig");
            var entries: [model.capacity]model.Entry = undefined;
            for (self.history.items, 0..) |record, i| {
                entries[i] = .{
                    .id = record.id,
                    .app_key = record.app_key,
                    .unread = record.unread,
                    .critical = record.urgency == 2,
                };
            }
            return model.Projection.build(entries[0..self.history.items.len], grouping);
        }

        pub fn clearHistory(self: *Manager) void {
            if (self.history.items.len == 0) return;
            for (self.history.items) |rec| {
                if (rec.quiet != null) self.closeNotification(rec.id, 2);
            }
            for (self.history.items) |rec| rec.deinit(self.allocator);
            self.history.clearRetainingCapacity();
            self.historyChanged();
        }
    };
}
