//! One owner-scoped pending unlock prompt. No secrets and no external UI
//! operations in this registry. Only the serialized worker completes it.
const std = @import("std");
const max_owner = 255;

pub const Request = struct {
    id: u64,
    owner: [max_owner]u8 = @splat(0),
    owner_len: usize,
    started: bool = false,

    pub fn ownerName(self: *const Request) []const u8 {
        return self.owner[0..self.owner_len];
    }
    fn ownedBy(self: *const Request, owner: []const u8, id: u64) bool {
        return self.id == id and std.mem.eql(u8, self.ownerName(), owner);
    }
};

pub const Completion = struct { request: Request, dismissed: bool };

pub fn Registry(comptime wire: type) type {
    return struct {
        const Self = @This();
        pending: ?Request = null,
        next_id: u64 = 1,

        pub fn prospective(self: *const Self, owner: []const u8) !u64 {
            if (!wire.validUniqueName(owner) or owner.len > max_owner) return error.InvalidOwner;
            if (self.pending != null or self.next_id == std.math.maxInt(u64)) return error.LimitExceeded;
            return self.next_id;
        }

        pub fn offer(self: *Self, owner: []const u8) !u64 {
            const id = try self.prospective(owner);
            var request: Request = .{ .id = id, .owner_len = owner.len };
            @memcpy(request.owner[0..owner.len], owner);
            self.pending = request;
            self.next_id += 1;
            return id;
        }

        pub fn check(self: *Self, owner: []const u8, id: u64) !*Request {
            const request = if (self.pending) |*entry| entry else return error.NoPrompt;
            if (!request.ownedBy(owner, id)) return error.NoPrompt;
            return request;
        }

        pub fn start(self: *Self, owner: []const u8, id: u64) !void {
            const request = try self.check(owner, id);
            if (request.started) return error.PromptBusy;
            request.started = true;
        }

        pub fn dismiss(self: *Self, owner: []const u8, id: u64) !Completion {
            _ = try self.check(owner, id);
            return self.cancel().?;
        }

        pub fn cancel(self: *Self) ?Completion {
            const request = self.pending orelse return null;
            self.pending = null;
            return .{ .request = request, .dismissed = true };
        }

        pub fn complete(self: *Self, id: u64, accepted: bool) !Completion {
            const request = self.pending orelse return error.NoPrompt;
            if (request.id != id or !request.started) return error.NoPrompt;
            self.pending = null;
            return .{ .request = request, .dismissed = !accepted };
        }

        pub fn retire(self: *Self, owner: []const u8) void {
            if (self.pending) |request| {
                if (std.mem.eql(u8, request.ownerName(), owner)) self.pending = null;
            }
        }
    };
}
