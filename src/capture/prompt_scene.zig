//! Dedicated CPU fixture and private GPU producer. Neither can submit an output.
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

// A guard has no prompt ticket and cannot satisfy a prompt ledger lookup.
pub const GuardKey = struct { owner: *const anyopaque, generation: u64, head_id: usize };
const Origin = union(enum) { prompt: Binding, guard: GuardKey };

const Storage = struct {
    base: wlr.Buffer,
    pixels: []u32,
    binding: Origin,
    width: i32,
    height: i32,
    revoked: bool = false,
    retirement: ?*Retirement = null,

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
        const retirement = storage.retirement;
        allocator.destroy(storage);
        if (retirement) |watch| {
            watch.storage = null;
            watch.destroyed = true;
        }
    }
};

// CPU storage only. Pin the watcher at one address until destruction or
// disarm. Drop, plane clear and lock counts never signal this predicate.
pub const Retirement = struct {
    storage: ?*Storage = null,
    destroyed: bool = false,

    pub fn arm(self: *Retirement, scene: *const Scene) bool {
        const storage = scene.storage orelse return false;
        if (scene.origin != scene or storage.retirement != null or storage.revoked or
            self.storage != null or self.destroyed) return false;
        self.storage = storage;
        storage.retirement = self;
        return true;
    }

    pub fn disarm(self: *Retirement) void {
        if (self.storage) |storage| storage.retirement = null;
        self.storage = null;
    }
};

// Layout shared with scene_output.c. Only the dedicated producer returns
// this capability. Stage/release stay indirect so CPU-only fixtures need no
// renderer linkage. Both fresh timelines use their first and only point.
const Producer = extern struct {
    base: *wlr.Buffer,
    render: *anyopaque,
    display: *anyopaque,
    output: *wlr.Output,
    release: *const fn (*Producer) callconv(.c) void,
    stage: *const fn (*Producer, *wlr.Output.State) callconv(.c) void,
    bind_display: *const fn (*Producer) callconv(.c) bool,
    status: *const fn (*Producer, bool) callconv(.c) c_int,
};
extern fn rediwm_prompt_gpu_black(renderer: *anyopaque, output: *wlr.Output) ?*Producer;

pub const Sync = struct {
    render: *anyopaque,
    display: *anyopaque,
    phase: enum { fresh, issued, observed, dead } = .fresh,

    pub fn cancel(self: *Sync) void {
        self.phase = .dead;
    }

    // Only the ledger's exact protected present establishes visibility.
    // A materialized release (including plane clear) vetoes that receipt.
    // Absence is never completion evidence for cleanup.
    pub fn ready(self: *const Sync, presented: bool, render_status: c_int, release_available: c_int) bool {
        return self.phase == .observed and presented and render_status == 1 and release_available == 0;
    }

    pub fn issue(self: *Sync) bool {
        if (self.phase != .fresh or self.render == self.display) {
            self.phase = .dead;
            return false;
        }
        self.phase = .issued;
        return true;
    }

    pub fn observe(self: *Sync, state: *const wlr.Output.State) bool {
        const valid = self.phase == .issued and state.committed.wait_timeline and
            state.committed.signal_timeline and state.wait_timeline == self.render and
            state.signal_timeline == self.display and state.wait_point == 1 and state.signal_point == 1;
        self.phase = if (valid) .observed else .dead;
        return valid;
    }
};

const Gpu = struct {
    producer: *Producer,
    binding: Binding,
    width: i32,
    height: i32,
    sync: Sync,
};


pub fn constructGpu(self: *Scene, binding: Binding, renderer: *anyopaque, output: *wlr.Output) !void {
    if (self.origin != null or binding.head.id == 0 or output.commit_seq == 0xffffffff or
        binding.head.commit != output.commit_seq + 1 or binding.topology == 0 or binding.seat_epoch == 0 or
        binding.ticket.manager_generation == 0 or !binding.ticket.challenge.valid()) return error.InvalidEmptyScene;
    self.origin = self;
    const producer = rediwm_prompt_gpu_black(renderer, output) orelse return error.NoExplicitProducer;
    self.gpu = .{ .producer = producer, .binding = binding, .width = output.width, .height = output.height,
        .sync = .{ .render = producer.render, .display = producer.display } };
}

pub fn stageGpu(self: *Scene, output: *wlr.Output, state: *wlr.Output.State) bool {
    const gpu = if (self.gpu) |*value| value else return false;
    if (gpu.producer.output != output or state.buffer != gpu.producer.base or !gpu.sync.issue()) return false;
    gpu.producer.stage(gpu.producer, state);
    return true;
}

