//! Back large listing buffers and arena chunks with their own mappings so
//! freeing a listing returns its pages even if the libc heap is fragmented.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const map_threshold = 256 * 1024;

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
};

/// The window normally uses libc. Honor an injected allocator when testing
/// allocation failures or tracking ownership.
pub fn forAllocator(backing: Allocator) Allocator {
    return if (backing.vtable == std.heap.c_allocator.vtable) allocator else backing;
}

fn backingFor(len: usize) Allocator {
    return if (len >= map_threshold) std.heap.page_allocator else std.heap.c_allocator;
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    return backingFor(len).rawAlloc(len, alignment, ret_addr);
}

// Free chooses the backing allocator by length, so a resize across the
// threshold must allocate and copy through Allocator.realloc.
fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
    const backing = backingFor(memory.len);
    if (backing.vtable != backingFor(new_len).vtable) return false;
    return backing.rawResize(memory, alignment, new_len, ret_addr);
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const backing = backingFor(memory.len);
    if (backing.vtable != backingFor(new_len).vtable) return null;
    return backing.rawRemap(memory, alignment, new_len, ret_addr);
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    backingFor(memory.len).rawFree(memory, alignment, ret_addr);
}

test "listing buffer contents survive crossing the mapping threshold in both directions" {
    var buffer = try allocator.alloc(u8, map_threshold - 1);
    defer allocator.free(buffer);
    buffer[0] = 17;
    buffer[buffer.len - 1] = 42;

    try std.testing.expect(!allocator.resize(buffer, map_threshold));
    buffer = try allocator.realloc(buffer, map_threshold);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(buffer.ptr), std.heap.pageSize()));
    try std.testing.expectEqual(@as(u8, 17), buffer[0]);
    try std.testing.expectEqual(@as(u8, 42), buffer[map_threshold - 2]);

    try std.testing.expect(!allocator.resize(buffer, map_threshold - 1));
    buffer = try allocator.realloc(buffer, map_threshold - 1);
    try std.testing.expectEqual(@as(u8, 17), buffer[0]);
    try std.testing.expectEqual(@as(u8, 42), buffer[buffer.len - 1]);
}
