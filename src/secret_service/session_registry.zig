//! Internal lifetime manager for future negotiated encrypted sessions.
//! The private test daemon's single worker owns this
//! registry; borrowed key references must not outlive a dispatch.
const std = @import("std");
const secure = @import("../network/secure_allocator.zig").allocator;

pub const max_sessions = 16;
pub const max_per_owner = 4;
pub const key_size = 16;
const max_owner_bytes = 255;

pub fn Registry(comptime wire: type) type {
    return struct {
        const Self = @This();
        const Entry = struct {
            id: u64,
            owner: [max_owner_bytes]u8,
            owner_len: usize,
            key: *[key_size]u8,
            fn ownedBy(self: *const Entry, owner: []const u8) bool {
                return std.mem.eql(u8, self.owner[0..self.owner_len], owner);
            }
        };

        slots: [max_sessions]?Entry = @splat(null),
        next_id: u64 = 1,

        /// Check quotas before any expensive cryptographic work.
        fn admission(self: *const Self, owner: []const u8) !usize {
            if (owner.len > max_owner_bytes or !wire.validUniqueName(owner)) return error.InvalidOwner;
            if (self.next_id == std.math.maxInt(u64)) return error.LimitExceeded;
            var count: usize = 0;
            var free_slot: ?usize = null;
            for (&self.slots, 0..) |*slot, i| {
                if (slot.*) |*entry| {
                    if (entry.ownedBy(owner)) count += 1;
                } else if (free_slot == null) free_slot = i;
            }
            if (count >= max_per_owner) return error.LimitExceeded;
            return free_slot orelse error.LimitExceeded;
        }

        pub fn prospectiveId(self: *const Self, owner: []const u8) !u64 {
            _ = try self.admission(owner);
            return self.next_id;
        }

        /// Internal route reconciliation; never exposes keys or owner names.
        pub fn activeIds(self: *const Self, out: *[max_sessions]u64) []const u64 {
            var count: usize = 0;
            for (&self.slots) |*slot| {
                if (slot.*) |*entry| {
                    out[count] = entry.id;
                    count += 1;
                }
            }
            return out[0..count];
        }

        /// Call only after successful negotiation with a validated sender.
        /// The caller remains responsible for retiring its temporary key.
        pub fn insert(self: *Self, owner: []const u8, key: *const [key_size]u8) !u64 {
            const index = try self.admission(owner);
            const stored_key = try secure.create([key_size]u8);
            stored_key.* = key.*;
            const id = self.next_id;
            var entry: Entry = .{
                .id = id,
                .owner = @splat(0),
                .owner_len = owner.len,
                .key = stored_key,
            };
            @memcpy(entry.owner[0..owner.len], owner);
            self.slots[index] = entry;
            self.next_id += 1;
            return id;
        }

        fn find(self: *Self, owner: []const u8, id: u64) ?*?Entry {
            for (&self.slots) |*slot| {
                if (slot.*) |*entry| {
                    if (entry.id == id and entry.ownedBy(owner)) return slot;
                }
            }
            return null;
        }

        pub fn lookup(self: *Self, owner: []const u8, id: u64) !*const [key_size]u8 {
            const slot = self.find(owner, id) orelse return error.NoSession;
            return slot.*.?.key;
        }

        fn clearSlot(slot: *?Entry) void {
            if (slot.*) |entry| secure.destroy(entry.key);
            slot.* = null;
        }

        pub fn close(self: *Self, owner: []const u8, id: u64) !void {
            clearSlot(self.find(owner, id) orelse return error.NoSession);
        }

        pub fn retire(self: *Self, owner: []const u8) void {
            for (&self.slots) |*slot| {
                if (slot.*) |*entry| {
                    if (entry.ownedBy(owner)) clearSlot(slot);
                }
            }
        }

        /// A lock or connection loss retires every key. Never reset the ID
        /// sequence on lock, even when the table becomes empty.
        pub fn clear(self: *Self) void {
            for (&self.slots) |*slot| clearSlot(slot);
        }
    };
}
