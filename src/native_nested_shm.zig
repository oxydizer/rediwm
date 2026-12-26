// Shared-memory images owned by the parent compositor while it reads them.
const c = @import("native_scene");
const std = @import("std");
const Box = c.struct_rediwm_snap;

pub const Slot = struct {
    buffer: ?*c.struct_wl_buffer = null,
    pixels: []align(std.heap.page_size_min) u8 = &.{},
    // What the parent's copy lacks compared with the latest frame.
    repair: Box = .{},
    width: c_int = 0,
    height: c_int = 0,
    busy: bool = false,

    pub fn discard(self: *Slot) void {
        if (self.buffer) |buffer| c.wl_buffer_destroy(buffer);
        if (self.pixels.len != 0) _ = std.c.munmap(self.pixels.ptr, self.pixels.len);
        self.* = .{};
    }

    // Leaves the slot empty or partly filled on failure. Discard handles both.
    pub fn allocate(self: *Slot, shm: ?*c.struct_wl_shm, width: c_int, height: c_int, format: u32) bool {
        self.discard();
        const stride = width * 4;
        const size: usize = @intCast(stride * height);
        const fd = anonymousFile(size) orelse return false;
        defer _ = std.c.close(fd);
        const pixels = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (pixels == std.c.MAP_FAILED) return false;
        self.pixels = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(pixels)))[0..size];
        const pool = c.wl_shm_create_pool(shm, fd, @intCast(size)) orelse return false;
        self.repair = .{ .width = width, .height = height };
        self.width = width;
        self.height = height;
        self.buffer = c.wl_shm_pool_create_buffer(pool, 0, width, height, stride, format);
        c.wl_shm_pool_destroy(pool);
        return self.buffer != null and c.wl_buffer_add_listener(self.buffer, &events, self) == 0;
    }

    pub fn words(self: *const Slot) [*]u32 {
        return @ptrCast(self.pixels.ptr);
    }

    // Copy the outstanding part of a frame with the same size.
    pub fn update(self: *Slot, source: [*]const u32) void {
        const target = self.words();
        const width: usize = @intCast(self.width);
        const area = self.repair;
        self.repair = .{};
        if (area.width <= 0 or area.height <= 0) return;
        const columns: usize = @intCast(area.width);
        const rows: usize = @intCast(area.height);
        const first = @as(usize, @intCast(area.y)) * width + @as(usize, @intCast(area.x));
        if (columns == width) return @memcpy(target[first..][0 .. rows * width], source[first..]);
        for (0..rows) |row| {
            const at = first + row * width;
            @memcpy(target[at..][0..columns], source[at..]);
        }
    }
};

const events: c.struct_wl_buffer_listener = .{ .release = released };

fn released(data: ?*anyopaque, _: ?*c.struct_wl_buffer) callconv(.c) void {
    const slot: *Slot = @ptrCast(@alignCast(data.?));
    slot.busy = false;
}

// The server already runs inside its private runtime directory.
fn anonymousFile(size: usize) ?c_int {
    var path = ".native-shm-XXXXXX".*;
    const fd = c.mkstemp(&path);
    if (fd < 0) return null;
    if (std.c.unlink(&path) == 0 and std.c.ftruncate(fd, @intCast(size)) == 0) return fd;
    _ = std.c.close(fd);
    return null;
}
