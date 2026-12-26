//! Activation environment for a session bus without a systemd user manager.
//! There is no shared-manager journal: the bus belongs to this console session.
const std = @import("std");
const publication = @import("publication.zig");

pub fn Publication(comptime Bus: type) type {
    return struct {
        bus: *Bus,
        allocator: std.mem.Allocator,
        session: []const u8,
        published: bool = false,
        primary_verified: bool = false,
        lease_generation: u64 = 0,
        published_xauthority: bool = false,
        const Self = @This();
        pub fn init(allocator: std.mem.Allocator, bus: *Bus, _: []const u8, session: []const u8) !Self {
            return .{ .bus = bus, .allocator = allocator, .session = session };
        }
        pub fn acquire(self: *Self) !void {
            self.primary_verified = false;
            if (self.bus.owns_user_bus) {
                self.lease_generation = try std.math.add(u64, self.lease_generation, 1);
                self.primary_verified = true;
                return;
            }
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            if (try self.bus.conflict(arena.allocator(), self.session) != null) return error.GraphicalSessionConflict;
            self.lease_generation = try std.math.add(u64, self.lease_generation, 1);
            self.primary_verified = true;
        }
        pub fn hasPrimaryLease(self: *const Self) bool {
            return self.primary_verified;
        }

        /// Borrowed identity of this verified lease, not a credential or
        /// independently observed login state. New acquisitions have a
        /// different generation; loss cannot yield a positive identity.
        pub fn verifiedLease(self: *const Self) ?@import("lease_identity.zig").Identity {
            if (!self.hasPrimaryLease() or self.lease_generation == 0 or self.session.len == 0) return null;
            return .{ .generation = self.lease_generation, .session = self.session, .uid = std.c.getuid() };
        }
        pub fn deinit(self: *Self) void {
            self.primary_verified = false;
            self.restore() catch {};
        }
        pub fn publish(self: *Self, values: []const publication.Pair) !void {
            errdefer self.primary_verified = false;
            for (values) |pair| {
                if (std.mem.eql(u8, pair.key, publication.owner_key)) return error.InvalidActivationEnvironment;
                var allowed = false;
                for (publication.allowlist) |key| if (std.mem.eql(u8, key, pair.key)) {
                    allowed = true;
                    break;
                };
                if (!allowed) return error.InvalidActivationEnvironment;
            }
            try self.acquire();
            self.published = true;
            for (values) |pair| {
                if (std.mem.eql(u8, pair.key, "XAUTHORITY")) self.published_xauthority = true;
            }
            try self.bus.activation(values);
        }
        pub fn retireX11(self: *Self) !void {
            if (self.bus.owns_user_bus and self.published_xauthority)
                try self.bus.activation(&publication.empty_x11);
        }
        pub fn restore(self: *Self) !void {
            if (!self.published) return;
            // A borrowed bus may now belong to another desktop. It has no
            // readable activation environment with which to verify ownership.
            if (!self.bus.owns_user_bus) {
                self.published = false;
                self.published_xauthority = false;
                return;
            }
            // Do not activate an app onto a dead display between compositor runs.
            const retired = [_]publication.Pair{
                .{ .key = "WAYLAND_DISPLAY", .value = "" },
                .{ .key = "DISPLAY", .value = "" },
                .{ .key = "REDIWM_SOCKET", .value = "" },
                .{ .key = "XAUTHORITY", .value = "" },
            };
            try self.bus.activation(retired[0..if (self.published_xauthority) retired.len else retired.len - 1]);
            self.published = false;
            self.published_xauthority = false;
        }
    };
}

test {
    _ = @import("private_publication_tests.zig");
}
