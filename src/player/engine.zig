//! Zig owner of the existing miniaudio backend. Keep the decoder and
//! callback implementation behind its narrow C ABI; the native player
//! owns the event loop, policy and lifetime. The audio callback only
//! stores the immutable track generation and signals a nonblocking fd.
const std = @import("std");
const platform = @import("platform");
const c = @import("c_player_engine");

pub const Engine = struct {
    allocator: std.mem.Allocator,
    handle: *c.rp_engine,
    wake_fd: c_int,
    ended_generation: std.atomic.Value(u64) = .init(0),

    pub fn create(a: std.mem.Allocator) !*Engine {
        const self = try a.create(Engine);
        errdefer a.destroy(self);
        const fd = platform.wake.create() orelse return error.WakeUnavailable;
        errdefer _ = std.posix.system.close(fd);
        self.* = .{ .allocator = a, .handle = undefined, .wake_fd = fd };
        self.handle = c.rp_engine_new_tagged(ended, self) orelse return error.NoAudioBackend;
        return self;
    }

    pub fn destroy(self: *Engine) void {
        // The backend joins its callback before the wake fd or owner dies.
        c.rp_engine_free(self.handle);
        _ = std.posix.system.close(self.wake_fd);
        self.allocator.destroy(self);
    }

    fn ended(ptr: ?*anyopaque, generation: u64) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(ptr.?));
        self.ended_generation.store(generation, .release);
        platform.wake.signal(self.wake_fd);
    }

    pub fn wakeFd(self: *const Engine) c_int {
        return self.wake_fd;
    }

    /// Returns the generation of the device that completed, including an old
    /// completion queued before a new track was opened. Policy rejects it.
    pub fn takeEnded(self: *Engine) ?u64 {
        platform.wake.drain(self.wake_fd);
        const generation = self.ended_generation.swap(0, .acq_rel);
        return if (generation == 0) null else generation;
    }

    pub fn open(self: *Engine, path: [:0]const u8, start_playing: bool, generation: u64) !void {
        if (generation == 0) return error.InvalidGeneration;
        switch (c.rp_engine_open_tagged(self.handle, path.ptr, @intFromBool(start_playing), generation)) {
            0 => {},
            -1 => return error.CannotDecode,
            else => return error.NoOutputDevice,
        }
    }

    pub fn close(self: *Engine) void {
        c.rp_engine_close(self.handle);
    }

    pub fn play(self: *Engine) !void {
        if (c.rp_engine_resume(self.handle) != 0) return error.NoOutputDevice;
    }

    pub fn pause(self: *Engine) void {
        c.rp_engine_pause(self.handle);
    }

    pub fn playing(self: *const Engine) bool {
        return c.rp_engine_playing(self.handle) != 0;
    }

    pub fn position(self: *const Engine) i64 {
        return c.rp_engine_position_us(self.handle);
    }

    pub fn length(self: *const Engine) i64 {
        return c.rp_engine_length_us(self.handle);
    }

    pub fn seek(self: *Engine, position_us: i64) void {
        c.rp_engine_seek_us(self.handle, @max(0, position_us));
    }

    pub fn setVolume(self: *Engine, requested: f64) void {
        if (std.math.isFinite(requested)) c.rp_engine_set_volume(self.handle, std.math.clamp(requested, 0, 1.5));
    }

    pub fn volume(self: *const Engine) f64 {
        return c.rp_engine_volume(self.handle);
    }
};
