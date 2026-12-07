const std = @import("std");
const model = @import("inventory.zig");

fn record(path: []const u8, parent: []const u8, offset: u64, size: u64) model.Record {
    var block = std.mem.zeroes(model.Record);
    @memcpy(block.object[0..path.len], path);
    @memcpy(block.table[0..parent.len], parent);
    block.offset = offset;
    block.size = size;
    block.partition = @intFromBool(parent.len > 0);
    return block;
}

test "physical capacity and outside extents ignore virtual devices and overlapping container bytes" {
    var physical = record("/disk", "", 0, 1000);
    physical.physical = 1;
    var extended = record("/extended", "/disk", 100, 800);
    extended.container = 1;
    const logical = record("/logical", "/disk", 200, 160);
    const virtual = record("/mapping", "", 0, 800);
    const tail = record("/tail", "/disk", 950, 100);
    const orphan = record("/orphan", "/other", 20, 20);
    var inventory = try model.Inventory.init(std.testing.allocator, &.{ logical, virtual, orphan, tail, physical, extended });
    defer inventory.arena.deinit();
    try std.testing.expectEqual(1, inventory.disks.len);
    try std.testing.expectEqual(3, inventory.partitions.len);
    try std.testing.expectEqual(1000, inventory.total);
    try std.testing.expectEqual(150, inventory.disks[0].outside());
    try std.testing.expectEqualStrings("/extended", model.text(&inventory.partitions[0].object));
    try std.testing.expect(inventory.find("/orphan") == null);
    try std.testing.expectEqualStrings("/disk", model.text(&inventory.find("/logical").?.disk.block.object));
}
