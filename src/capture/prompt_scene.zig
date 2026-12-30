//! Independently constructed, opaque empty Classic frame. No scene tree,
//! client buffer, texture, pool, import, write mapping or output submission.
//! The owner stays at one address through revoke. Only the fixture creates it.
const std = @import("std");
const wlr = @import("wlroots");
const grant = @import("../session/authority_grant.zig");
const Head = @import("prompt_lease.zig").Head;
const Scene = @This();
const allocator = std.heap.page_allocator;
const black: u32 = 0xff000000;

pub const Binding = struct {
    ledger: *const anyopaque,
    owner: *const anyopaque,
    ticket: grant.Ticket,
    seat_epoch: u64,
    topology: u64,
    head: Head,
};

const Storage = struct {
    base: wlr.Buffer,
    pixels: []u32,
    binding: Binding,
    width: i32,
    height: i32,
    revoked: bool = false,

    const impl = wlr.Buffer.Impl{
        .destroy = destroy,
        .get_dmabuf = null,
        .get_shm = null,
        .begin_data_ptr_access = read,
        .end_data_ptr_access = end,
    };

    fn read(base: *wlr.Buffer, flags: u32, data: **anyopaque, format: *u32, stride: *usize) callconv(.c) bool {
        const storage: *Storage = @fieldParentPtr("base", base);
        if (storage.revoked or flags != wlr.Buffer.data_ptr_access_flag.read) return false;
        data.* = @ptrCast(storage.pixels.ptr);
        format.* = 0x34325241; // DRM_FORMAT_ARGB8888
        stride.* = @as(usize, @intCast(storage.width)) * @sizeOf(u32);
        return true;
    }

    fn end(_: *wlr.Buffer) callconv(.c) void {}

    fn destroy(base: *wlr.Buffer) callconv(.c) void {
        const storage: *Storage = @fieldParentPtr("base", base);
        base.finish();
        allocator.free(storage.pixels);
        allocator.destroy(storage);
    }
};

origin: ?*const Scene = null,
storage: ?*Storage = null,

pub fn constructEmpty(self: *Scene, binding: Binding, width: i32, height: i32) !void {
    if (self.origin != null or width <= 0 or height <= 0 or binding.head.id == 0 or
        binding.topology == 0 or binding.seat_epoch == 0 or binding.ticket.manager_generation == 0 or
        !binding.ticket.challenge.valid()) return error.InvalidEmptyScene;
    const count = try std.math.mul(usize, @intCast(width), @intCast(height));
    if (count > 4096 * 2160) return error.EmptySceneTooLarge;
    const storage = try allocator.create(Storage);
    errdefer allocator.destroy(storage);
    const pixels = try allocator.alloc(u32, count);
    @memset(pixels, black);
    storage.* = .{ .base = undefined, .pixels = pixels, .binding = binding, .width = width, .height = height };
    storage.base.init(&Storage.impl, width, height);
    self.origin = self;
    self.storage = storage;
}

// Returned buffer is borrowed until revoke. Consumers retaining it must
// take a wlroots lock. Never cast a candidate output buffer to Storage.
pub fn buffer(self: *const Scene, binding: Binding) ?*wlr.Buffer {
    if (self.origin != self) return null;
    const storage = self.storage orelse return null;
    const frozen = storage.binding;
    if (storage.revoked or storage.base.dropped or storage.base.impl != &Storage.impl or
        storage.base.width != storage.width or storage.base.height != storage.height or
        frozen.ledger != binding.ledger or frozen.owner != binding.owner or
        frozen.ticket.manager_generation != binding.ticket.manager_generation or
        !frozen.ticket.challenge.eql(binding.ticket.challenge) or frozen.seat_epoch != binding.seat_epoch or
        frozen.topology != binding.topology or frozen.head.id != binding.head.id or
        frozen.head.commit != binding.head.commit) return null;
    return &storage.base;
}

// Check the entire canonical image at the two custody boundaries, never
// sample a few pixels of a caller-supplied or ordinary output buffer.
pub fn isEmpty(self: *const Scene, binding: Binding) bool {
    const base = self.buffer(binding) orelse return false;
    return !base.accessing_data_ptr and std.mem.allEqual(u32, self.storage.?.pixels, black);
}

pub fn revoke(self: *Scene) void {
    if (self.origin != self) return;
    const storage = self.storage orelse return;
    self.storage = null;
    storage.revoked = true;
    // The producer drops its reference only after invalidation. Outstanding
    // consumers own their locks until final release, never a new submission.
    storage.base.drop();
}
