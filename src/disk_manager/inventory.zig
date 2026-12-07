//! Group physical block devices and their Partition.Table children. Filesystem
//! availability belongs to an individual mount, including on a whole disk.
const std = @import("std");
const volumes = @import("c_volumes");
pub const Record = volumes.vol_record;
pub fn text(bytes: []const u8) []const u8 {
    return std.mem.sliceTo(bytes, 0);
}

pub const Disk = struct {
    block: *const Record,
    partitions: []const *const Record,

    /// Count the union of partition extents. DOS logical partitions overlap
    /// their extended container. Table headers and alignment gaps are outside.
    pub fn outside(self: Disk) u64 {
        var end: u64 = 0;
        var allocated: u64 = 0;
        for (self.partitions) |part| {
            const start = @min(part.offset, self.block.size);
            const stop = @min(part.offset +| part.size, self.block.size);
            allocated += stop -| @max(end, start);
            end = @max(end, stop);
        }
        return self.block.size - allocated;
    }
};

pub const Inventory = struct {
    arena: std.heap.ArenaAllocator,
    disks: []Disk,
    partitions: []const *const Record,
    total: u64,

    pub fn init(allocator: std.mem.Allocator, records: []const Record) !Inventory {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned = try a.dupe(Record, records);
        var disks: std.ArrayList(Disk) = .empty;
        var parts: std.ArrayList(*const Record) = .empty;
        var total: u64 = 0;
        for (owned) |*block| {
            if (block.physical == 0) continue;
            total +|= block.size;
            const start = parts.items.len;
            for (owned) |*part| {
                if (part.partition != 0 and std.mem.eql(u8, text(&part.table), text(&block.object)))
                    try parts.append(a, part);
            }
            std.mem.sort(*const Record, parts.items[start..], {}, byOffset);
            // Reserve stable slices independently of the growing flat list.
            try disks.append(a, .{ .block = block, .partitions = try a.dupe(*const Record, parts.items[start..]) });
        }
        return .{ .arena = arena, .disks = disks.items, .partitions = parts.items, .total = total };
    }

    fn byOffset(_: void, first: *const Record, second: *const Record) bool {
        if (first.offset != second.offset) return first.offset < second.offset;
        return std.mem.lessThan(u8, text(&first.object), text(&second.object));
    }

    pub fn find(self: Inventory, path: []const u8) ?struct { disk: Disk, record: *const Record } {
        for (self.disks) |disk| {
            if (std.mem.eql(u8, text(&disk.block.object), path)) return .{ .disk = disk, .record = disk.block };
            for (disk.partitions) |part| {
                if (std.mem.eql(u8, text(&part.object), path)) return .{ .disk = disk, .record = part };
            }
        }
        return null;
    }
};
