//! Ownership of bounded full-document raster snapshots.
const std = @import("std");
const layer = @import("layer.zig");

pub const max_steps = 24;
pub const max_bytes = 64 * 1024 * 1024;
pub const max_layers = 32;

pub const Snapshot = struct {
    width: u32,
    height: u32,
    layers: std.ArrayList(layer.Layer),
    active_layer_id: layer.Id,
    state_id: u64,
    label: layer.Label,

    pub fn clone(self: Snapshot, allocator: std.mem.Allocator) !Snapshot {
        var result = self;
        result.layers = .empty;
        errdefer result.deinit(allocator);
        try result.layers.ensureTotalCapacity(allocator, self.layers.items.len);
        for (self.layers.items) |old| {
            var copy = old;
            copy.pixels = try allocator.dupe(u32, old.pixels);
            result.layers.appendAssumeCapacity(copy);
        }
        return result;
    }

    pub fn deinit(self: Snapshot, allocator: std.mem.Allocator) void {
        for (self.layers.items) |entry| allocator.free(entry.pixels);
        var list = self.layers;
        list.deinit(allocator);
    }

    pub fn bytes(self: Snapshot) usize {
        return rasterBytes(self.width, self.height, self.layers.items.len);
    }
};

pub fn rasterBytes(width: u32, height: u32, layers: usize) usize {
    return @as(usize, width) * height * @sizeOf(u32) * layers;
}

pub const History = struct {
    snapshots: [max_steps]Snapshot = undefined,
    len: usize = 0,
    bytes: usize = 0,

    pub fn clear(self: *History, allocator: std.mem.Allocator) void {
        for (self.snapshots[0..self.len]) |entry| entry.deinit(allocator);
        self.len = 0;
        self.bytes = 0;
    }

    pub fn evictOldest(self: *History, allocator: std.mem.Allocator) void {
        std.debug.assert(self.len > 0);
        const oldest = self.snapshots[0];
        self.bytes -= oldest.bytes();
        oldest.deinit(allocator);
        for (1..self.len) |i| self.snapshots[i - 1] = self.snapshots[i];
        self.len -= 1;
    }

    /// Take ownership of a snapshot, retaining the most recent changes.
    pub fn push(self: *History, allocator: std.mem.Allocator, snapshot: Snapshot) void {
        const cost = snapshot.bytes();
        std.debug.assert(cost <= max_bytes);
        while (self.len == max_steps or self.bytes + cost > max_bytes) self.evictOldest(allocator);
        self.snapshots[self.len] = snapshot;
        self.len += 1;
        self.bytes += cost;
    }

    pub fn peek(self: *const History) ?*const Snapshot {
        if (self.len == 0) return null;
        return &self.snapshots[self.len - 1];
    }

    pub fn pop(self: *History) ?Snapshot {
        if (self.len == 0) return null;
        self.len -= 1;
        const snapshot = self.snapshots[self.len];
        self.bytes -= snapshot.bytes();
        return snapshot;
    }
};
