//! Process-owned bridge between the mutation hub and the UI search sessions.
//! The sink runs only when the main event loop dispatches reports. Retaining
//! an epoch is allocation-free and independent of window lifetime.
const std = @import("std");
const Hub = @import("mutation_hub.zig").Hub;

pub const Delivery = struct {
    hub: Hub = undefined,
    consumer: Hub.Consumer = undefined,
    /// Hub epoch at registration; no observation may claim an earlier one.
    registration_baseline: u64 = 0,
    /// Latest mutation end epoch retained by the consumer.
    revision: u64 = 0,

    /// Initialize in final storage; the hub and sink context cannot move.
    pub fn init(self: *Delivery) !void {
        self.* = .{};
        try self.hub.init();
        errdefer {
            self.hub.close();
            self.hub.deinit();
        }
        const registered = try self.hub.registerConsumer(.{
            .context = @ptrCast(self),
            .retain = retain,
        });
        self.consumer = registered.consumer;
        self.registration_baseline = registered.baseline;
    }

    /// Publication gate for windows; valid while this delivery is alive.
    pub fn gate(self: *Delivery) @import("search_publication.zig").Gate {
        return .{
            .hub = &self.hub,
            .consumer = self.consumer,
            .registration_baseline = self.registration_baseline,
        };
    }

    fn retain(raw: *anyopaque, report: Hub.Report) bool {
        const self: *Delivery = @ptrCast(@alignCast(raw));
        // The producer's paths are borrowed; a revision marks conservative
        // invalidation for all windows without retaining borrowed storage.
        self.revision = @max(self.revision, report.end_epoch);
        return true;
    }

    pub fn dispatch(self: *Delivery) !void {
        // The owner invokes bounded passes from the main loop and after the
        // coordinator joins. The sink never refuses retention.
        const result = try self.hub.dispatch();
        if (result == .retry_needed) return error.MutationDeliveryRetry;
    }

    /// The coordinator has already joined; no producer or callback remains.
    pub fn deinit(self: *Delivery) void {
        self.dispatch() catch |err|
            std.log.err("Files final mutation delivery failed: {s}", .{@errorName(err)});
        self.hub.deregisterConsumer(self.consumer) catch |err|
            std.debug.panic("Files mutation consumer could not retire: {s}", .{@errorName(err)});
        self.hub.close();
        self.hub.deinit();
    }
};

test "registered deletion reports retain a monotonic dirty revision" {
    var stream: Delivery = undefined;
    try stream.init();
    defer stream.deinit();

    const first = try stream.hub.tryBeginCoverage(&.{});
    try stream.hub.end(first);
    try std.testing.expectEqual(@as(u64, 0), stream.revision);
    try stream.dispatch();
    const after_first = stream.revision;
    try std.testing.expect(after_first > 0);

    const second = try stream.hub.tryBeginCoverage(&.{});
    try stream.hub.end(second);
    try stream.dispatch();
    try std.testing.expect(stream.revision > after_first);
    try std.testing.expectEqual(stream.hub.currentEpoch(), try stream.hub.deliveredThrough(stream.consumer));
}
