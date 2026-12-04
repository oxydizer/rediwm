//! Page-isolated, locked allocations for passwords and their D-Bus encoding.
const std = @import("std");
extern "c" fn mlock(*const anyopaque, usize) c_int;
extern "c" fn munlock(*const anyopaque, usize) c_int;
pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
    const pages = std.heap.page_allocator.rawAlloc(len, alignment, return_address) orelse return null;
    if (mlock(pages, len) != 0) {
        std.heap.page_allocator.rawFree(pages[0..len], alignment, return_address);
        return null;
    }
    return pages;
}
fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
    std.crypto.secureZero(u8, memory);
    _ = munlock(memory.ptr, memory.len);
    std.heap.page_allocator.rawFree(memory, alignment, return_address);
}