pub fn observeGpu(self: *Scene, output: *wlr.Output, state: *const wlr.Output.State) bool {
    const gpu = if (self.gpu) |*value| value else return false;
    if (output != gpu.producer.output or state.buffer != gpu.producer.base or
        !gpu.sync.observe(state) or !gpu.producer.bind_display(gpu.producer)) {
        gpu.sync.cancel();
        return false;
    }
    return true;
}

pub fn completionReady(self: *const Scene, presented: bool) bool {
    if (self.origin != self or !presented) return false;
    const gpu = self.gpu orelse return self.storage != null;
    const p = gpu.producer;
    return gpu.sync.ready(presented, p.status(p, false), p.status(p, true));
}

gpu: ?Gpu = null,
origin: ?*const Scene = null,
storage: ?*Storage = null,

pub fn constructEmpty(self: *Scene, binding: Binding, width: i32, height: i32) !void {
    if (self.origin != null or width <= 0 or height <= 0 or binding.head.id == 0 or
        binding.topology == 0 or binding.seat_epoch == 0 or binding.ticket.manager_generation == 0 or
        !binding.ticket.challenge.valid()) return error.InvalidEmptyScene;
    try self.constructBlack(.{ .prompt = binding }, width, height);
}

pub fn constructGuard(self: *Scene, key: GuardKey, width: i32, height: i32) !void {
    if (self.origin != null or width <= 0 or height <= 0 or key.generation == 0 or key.head_id == 0)
        return error.InvalidGuard;
    try self.constructBlack(.{ .guard = key }, width, height);
}

fn constructBlack(self: *Scene, binding: Origin, width: i32, height: i32) !void {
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
    const frozen = if (self.gpu) |gpu| gpu.binding else switch ((self.storage orelse return null).binding) {
        .prompt => |ticket| ticket,
        .guard => return null,
    };
    if (frozen.ledger != binding.ledger or frozen.owner != binding.owner or
        frozen.ticket.manager_generation != binding.ticket.manager_generation or
        !frozen.ticket.challenge.eql(binding.ticket.challenge) or frozen.seat_epoch != binding.seat_epoch or
        frozen.topology != binding.topology or frozen.head.id != binding.head.id or
        frozen.head.commit != binding.head.commit) return null;
    if (self.gpu) |gpu| {
        const base = gpu.producer.base;
        if (gpu.sync.phase == .dead or base.dropped or base.width != gpu.width or base.height != gpu.height or
            gpu.producer.render != gpu.sync.render or gpu.producer.display != gpu.sync.display) return null;
        return base;
    }
    return self.cpuBuffer();
}

fn cpuBuffer(self: *const Scene) ?*wlr.Buffer {
    const storage = self.storage orelse return null;
    if (storage.revoked or storage.base.dropped or storage.base.impl != &Storage.impl or
        storage.base.width != storage.width or storage.base.height != storage.height) return null;
    return &storage.base;
}

// This only verifies storage provenance. The owning Lock independently
// checks its live generation, frozen roster and exact slot on every use.
pub fn guardBuffer(self: *const Scene, key: GuardKey) ?*wlr.Buffer {
    if (self.origin != self or self.gpu != null) return null;
    const storage = self.storage orelse return null;
    switch (storage.binding) {
        .prompt => return null,
        .guard => |bound| if (bound.owner != key.owner or bound.generation != key.generation or
            bound.head_id != key.head_id) return null,
    }
    const base = self.cpuBuffer() orelse return null;
    if (base.accessing_data_ptr or !std.mem.allEqual(u32, storage.pixels, black)) return null;
    return base;
}

// Check the entire canonical image at the two custody boundaries, never
// sample a few pixels of a caller-supplied or ordinary output buffer.
pub fn isEmpty(self: *const Scene, binding: Binding) bool {
    const base = self.buffer(binding) orelse return false;
    // GPU classification derives solely from private construction and custody.
    if (self.gpu != null) return !base.accessing_data_ptr;
    return !base.accessing_data_ptr and std.mem.allEqual(u32, self.storage.?.pixels, black);
}

pub fn revoke(self: *Scene) void {
    if (self.origin != self) return;
    if (self.gpu) |*gpu| {
        gpu.sync.cancel();
        const producer = gpu.producer;
        self.gpu = null;
        producer.release(producer);
        return;
    }
    const storage = self.storage orelse return;
    self.storage = null;
    storage.revoked = true;
    // The producer drops its reference only after invalidation. Outstanding
    // consumers own their locks until final release, never a new submission.
    storage.base.drop();
}
